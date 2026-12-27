from __future__ import annotations

import time
from dataclasses import replace

import pytest
from fastapi.testclient import TestClient

from app.db import Database
from app.main import create_app
from app.security import sign_stream


def enqueue(client, url="https://media.example.org/video.mp4", **fields):
    return client.post("/api/v1/queue", json={"url": url, "permission_confirmed": True, **fields})


def test_public_health_private_api(client, monkeypatch):
    monkeypatch.setattr("app.main.shutil.which", lambda _name: "/usr/bin/test")
    client.headers.pop("Authorization")
    assert client.get("/healthz").json()["status"] == "ok"
    assert client.get("/readyz").status_code == 200
    client.app.state.workers_enabled = True
    assert client.get("/readyz").status_code == 503  # enabled workers have not started yet
    for state in client.app.state.worker_states.values():
        state["running"] = True
    assert client.get("/readyz").status_code == 200
    client.app.state.worker_states["media"]["running"] = False
    assert client.get("/readyz").status_code == 503
    client.app.state.worker_states["media"]["running"] = True
    client.app.state.worker_states["cleanup"]["running"] = False
    assert client.get("/readyz").status_code == 503
    client.app.state.worker_states["cleanup"]["running"] = True
    assert client.get("/api/v1/queue").status_code == 401
    assert client.get("/api/v1/config", headers={"Authorization": "Bearer wrong"}).status_code == 401
    assert client.get("/docs").status_code == 404
    assert client.get("/api/v1/queue").headers["cache-control"] == "no-store"


def test_config_rates_and_disabled_credentials(client):
    config = client.get("/api/v1/config").json()
    assert config["playback_speeds"] == [n / 4 for n in range(2, 21)]
    assert config["capabilities"]["personalized_home_feed"] is False
    assert config["capabilities"]["youtube_downloads"] is False
    assert config["capabilities"]["overviews"] is False
    assert client.get("/api/v1/feed").status_code == 503
    assert client.get("/api/v1/feed?source=subscriptions").status_code == 401
    assert client.get("/api/v1/playlists").status_code == 401
    assert client.get("/api/v1/feed?source=home").status_code == 422


@pytest.mark.parametrize(
    ("enabled", "hosts", "youtube", "direct_available", "youtube_available"),
    [
        (False, ("media.example.org",), False, False, False),
        (True, (), False, False, False),
        (True, ("media.example.org",), False, True, False),
        (True, (), True, False, True),
    ],
)
def test_config_reports_usable_download_sources_only_after_authentication(
    settings, enabled, hosts, youtube, direct_available, youtube_available
):
    configured = replace(
        settings, downloads_enabled=enabled, allowed_media_hosts=hosts, youtube_downloads_approved=youtube
    )
    with TestClient(create_app(configured, start_workers=False)) as client:
        assert client.get("/api/v1/config").status_code == 401
        response = client.get("/api/v1/config", headers={"Authorization": "Bearer " + configured.api_token})
        assert response.status_code == 200
        config = response.json()
        assert config["download_sources"] == {"allowed_hosts": list(hosts)}
        assert config["capabilities"]["downloads"] is enabled
        assert config["capabilities"]["direct_downloads"] is direct_available
        assert config["capabilities"]["youtube_downloads"] is youtube_available


def test_queue_lifecycle_duplicate_retry_and_delete(client):
    response = enqueue(client)
    assert response.status_code == 201
    item = response.json()
    assert item["status"] == "queued" and item["progress"] == 0
    assert item["id"] == enqueue(client).json()["id"]
    assert len(client.get("/api/v1/queue").json()["items"]) == 1
    assert "url" not in item and "file_path" not in item and "transcript" not in item
    assert client.post(f"/api/v1/queue/{item['id']}/retry").status_code == 409
    client.app.state.db.update(item["id"], status="failed", error="Unreachable source")
    retry = client.post(f"/api/v1/queue/{item['id']}/retry")
    assert retry.json()["status"] == "queued" and retry.json()["error"] is None
    assert client.delete(f"/api/v1/queue/{item['id']}").status_code == 204
    assert client.get(f"/api/v1/queue/{item['id']}").status_code == 404


def test_queue_order_endpoint_authenticates_and_reorders_exactly(client):
    first = enqueue(client, "https://media.example.org/order-a.mp4").json()
    second = enqueue(client, "https://media.example.org/order-b.mp4").json()
    response = client.put("/api/v1/queue/order", json={"ordered_ids": [first["id"], second["id"]]})
    assert response.status_code == 200
    assert [x["id"] for x in response.json()["items"]] == [first["id"], second["id"]]
    before = [x["id"] for x in client.app.state.db.list()]
    assert (
        client.put("/api/v1/queue/order", json={"ordered_ids": [first["id"], first["id"]]}).status_code == 422
    )
    assert [x["id"] for x in client.app.state.db.list()] == before
    assert client.put("/api/v1/queue/order", json={"ordered_ids": [], "extra": 1}).status_code == 422
    client.headers.pop("Authorization")
    assert client.put("/api/v1/queue/order", json={"ordered_ids": []}).status_code == 401


def test_explicit_request_required_and_youtube_policy_gate(client):
    response = client.post("/api/v1/queue", json={"url": "https://media.example.org/a.mp4"})
    assert response.status_code == 403
    assert response.json()["detail"] == "An explicit download request is required"
    result = enqueue(client, "https://www.youtube.com/watch?v=abcdefghijk")
    assert result.status_code == 422 and "downloads are disabled" in result.json()["detail"]
    assert not client.get("/api/v1/queue").json()["items"]


@pytest.mark.parametrize(
    ("flags", "expected_permission"),
    [
        ({"download_requested": True}, 0),
        ({"download_requested": True, "permission_confirmed": False}, 0),
        ({"permission_confirmed": True}, 1),
        ({"download_requested": False, "permission_confirmed": True}, 1),
        ({"download_requested": True, "permission_confirmed": True}, 1),
    ],
)
def test_download_action_does_not_attest_ownership_and_legacy_clients_work(
    client, flags, expected_permission
):
    response = client.post("/api/v1/queue", json={"url": "https://media.example.org/action.mp4", **flags})
    assert response.status_code == 201
    item = response.json()
    assert "permission_confirmed" not in item
    assert client.app.state.db.get(item["id"])["permission_confirmed"] == expected_permission


def test_false_request_flags_cannot_start_download_or_rewrite_existing_attestation(client):
    response = client.post(
        "/api/v1/queue",
        json={
            "url": "https://media.example.org/action.mp4",
            "download_requested": False,
            "permission_confirmed": False,
        },
    )
    assert response.status_code == 403 and not client.app.state.db.list()
    original = enqueue(client).json()
    repeated = client.post(
        "/api/v1/queue",
        json={
            "url": "https://media.example.org/video.mp4",
            "download_requested": True,
        },
    )
    assert repeated.status_code == 201 and repeated.json()["id"] == original["id"]
    assert client.app.state.db.get(original["id"])["permission_confirmed"] == 1


def test_queue_limit_and_download_toggle(settings):
    configured = replace(settings, max_queue_items=1)
    with TestClient(create_app(configured, start_workers=False)) as client:
        client.headers["Authorization"] = f"Bearer {settings.api_token}"
        assert enqueue(client).status_code == 201
        assert enqueue(client, "https://media.example.org/other.mp4").status_code == 409
    with TestClient(create_app(replace(configured, downloads_enabled=False), start_workers=False)) as client:
        client.headers["Authorization"] = f"Bearer {settings.api_token}"
        assert enqueue(client).status_code == 503


def test_stream_ranges_head_and_signed_avplayer_url(client, ready):
    item, content = ready()
    path = f"/api/v1/queue/{item['id']}/stream"
    assert client.get(path).content == content
    response = client.get(path, headers={"Range": "bytes=3-8"})
    assert response.status_code == 206 and response.content == content[3:9]
    assert response.headers["content-range"] == f"bytes 3-8/{len(content)}"
    assert response.headers["accept-ranges"] == "bytes"
    assert client.get(path, headers={"Range": "bytes=-4"}).content == content[-4:]
    assert client.get(path, headers={"Range": "bytes=6-"}).content == content[6:]
    assert client.get(path, headers={"Range": "bytes=1-999"}).content == content[1:]
    head = client.head(path, headers={"Range": "bytes=0-1"})
    assert head.status_code == 206 and head.content == b"" and head.headers["content-length"] == "2"
    for value in ("bytes=999-", "bytes=6-3", "bytes=-0", "bytes=0-1,4-6", "bytes=-", "x=0-1"):
        response = client.get(path, headers={"Range": value})
        assert response.status_code == 416
        assert response.headers["content-range"] == f"bytes */{len(content)}"
    signed_url = client.post(f"/api/v1/queue/{item['id']}/stream-url").json()["url"]
    client.headers.pop("Authorization")
    assert client.get(signed_url, headers={"Range": "bytes=1-2"}).content == content[1:3]
    assert client.get(path).status_code == 401
    assert client.get(signed_url.replace("signature=", "signature=0")).status_code == 401


def test_stream_signature_scoped_expired_and_missing_media(client, ready, settings):
    first, _ = ready()
    second, _ = ready()
    expires = int(time.time()) + 60
    signature = sign_stream(first["id"], expires, settings.stream_secret)
    client.headers.pop("Authorization")
    assert (
        client.get(f"/api/v1/queue/{second['id']}/stream?expires={expires}&signature={signature}").status_code
        == 401
    )
    expired = int(time.time()) - 1
    signature = sign_stream(first["id"], expired, settings.stream_secret)
    assert (
        client.get(f"/api/v1/queue/{first['id']}/stream?expires={expired}&signature={signature}").status_code
        == 401
    )
    client.headers["Authorization"] = f"Bearer {settings.api_token}"
    client.app.state.db.media_path(first).unlink()
    assert client.post(f"/api/v1/queue/{first['id']}/stream-url").status_code == 409


def test_overview_unavailable_and_manual_transcript_is_private(client, ready):
    item, _ = ready()
    path = f"/api/v1/queue/{item['id']}"
    assert client.get(path + "/overview").json()["status"] == "unavailable"
    saved = client.post(
        path + "/transcript", json={"text": "An authorized transcript. The ending is revealed."}
    )
    assert saved.json()["status"] == "saved"
    assert "transcript" not in client.get(path).json()
    overview = client.post(path + "/overview")
    assert overview.status_code == 202 and overview.json()["status"] == "unavailable"
    assert "OPENAI_API_KEY" in overview.json()["error"]
    assert client.get(path + "/stream").status_code == 200
    directory = client.app.state.db.media_root / item["id"]
    assert client.delete(path).status_code == 204
    assert not directory.exists() and client.app.state.db.get(item["id"]) is None


def test_missing_pending_stream_and_large_request(client):
    item = enqueue(client).json()
    assert client.post(f"/api/v1/queue/{item['id']}/stream-url").status_code == 409
    assert (
        client.post("/api/v1/queue", content=b"{}", headers={"Content-Length": str(3 * 1024**2)}).status_code
        == 413
    )


def test_restart_recovers_work_and_missing_files(settings):
    db = Database(settings.data_dir)
    interrupted = db.add("https://media.example.org/a.mp4", "local_a", "A", 200)
    missing = db.add("https://media.example.org/b.mp4", "local_b", "B", 200)
    db.update(interrupted["id"], status="downloading", progress=0.7, overview_status="generating")
    db.update(missing["id"], status="ready", file_path=f"media/{missing['id']}/video.mp4")
    with TestClient(create_app(settings, start_workers=False)):
        assert db.get(interrupted["id"])["status"] == "queued"
        assert db.get(interrupted["id"])["overview_status"] == "queued"
        assert db.get(missing["id"])["status"] == "failed"


def test_media_path_cannot_escape_private_directory(client, ready, tmp_path):
    item, _ = ready()
    escaped = tmp_path / "private.txt"
    escaped.write_text("secret")
    client.app.state.db.update(item["id"], file_path="private.txt")
    assert client.get(f"/api/v1/queue/{item['id']}/stream").status_code == 409
