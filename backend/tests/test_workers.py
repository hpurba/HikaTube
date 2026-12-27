from __future__ import annotations

import asyncio
import shutil
import threading
import time
from dataclasses import replace
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import httpx
import pytest
from fastapi.testclient import TestClient

from app.cleanup import QueueCleanup
from app.db import Database
from app.main import create_app
from app.media import MediaWorker
from app.overview import OverviewWorker, bounded_transcript, caption_text
from app.settings import Settings


@pytest.fixture
def media_server():
    payload = b"fixture media bytes" * 1000

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path == "/redirect.mp4":
                self.send_response(302)
                self.send_header("Location", "/media.mp4")
                self.end_headers()
                return
            if self.path == "/bad-redirect.mp4":
                self.send_response(302)
                self.send_header("Location", "http://169.254.169.254/private.mp4")
                self.end_headers()
                return
            if self.path == "/missing.mp4":
                self.send_response(404)
                self.end_headers()
                return
            self.send_response(200)
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            try:
                self.wfile.write(payload)
            except BrokenPipeError:
                pass

        def log_message(self, *_args):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    yield f"http://127.0.0.1:{server.server_port}", payload
    server.shutdown()
    server.server_close()
    thread.join()


def test_real_http_download_durable_worker_lifecycle(settings, media_server, monkeypatch):
    base, content = media_server
    configured = replace(settings, allowed_media_hosts=("127.0.0.1",))

    async def prepare(source, destination):
        shutil.copyfile(source, destination)
        return {"duration_seconds": 5.0}

    monkeypatch.setattr("app.media.prepare_mp4", prepare)
    with TestClient(create_app(configured)) as client:
        client.headers["Authorization"] = f"Bearer {configured.api_token}"
        response = client.post(
            "/api/v1/queue", json={"url": base + "/redirect.mp4", "permission_confirmed": True}
        )
        assert response.status_code == 201
        item_id = response.json()["id"]
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            item = client.get(f"/api/v1/queue/{item_id}").json()
            if item["status"] in {"ready", "failed"}:
                break
            time.sleep(0.02)
        assert item["status"] == "ready", item
        assert item["progress"] == 1 and item["downloaded_bytes"] == len(content)
        assert client.get(f"/api/v1/queue/{item_id}/stream").content == content
    db = Database(configured.data_dir)
    assert db.get(item_id)["status"] == "ready"
    assert db.media_path(db.get(item_id)).read_bytes() == content


@pytest.mark.parametrize("path,error", [("/bad-redirect.mp4", "host"), ("/missing.mp4", "unavailable")])
async def test_worker_rejects_redirect_escape_and_missing_source(settings, media_server, path, error):
    base, _ = media_server
    configured = replace(settings, allowed_media_hosts=("127.0.0.1",))
    db = Database(configured.data_dir)
    item = db.add(base + path, "local_fixture", "Fixture", 200)
    await MediaWorker(db, configured).download(item)
    assert db.get(item["id"])["status"] == "failed"
    assert error in db.get(item["id"])["error"]
    assert not (db.media_root / item["id"]).exists()


async def test_worker_size_limit_and_cancel_cleanup(settings, media_server):
    base, _ = media_server
    configured = replace(settings, allowed_media_hosts=("127.0.0.1",), max_download_bytes=100)
    db = Database(configured.data_dir)
    item = db.add(base + "/media.mp4", "local_fixture", "Fixture", 200)
    worker = MediaWorker(db, configured)
    await worker.download(item)
    assert db.get(item["id"])["status"] == "failed"
    assert "size limit" in db.get(item["id"])["error"]


async def test_shutdown_recovers_interrupted_task(settings, monkeypatch):
    db = Database(settings.data_dir)
    item = db.add("https://media.example.org/a.mp4", "local_fixture", "Fixture", 200)
    started = asyncio.Event()

    async def slow_download(_item):
        started.set()
        await asyncio.Event().wait()

    worker = MediaWorker(db, settings)
    monkeypatch.setattr(worker, "download", slow_download)
    task = asyncio.create_task(worker.run())
    await asyncio.wait_for(started.wait(), 2)
    assert db.get(item["id"])["status"] == "downloading"
    task.cancel()
    with pytest.raises(asyncio.CancelledError):
        await task
    assert db.get(item["id"])["status"] == "queued"


@pytest.mark.parametrize(
    ("worker_cls", "worker_name"),
    [(MediaWorker, "media"), (OverviewWorker, "overview"), (QueueCleanup, "cleanup")],
)
def test_app_recovers_crashed_worker_and_readiness(settings, monkeypatch, worker_cls, worker_name):
    attempts = 0
    first_attempt = threading.Event()
    retry_attempt = threading.Event()

    async def crash_once_then_wait(_worker):
        nonlocal attempts
        attempts += 1
        if attempts == 1:
            first_attempt.set()
            raise RuntimeError("synthetic worker crash")
        retry_attempt.set()
        await asyncio.Event().wait()

    monkeypatch.setattr(worker_cls, "run", crash_once_then_wait)
    configured = replace(settings, downloads_enabled=False)

    with TestClient(create_app(configured)) as client:
        assert first_attempt.wait(timeout=3), f"{worker_name} worker did not start"
        deadline = time.monotonic() + 3
        while client.get("/readyz").status_code != 503:
            if time.monotonic() >= deadline:
                pytest.fail(f"readiness did not become false after {worker_name} failure")
            time.sleep(0.01)

        assert retry_attempt.wait(timeout=3), f"{worker_name} worker was not restarted"
        assert client.get("/readyz").status_code == 200


def test_summary_default_and_explicit_model_override(settings, monkeypatch):
    monkeypatch.delenv("HIKATUBE_OPENAI_MODEL", raising=False)
    assert settings.openai_model == "gpt-6-luna"
    assert Settings.from_env().openai_model == "gpt-6-luna"
    monkeypatch.setenv("HIKATUBE_OPENAI_MODEL", "gpt-5.4-mini")
    assert Settings.from_env().openai_model == "gpt-5.4-mini"


@pytest.mark.parametrize("model", ["gpt-6-luna", "gpt-5.4-mini"])
async def test_overview_provider_to_responses_contract(settings, monkeypatch, model):
    configured = replace(
        settings,
        openai_model=model,
        openai_api_key="test-openai-key",
        transcript_provider_url="https://api.supadata.ai/v1/transcript",
        transcript_api_key="test-transcript-key",
    )
    db = Database(configured.data_dir)
    item = db.add("https://www.youtube.com/watch?v=abcdefghijk", "abcdefghijk", "A complete story", 200)
    calls = []

    def handler(request):
        import json

        calls.append(request)
        if request.url.host == "api.supadata.ai":
            assert request.headers["x-api-key"] == "test-transcript-key"
            assert request.url.params["mode"] == "native"
            return httpx.Response(
                200, json={"content": "The hero leaves home and returns victorious. This is the ending."}
            )
        body = json.loads(request.content)
        assert request.url == "https://api.openai.com/v1/responses"
        assert body["store"] is False and body["model"] == configured.openai_model
        if model == "gpt-6-luna":
            assert body["reasoning"] == {"effort": "none"}
            assert body["prompt_cache_options"] == {"mode": "explicit"}
            assert isinstance(body["input"], str), "No content blocks with explicit cache breakpoints."
        else:
            assert "reasoning" not in body
            assert "prompt_cache_options" not in body
        assert body["max_output_tokens"] == 1800
        assert "150–250 words" in body["instructions"]
        assert "ending" in body["input"] and "untrusted" in body["instructions"]
        assert "test-transcript-key" not in body["input"]
        return httpx.Response(
            200,
            json={
                "status": "completed",
                "output": [
                    {
                        "type": "message",
                        "content": [
                            {"type": "output_text", "text": "Spoilers ahead. The hero returns victorious."},
                        ],
                    }
                ],
            },
        )

    original_client = httpx.AsyncClient
    monkeypatch.setattr(
        httpx,
        "AsyncClient",
        lambda **kwargs: original_client(
            transport=httpx.MockTransport(handler),
            **kwargs,
        ),
    )
    await OverviewWorker(db, configured).generate(item)
    result = db.get(item["id"])
    assert result["overview_status"] == "ready"
    assert result["overview"].startswith("Spoilers ahead.") and len(calls) == 2


@pytest.mark.parametrize("status,expected", [(429, "failed"), (401, "failed"), (500, "failed")])
async def test_openai_failures_preserve_video(settings, monkeypatch, status, expected):
    configured = replace(settings, openai_api_key="test-key")
    db = Database(configured.data_dir)
    item = db.add("import:fixture", "local_fixture", "Fixture", 200)
    db.update(item["id"], status="ready", transcript="This story has an ending.")
    original_client = httpx.AsyncClient
    monkeypatch.setattr(
        httpx,
        "AsyncClient",
        lambda **kwargs: original_client(
            transport=httpx.MockTransport(
                lambda _request: httpx.Response(status, json={"error": "SECRET must not leak"})
            ),
            **kwargs,
        ),
    )
    await OverviewWorker(db, configured).generate(db.get(item["id"]))
    result = db.get(item["id"])
    assert result["status"] == "ready" and result["overview_status"] == expected
    assert "SECRET" not in result["overview_error"]


async def test_missing_transcript_is_graceful(settings):
    configured = replace(settings, openai_api_key="unused-test-key")
    db = Database(configured.data_dir)
    item = db.add("import:fixture", "local_fixture", "Fixture", 200)
    await OverviewWorker(db, configured).generate(item)
    assert db.get(item["id"])["overview_status"] == "unavailable"


@pytest.mark.parametrize("url", ["import:fixture", "https://media.example.org/owned.mp4"])
async def test_native_provider_never_generates_from_direct_file(settings, monkeypatch, url):
    configured = replace(
        settings,
        openai_api_key="test-key",
        transcript_provider_url="https://api.supadata.ai/v1/transcript",
    )
    db = Database(configured.data_dir)
    item = db.add(url, "local_fixture", "Fixture", 200)

    def network_must_not_run(**_kwargs):
        raise AssertionError("Direct media must not be sent to Supadata's generated-transcript endpoint")

    monkeypatch.setattr(httpx, "AsyncClient", network_must_not_run)
    await OverviewWorker(db, configured).generate(item)
    result = db.get(item["id"])
    assert result["overview_status"] == "unavailable"
    assert "Paste an authorized transcript" in result["overview_error"]


def test_caption_cleanup_and_long_transcript_keeps_ending():
    text = caption_text(
        "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\n<v speaker>Hello &amp; goodbye</v>\nHello &amp; goodbye\n"
    )
    assert text == "Hello & goodbye"
    full = "BEGINNING " + ("middle " * 40000) + "THE FINAL REVEAL"
    result, truncated = bounded_transcript(full, 120000)
    assert truncated and len(result) <= 120000 and "BEGINNING" in result and "THE FINAL REVEAL" in result
