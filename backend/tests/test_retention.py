from __future__ import annotations

import asyncio
import sqlite3
from datetime import UTC, datetime, timedelta

import pytest
from fastapi.testclient import TestClient

from app.cleanup import QueueCleanup
from app.db import Database, timestamp
from app.main import create_app
from app.media import MediaWorker
from app.overview import OverviewWorker

BASE = datetime(2026, 11, 6, 12, tzinfo=UTC)


class Clock:
    def __init__(self, now=BASE):
        self.now = now

    def __call__(self):
        return self.now


def prepared(db, *, created=BASE - timedelta(days=3), **fields):
    item = db.add(f"import:{len(db.list())}", "local_fixture", "Kept video", 200)
    directory = db.media_root / item["id"]
    directory.mkdir()
    (directory / "video.mp4").write_bytes(b"managed MP4")
    (directory / "captions.vtt").write_text("Private captions")
    (directory / "groq-transcript-progress.json").write_text("Private cached transcription")
    db.update(
        item["id"], status="ready", file_path=f"media/{item['id']}/video.mp4",
        transcript="Private transcript", overview="Private summary", **fields,
    )
    with db.connect() as conn:
        conn.execute("UPDATE queue SET created_at=? WHERE id=?", (timestamp(created), item["id"]))
    return db.get(item["id"])


@pytest.fixture
def timed_client(settings):
    clock = Clock()
    with TestClient(create_app(settings, start_workers=False, clock=clock)) as client:
        client.headers["Authorization"] = f"Bearer {settings.api_token}"
        yield client, clock


def test_existing_v1_database_migrates_without_resetting_queue(settings):
    path = settings.data_dir / "hikatube.sqlite3"
    with sqlite3.connect(path) as conn:
        conn.executescript("""
            CREATE TABLE queue (
                id TEXT PRIMARY KEY, url TEXT NOT NULL UNIQUE, video_id TEXT NOT NULL,
                title TEXT NOT NULL, thumbnail_url TEXT, channel TEXT NOT NULL DEFAULT '',
                duration_seconds REAL, status TEXT NOT NULL DEFAULT 'queued',
                progress REAL NOT NULL DEFAULT 0, downloaded_bytes INTEGER NOT NULL DEFAULT 0,
                total_bytes INTEGER, error TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
                file_path TEXT, transcript TEXT, overview_status TEXT NOT NULL DEFAULT 'unavailable',
                overview TEXT, overview_error TEXT, permission_confirmed INTEGER NOT NULL DEFAULT 1
            );
            PRAGMA user_version=1;
        """)
        conn.execute(
            "INSERT INTO queue(id,url,video_id,title,created_at,updated_at,status,transcript,overview) "
            "VALUES(?,?,?,?,?,?,?,?,?)",
            ("old-item", "import:old", "local_old", "Existing title", timestamp(BASE), timestamp(BASE),
             "ready", "Existing private transcript", "Existing summary"),
        )
    db = Database(settings.data_dir)
    item = db.get("old-item")
    assert item["title"] == "Existing title" and item["status"] == "ready"
    assert item["transcript"] == "Existing private transcript" and item["overview"] == "Existing summary"
    assert all(item[key] is None for key in ("first_started_at", "finished_at", "delete_after"))
    with db.connect() as conn:
        assert conn.execute("PRAGMA user_version").fetchone()[0] == 3
    assert Database(settings.data_dir).get("old-item") == item


def test_playback_server_clock_finish_replays_and_restart(timed_client, settings):
    client, clock = timed_client
    item = prepared(client.app.state.db)
    route = f"/api/v1/queue/{item['id']}/playback"
    started = client.post(route, json={"event": "started"}).json()
    assert started["first_started_at"] == timestamp(BASE)
    assert started["finished_at"] is None
    assert started["delete_after"] == timestamp(BASE + timedelta(days=2))
    clock.now += timedelta(minutes=20)
    finished = client.post(route, json={"event": "finished"}).json()
    assert finished["finished_at"] == timestamp(clock.now)
    assert finished["delete_after"] == timestamp(clock.now + timedelta(hours=1))
    clock.now += timedelta(minutes=10)
    for event in ("started", "finished"):
        replay = client.post(route, json={"event": event}).json()
        for field in ("first_started_at", "finished_at", "delete_after"):
            assert replay[field] == finished[field]
    assert Database(settings.data_dir).get(item["id"])["delete_after"] == finished["delete_after"]


def test_finish_without_start_and_out_of_order_offline_events(timed_client):
    client, clock = timed_client
    item = prepared(client.app.state.db)
    route = f"/api/v1/queue/{item['id']}/playback"
    finish_time = clock.now - timedelta(hours=3)
    finish = client.post(route, json={"event": "finished", "occurred_at": timestamp(finish_time)}).json()
    assert finish["first_started_at"] == finish["finished_at"] == timestamp(finish_time)
    assert finish["delete_after"] == timestamp(finish_time + timedelta(hours=1))
    first_start = clock.now - timedelta(hours=4)
    result = client.post(route, json={"event": "started", "occurred_at": timestamp(first_start)}).json()
    assert result["first_started_at"] == timestamp(first_start)
    assert result["finished_at"] == finish["finished_at"]
    # An earlier delayed finish also moves the deadline earlier; repeated later reports cannot extend it.
    earlier_finish = finish_time - timedelta(minutes=5)
    result = client.post(route, json={"event": "finished", "occurred_at": timestamp(earlier_finish)}).json()
    assert result["finished_at"] == timestamp(earlier_finish)
    assert result["delete_after"] == timestamp(earlier_finish + timedelta(hours=1))


def test_earlier_finish_keeps_start_at_or_before_finish(timed_client):
    client, _ = timed_client
    item = prepared(client.app.state.db)
    route = f"/api/v1/queue/{item['id']}/playback"
    client.post(route, json={"event": "started"})
    earlier = BASE - timedelta(minutes=20)
    result = client.post(route, json={"event": "finished", "occurred_at": timestamp(earlier)}).json()
    assert result["first_started_at"] == result["finished_at"] == timestamp(earlier)


@pytest.mark.parametrize("elapsed,expected", [(4, 5), (47.5, 48), (49, 48)])
def test_earliest_of_finished_and_abandoned_deadlines(settings, elapsed, expected):
    db = Database(settings.data_dir)
    item = prepared(db)
    db.record_playback(item["id"], "started", BASE)
    result = db.record_playback(item["id"], "finished", BASE + timedelta(hours=elapsed))
    assert result["delete_after"] == timestamp(BASE + timedelta(hours=expected))


@pytest.mark.parametrize("event,lifetime", [("started", timedelta(days=2)), ("finished", timedelta(hours=1))])
async def test_expiry_exact_boundary_and_unwatched_retention(settings, event, lifetime):
    db = Database(settings.data_dir)
    item = prepared(db)
    unwatched = prepared(db)
    clock = Clock()
    cleanup = QueueCleanup(db, MediaWorker(db, settings), OverviewWorker(db, settings), clock=clock)
    db.record_playback(item["id"], event, clock.now)
    clock.now = BASE + lifetime - timedelta(microseconds=1)
    await cleanup.sweep()
    assert db.get(item["id"]) is not None
    clock.now += timedelta(microseconds=1)
    await cleanup.sweep()
    assert db.get(item["id"]) is None
    assert not (db.media_root / item["id"]).exists()
    clock.now += timedelta(days=365)
    await cleanup.sweep()
    assert db.get(unwatched["id"]) is not None


@pytest.mark.parametrize("value", [
    "not-a-date", "2026-11-06T12:00:00", "2026-11-06T12:05:01Z", "2026-11-01T12:00:00Z", 123,
])
def test_invalid_client_clock_is_rejected_without_arming_deletion(timed_client, value):
    client, _ = timed_client
    item = prepared(client.app.state.db)
    result = client.post(
        f"/api/v1/queue/{item['id']}/playback", json={"event": "started", "occurred_at": value}
    )
    assert result.status_code == 422
    assert client.app.state.db.get(item["id"])["delete_after"] is None


def test_allowed_future_clock_is_clamped_and_timezone_is_normalized(timed_client):
    client, _ = timed_client
    item = prepared(client.app.state.db)
    result = client.post(
        f"/api/v1/queue/{item['id']}/playback",
        json={"event": "started", "occurred_at": "2026-11-06T04:05:00-08:00"},
    )
    assert result.status_code == 200
    assert result.json()["first_started_at"] == timestamp(BASE)
    assert result.json()["delete_after"] == timestamp(BASE + timedelta(days=2))


@pytest.mark.parametrize("skew", [timedelta(microseconds=1), timedelta(milliseconds=1), timedelta(seconds=5)])
def test_phone_rounding_or_small_clock_skew_clamps_to_queue_creation(timed_client, skew):
    client, clock = timed_client
    created = BASE + timedelta(microseconds=800_000)
    clock.now = BASE + timedelta(seconds=1)
    item = prepared(client.app.state.db, created=created)
    result = client.post(
        f"/api/v1/queue/{item['id']}/playback",
        json={"event": "started", "occurred_at": timestamp(created - skew)},
    )
    assert result.status_code == 200
    assert result.json()["first_started_at"] == timestamp(created)
    assert result.json()["delete_after"] == timestamp(created + timedelta(days=2))


def test_phone_clock_before_creation_beyond_tolerance_is_rejected(timed_client):
    client, _ = timed_client
    item = prepared(client.app.state.db, created=BASE)
    result = client.post(
        f"/api/v1/queue/{item['id']}/playback",
        json={"event": "finished", "occurred_at": timestamp(BASE - timedelta(seconds=5, microseconds=1))},
    )
    assert result.status_code == 422
    assert client.app.state.db.get(item["id"])["delete_after"] is None


def test_playback_requires_auth_ready_item_and_valid_shape(timed_client):
    client, _ = timed_client
    db = client.app.state.db
    item = prepared(db)
    route = f"/api/v1/queue/{item['id']}/playback"
    assert client.post(route, json={"event": "paused"}).status_code == 422
    assert client.post(route, json={"event": "started", "delete_after": timestamp(BASE)}).status_code == 422
    assert client.post("/api/v1/queue/missing/playback", json={"event": "started"}).status_code == 404
    db.update(item["id"], status="queued")
    assert client.post(route, json={"event": "started"}).status_code == 409
    client.headers.pop("Authorization")
    assert client.post(route, json={"event": "finished"}).status_code == 401


def test_startup_cleans_overdue_data_and_preserves_imports_and_backups(settings):
    db = Database(settings.data_dir)
    expired = prepared(db)
    unwatched = prepared(db)
    db.record_playback(expired["id"], "finished", BASE)
    original = db.root / "imports" / "original.mp4"
    original.write_bytes(b"original source")
    backup = db.root / "backups" / "keep.sqlite3"
    backup.parent.mkdir()
    backup.write_bytes(b"existing backup")
    app = create_app(settings, start_workers=False, clock=Clock(BASE + timedelta(hours=2)))
    with TestClient(app) as client:
        assert client.app.state.db.get(expired["id"]) is None
        assert not (db.media_root / expired["id"]).exists()
        assert client.app.state.db.get(unwatched["id"]) is not None
        assert original.read_bytes() == b"original source"
        assert backup.read_bytes() == b"existing backup"


@pytest.mark.parametrize("active_kind", ["media", "overview"])
async def test_sweeper_runs_independently_and_cancels_each_active_worker(settings, monkeypatch, active_kind):
    db = Database(settings.data_dir)
    item = prepared(db)
    db.record_playback(item["id"], "finished", BASE)
    db.update(item["id"], status="queued" if active_kind == "media" else "ready", overview_status="queued")
    media, overviews = MediaWorker(db, settings), OverviewWorker(db, settings)
    media_started, overview_started = asyncio.Event(), asyncio.Event()
    canceled = set()
    racing_claims = []

    async def active_media(_item):
        media_started.set()
        try:
            await asyncio.Event().wait()
        finally:
            canceled.add("media")
            db.update(item["id"], status="queued")
            racing_claims.append(db.claim("status", "queued", "downloading"))

    async def active_overview(_item):
        overview_started.set()
        try:
            await asyncio.Event().wait()
        finally:
            canceled.add("overview")
            # Simulate pending work becoming available while removal awaits child cancellation.
            db.update(item["id"], status="queued")
            racing_claims.append(db.claim("status", "queued", "downloading"))

    monkeypatch.setattr(media, "download", active_media)
    monkeypatch.setattr(overviews, "generate", active_overview)
    clock = Clock(BASE)
    cleanup = QueueCleanup(db, media, overviews, clock=clock)
    removed = asyncio.Event()
    original_remove = cleanup.remove

    async def observed_remove(item_id):
        result = await original_remove(item_id)
        removed.set()
        return result

    monkeypatch.setattr(cleanup, "remove", observed_remove)
    tasks = [asyncio.create_task(worker.run()) for worker in (media, overviews, cleanup)]
    try:
        await asyncio.wait_for((media_started if active_kind == "media" else overview_started).wait(), 2)
        clock.now += timedelta(hours=1)
        cleanup.event.set()
        await asyncio.wait_for(removed.wait(), 2)
        assert canceled == {active_kind}
        assert racing_claims == [None]
        assert db.get(item["id"]) is None and not (db.media_root / item["id"]).exists()
        assert all(not task.done() for task in tasks)
        assert cleanup.interval_seconds <= 60
    finally:
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)


async def test_cleanup_failure_keeps_durable_deadline_for_next_sweep(settings, monkeypatch):
    db = Database(settings.data_dir)
    item = prepared(db)
    db.record_playback(item["id"], "finished", BASE)
    cleanup = QueueCleanup(db, MediaWorker(db, settings), OverviewWorker(db, settings),
                           clock=Clock(BASE + timedelta(hours=1)))
    from app import cleanup as cleanup_module

    original = cleanup_module.shutil.rmtree

    def fail(_path):
        raise OSError("temporary storage failure")

    monkeypatch.setattr(cleanup_module.shutil, "rmtree", fail)
    await cleanup.sweep()
    assert db.get(item["id"])["delete_after"] == timestamp(BASE + timedelta(hours=1))
    assert (db.media_root / item["id"] / "video.mp4").exists()
    monkeypatch.setattr(cleanup_module.shutil, "rmtree", original)
    await cleanup.sweep()
    assert db.get(item["id"]) is None


def test_readiness_includes_cleanup_worker_and_detects_failure(settings):
    with TestClient(create_app(settings)) as client:
        assert client.get("/readyz").json()["cleanup_worker"] is True
        client.portal.call(client.app.state.cleanup_task.cancel)
        response = client.get("/readyz")
        assert response.status_code == 503
        assert response.json()["cleanup_worker"] is False


async def test_slow_directory_removal_yields_and_cancellation_keeps_worker_exclusion(settings, monkeypatch):
    import threading

    from app import cleanup as cleanup_module

    db = Database(settings.data_dir)
    item = prepared(db)
    db.update(item["id"], status="queued")
    cleanup = QueueCleanup(db, MediaWorker(db, settings), OverviewWorker(db, settings))
    entered, release = threading.Event(), threading.Event()
    original = cleanup_module.remove_directory

    def slow_remove(path):
        entered.set()
        assert release.wait(timeout=3), "Removal blocked the event loop instead of yielding."
        original(path)

    monkeypatch.setattr(cleanup_module, "remove_directory", slow_remove)
    removal = asyncio.create_task(cleanup.remove(item["id"]))
    try:
        assert await asyncio.wait_for(asyncio.to_thread(entered.wait, 1), timeout=2)
        # Other requests can run while filesystem work is still pending.
        await asyncio.sleep(0)
        assert not removal.done() and cleanup.lock.locked()
        for _ in range(2):
            removal.cancel()
            await asyncio.sleep(0)
            assert not removal.done()
            assert item["id"] in db.removing_ids
            assert db.claim("status", "queued", "downloading") is None
        release.set()
        with pytest.raises(asyncio.CancelledError):
            await removal
        assert db.get(item["id"]) is None
        assert not (db.media_root / item["id"]).exists()
        assert not db.removing_ids and not cleanup.lock.locked()
    finally:
        release.set()
        await asyncio.gather(removal, return_exceptions=True)
