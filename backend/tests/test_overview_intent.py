from __future__ import annotations

import asyncio
from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace

import httpx
import pytest
from fastapi.testclient import TestClient

from app.cleanup import QueueCleanup
from app.db import MEDIA_FAILED_OVERVIEW_ERROR, Database
from app.main import create_app
from app.media import MediaWorker
from app.overview import CANCELLED_OVERVIEW_ERROR, OverviewWorker


def prepare(db, item):
    directory = db.media_root / item["id"]
    directory.mkdir(exist_ok=True)
    path = directory / "video.mp4"
    path.write_bytes(b"owned isolated media fixture")
    db.update(item["id"], status="ready", file_path=str(path.relative_to(db.root)))


def mocked_summary(monkeypatch, calls):
    original = httpx.AsyncClient

    def handler(request):
        assert request.url == "https://api.openai.com/v1/responses"
        calls.append(request)
        return httpx.Response(200, json={"status": "completed", "output": [{
            "type": "message", "content": [{"type": "output_text", "text": "Spoilers ahead. The end."}],
        }]})

    monkeypatch.setattr(
        httpx, "AsyncClient", lambda **kwargs: original(transport=httpx.MockTransport(handler), **kwargs)
    )


async def wait_for_state(db, item_id, state):
    async with asyncio.timeout(2):
        while db.get(item_id)["overview_status"] != state:
            await asyncio.sleep(0.005)


async def stop(task):
    task.cancel()
    with pytest.raises(asyncio.CancelledError):
        await task


async def test_concurrent_open_requests_wait_for_media_then_generate_once(settings, monkeypatch):
    configured = replace(settings, openai_api_key="mock-key-only")
    db = Database(settings.data_dir)
    opened = db.add("https://media.example.org/opened.mp4", "opened", "Opened", 200,
                    transcript="An owned test transcript with an ending.")
    unopened = db.add("import:unopened", "unopened", "Unopened", 200,
                      transcript="This must not be sent to a provider.")
    prepare(db, unopened)
    path = f"/api/v1/queue/{opened['id']}/overview"
    with TestClient(create_app(configured, start_workers=False)) as client:
        client.headers["Authorization"] = "Bearer " + settings.api_token
        assert client.get(path).json()["status"] == "unavailable"
        assert db.get(unopened["id"])["overview_status"] == "unavailable"
        with ThreadPoolExecutor(max_workers=2) as pool:
            responses = list(pool.map(lambda _value: client.post(path), range(2)))
        assert all(response.status_code == 202 and response.json()["status"] == "queued"
                   for response in responses)
    # The intent survives the requesting screen/app and is idempotent in SQLite.
    db = Database(settings.data_dir)
    assert db.get(opened["id"])["overview_status"] == "queued"
    calls = []
    mocked_summary(monkeypatch, calls)
    worker = OverviewWorker(db, configured)
    assert worker.poll_interval_seconds == 1
    worker.poll_interval_seconds = 0.01
    task = asyncio.create_task(worker.run())
    try:
        await asyncio.sleep(0.04)
        assert not calls and db.get(opened["id"])["overview_status"] == "queued"
        # No overview wakeup is sent when the other worker finishes preparation.
        prepare(db, opened)
        await wait_for_state(db, opened["id"], "ready")
        assert len(calls) == 1
        assert db.request_overview(opened["id"], provider_available=True)["overview_status"] == "ready"
        await asyncio.sleep(0.03)
        assert len(calls) == 1 and db.get(unopened["id"])["overview_status"] == "unavailable"
    finally:
        await stop(task)


def test_model_migration_reuses_existing_summary_without_provider_work(settings, monkeypatch):
    db = Database(settings.data_dir)
    cached_summary = "Spoilers ahead. Existing completed overview from the previous model."
    item = db.add("import:cached", "cached", "Cached video", 200,
                  transcript="An existing transcript with its conclusion.",
                  overview_status="ready", overview=cached_summary)
    prepare(db, item)
    configured = replace(settings, openai_api_key="mock-key-only", openai_model="gpt-6-luna")

    def no_provider(**_kwargs):
        raise AssertionError("Changing the configured model must not regenerate completed summaries")

    monkeypatch.setattr(httpx, "AsyncClient", no_provider)
    with TestClient(create_app(configured)) as client:
        client.headers["Authorization"] = "Bearer " + settings.api_token
        path = f"/api/v1/queue/{item['id']}/overview"
        for _ in range(2):
            result = client.post(path)
            assert result.status_code == 202
            assert result.json() == {"status": "ready", "summary": cached_summary, "error": None}
        assert db.get(item["id"])["overview"] == cached_summary
        assert db.get(item["id"])["transcript"] == item["transcript"]


async def test_failed_media_rejects_waiting_intent_without_provider_work_and_explicit_retry_works(
    settings, monkeypatch
):
    configured = replace(settings, openai_api_key="mock-key-only")
    db = Database(settings.data_dir)
    item = db.add("https://media.example.org/fails.mp4", "fixture", "Fixture", 200,
                  transcript="An owned test transcript.")
    db.request_overview(item["id"], provider_available=True)
    db.update(item["id"], status="failed", error="Private source error must not enter overview response")
    calls = []
    mocked_summary(monkeypatch, calls)
    worker = OverviewWorker(db, configured)
    worker.poll_interval_seconds = 0.01
    task = asyncio.create_task(worker.run())
    try:
        await wait_for_state(db, item["id"], "failed")
        assert db.get(item["id"])["overview_error"] == MEDIA_FAILED_OVERVIEW_ERROR
        assert not calls
        # A failed media item is never blindly queued by repeated screen opens.
        assert db.request_overview(item["id"], provider_available=True)["overview_status"] == "failed"
        prepare(db, item)
        await asyncio.sleep(0.03)
        assert not calls  # A media retry alone does not endlessly retry providers.
        db.request_overview(item["id"], provider_available=True)
        await wait_for_state(db, item["id"], "ready")
        assert len(calls) == 1
    finally:
        await stop(task)


async def test_pending_overview_deletion_removes_durable_intent_and_never_calls_provider(
    settings, monkeypatch
):
    configured = replace(settings, openai_api_key="mock-key-only")
    calls = []
    mocked_summary(monkeypatch, calls)
    with TestClient(create_app(configured, start_workers=False)) as client:
        client.headers["Authorization"] = "Bearer " + settings.api_token
        db = client.app.state.db
        item = db.add("https://media.example.org/deleted.mp4", "fixture", "Fixture", 200)
        path = f"/api/v1/queue/{item['id']}"
        assert client.post(path + "/overview").json()["status"] == "queued"
        assert client.delete(path).status_code == 204
        assert client.post(path + "/overview").status_code == 404
    db = Database(settings.data_dir)
    assert db.get(item["id"]) is None
    worker = OverviewWorker(db, configured)
    worker.poll_interval_seconds = 0.01
    task = asyncio.create_task(worker.run())
    try:
        await asyncio.sleep(0.04)
        assert not calls and task.done() is False
    finally:
        await stop(task)


async def test_inflight_request_dedup_and_worker_restart_preserve_explicit_intent(settings, monkeypatch):
    configured = replace(settings, openai_api_key="mock-key-only")
    db = Database(settings.data_dir)
    item = db.add("import:restart", "fixture", "Fixture", 200, transcript="An owned transcript.")
    prepare(db, item)
    db.request_overview(item["id"], provider_available=True)
    worker = OverviewWorker(db, configured)
    started = asyncio.Event()

    async def interrupted(_item):
        started.set()
        await asyncio.Event().wait()

    monkeypatch.setattr(worker, "generate", interrupted)
    task = asyncio.create_task(worker.run())
    await asyncio.wait_for(started.wait(), 2)
    assert db.request_overview(item["id"], provider_available=True)["overview_status"] == "generating"
    await stop(task)
    assert db.get(item["id"])["overview_status"] == "queued"
    # Also cover a hard-stop state recovered from SQLite, with the media intact.
    db.update(item["id"], overview_status="generating")
    recovered = Database(settings.data_dir)
    recovered.recover()
    assert recovered.get(item["id"])["overview_status"] == "queued"
    calls = []
    mocked_summary(monkeypatch, calls)
    resumed = asyncio.create_task(OverviewWorker(recovered, configured).run())
    try:
        await wait_for_state(recovered, item["id"], "ready")
        assert len(calls) == 1
    finally:
        await stop(resumed)


async def test_failed_removal_leaves_cancelled_overview_retryable_without_automatic_provider_restart(
    settings, monkeypatch
):
    db = Database(settings.data_dir)
    item = db.add("import:cancel", "fixture", "Fixture", 200)
    prepare(db, item)
    db.request_overview(item["id"], provider_available=True)
    worker = OverviewWorker(db, settings)
    worker.poll_interval_seconds = 0.01
    started = asyncio.Event()
    attempts = []

    async def blocked(_item):
        attempts.append(_item["id"])
        started.set()
        await asyncio.Event().wait()

    def failed_filesystem_removal(_path):
        raise OSError("Temporary filesystem error")

    monkeypatch.setattr(worker, "generate", blocked)
    monkeypatch.setattr("app.cleanup.shutil.rmtree", failed_filesystem_removal)
    cleanup = QueueCleanup(db, MediaWorker(db, settings), worker)
    task = asyncio.create_task(worker.run())
    try:
        await asyncio.wait_for(started.wait(), 2)
        with pytest.raises(OSError):
            await cleanup.remove(item["id"])
        retained = db.get(item["id"])
        assert retained["overview_status"] == "failed"
        assert retained["overview_error"] == CANCELLED_OVERVIEW_ERROR
        assert retained["status"] == "ready" and db.media_path(retained).is_file()
        await asyncio.sleep(0.04)
        assert attempts == [item["id"]]  # A failed delete must not restart provider work.
        assert task.done() is False and item["id"] not in db.removing_ids
        assert db.request_overview(item["id"], provider_available=True)["overview_status"] == "queued"
    finally:
        await stop(task)
