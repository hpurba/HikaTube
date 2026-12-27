from __future__ import annotations

from dataclasses import replace

import pytest

from app.http_security import RequestSecurityMiddleware


def test_unauthenticated_api_never_reads_body_or_echoes_validation(client):
    client.headers.pop("Authorization")
    response = client.post("/api/v1/queue", content="not-json-private-input")
    assert response.status_code == 401
    assert "private-input" not in response.text
    for path in ("/api/v1/openapi.json", "/api/v1/playlists", "/api/v1/unknown"):
        assert client.get(path).status_code == 401
    assert response.headers["cache-control"] == "no-store"
    assert response.headers["referrer-policy"] == "no-referrer"


def test_validation_errors_do_not_echo_oauth_headers_or_transcript_fields(client, ready):
    oauth = "private-oauth-credential-" + "x" * 4096
    response = client.get("/api/v1/config", headers={"X-YouTube-Access-Token": oauth})
    assert response.status_code == 422
    assert oauth not in response.text and "private-oauth" not in response.text
    assert response.json()["detail"][0]["loc"] == ["header", "X-YouTube-Access-Token"]
    item, _ = ready()
    response = client.post(
        f"/api/v1/queue/{item['id']}/transcript",
        json={"text": "Private source text", "private-key-name": {"secret": "private-nested-value"}},
    )
    assert response.status_code == 422
    assert "private-nested-value" not in response.text
    assert "private-key-name" not in response.text
    assert all(set(error) == {"loc", "msg", "type"} for error in response.json()["detail"])


def test_public_rate_limit_cannot_be_bypassed_with_forwarding_headers(client, ready, monkeypatch):
    monkeypatch.setattr("app.http_security.PUBLIC_REQUESTS_PER_MINUTE", 2)
    now = [100.0]
    monkeypatch.setattr("app.http_security.monotonic", lambda: now[0])
    item, content = ready()
    path = f"/api/v1/queue/{item['id']}"
    signed = client.post(path + "/stream-url").json()["url"]
    token = client.headers.pop("Authorization")
    assert client.get("/api/v1/config").status_code == 401
    assert client.get("/api/v1/config").status_code == 401
    response = client.get("/api/v1/config", headers={"X-Forwarded-For": "8.8.8.8"})
    assert response.status_code == 429 and response.headers["retry-after"] == "60"
    assert response.headers["cache-control"] == "no-store"
    assert client.get("/api/v1/config", headers={"Authorization": token}).status_code == 200
    assert client.get(signed, headers={"Range": "bytes=0-2"}).content == content[:3]
    now[0] += 60
    assert client.get("/api/v1/config").status_code == 401


def test_api_rate_limit_preserves_authorized_media_access(client, ready, monkeypatch):
    monkeypatch.setattr("app.http_security.API_REQUESTS_PER_MINUTE", 2)
    item, content = ready()
    path = f"/api/v1/queue/{item['id']}"
    signed = client.post(path + "/stream-url").json()["url"]
    assert client.get("/api/v1/config").status_code == 200
    assert client.get("/api/v1/config").status_code == 429
    assert client.get(path + "/stream").content == content
    client.headers.pop("Authorization")
    assert client.get(signed).content == content


def test_non_ascii_stream_signature_is_rejected_without_server_error(client, ready):
    item, _ = ready()
    signed = client.post(f"/api/v1/queue/{item['id']}/stream-url").json()["url"]
    client.headers.pop("Authorization")
    assert client.get(signed.replace("signature=", "signature=%E2%98%83")).status_code == 401


def test_configured_public_origin_ignores_host_and_forwarding_headers(client, ready, settings):
    client.app.state.settings = replace(settings, public_base_url="https://hikatube.example.org")
    item, _ = ready()
    response = client.post(
        f"/api/v1/queue/{item['id']}/stream-url",
        headers={
            "Host": "attacker.example.org",
            "X-Forwarded-Host": "attacker.example.org",
            "X-Forwarded-Proto": "http",
        },
    )
    assert response.status_code == 200
    assert response.json()["url"].startswith("https://hikatube.example.org/api/v1/queue/")
    assert "attacker.example.org" not in response.text


@pytest.mark.parametrize(
    ("chunks", "lengths", "extra", "expected", "read_count"),
    [
        ([b"12345", b"67890", b"must-not-read"], [b"2"], [], 413, 2),
        ([b"123"], [b"4"], [], 400, 1),
        ([b"123"], [b"3", b"3"], [], 400, 0),
        ([b"123"], [b"3"], [(b"transfer-encoding", b"chunked")], 400, 0),
        ([b"123"], [], [], 411, 0),
    ],
)
async def test_actual_body_limit_and_framing_before_application(
    settings, monkeypatch, chunks, lengths, extra, expected, read_count
):
    monkeypatch.setattr("app.http_security.MAX_BODY_BYTES", 8)
    received = 0
    sent = []

    async def app(*_args):
        pytest.fail("Invalid body must never reach the application")

    async def receive():
        nonlocal received
        chunk = chunks[received]
        received += 1
        return {"type": "http.request", "body": chunk, "more_body": received < len(chunks)}

    async def send(message):
        sent.append(message)

    scope = {
        "type": "http", "method": "POST", "path": "/api/v1/queue", "query_string": b"",
        "headers": [
            (b"authorization", ("Bearer " + settings.api_token).encode()),
            *[(b"content-length", value) for value in lengths], *extra,
        ],
    }
    await RequestSecurityMiddleware(app, lambda: settings)(scope, receive, send)
    assert sent[0]["status"] == expected
    assert received == read_count
    assert (b"cache-control", b"no-store") in sent[0]["headers"]
