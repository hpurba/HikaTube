from __future__ import annotations

import asyncio
from dataclasses import replace
from datetime import UTC, datetime, timedelta

import pytest
from fastapi.testclient import TestClient

from app.cleanup import QueueCleanup
from app.cli import import_media
from app.db import Database
from app.main import create_app
from app.media import MediaWorker
from app.overview import OverviewWorker
from app.settings import Settings
from app.storage import STORAGE_MARKER, MediaStorageUnavailable


@pytest.fixture
def external_settings(settings):
    configured = replace(settings, storage_id="test-external-library")
    for name in ("media", "imports"):
        directory = configured.data_dir / name
        directory.mkdir()
        (directory / STORAGE_MARKER).write_text(configured.storage_id + "\n")
    return configured


def prepared(db):
    item = db.add("https://media.example.org/a.mp4", "local_a", "A", 200)
    directory = db.media_root / item["id"]
    directory.mkdir()
    (directory / "video.mp4").write_bytes(b"video fixture")
    db.update(item["id"], status="ready", file_path=f"media/{item['id']}/video.mp4")
    return db.get(item["id"])


def test_storage_id_environment(monkeypatch):
    monkeypatch.setenv("HIKATUBE_STORAGE_ID", "mounted-library")
    assert Settings.from_env().storage_id == "mounted-library"


@pytest.mark.parametrize("marker_content", [None, b"another-library", b"\xff", b"x" * 257])
def test_missing_or_wrong_storage_cannot_initialize_a_library(settings, marker_content):
    if marker_content is not None:
        (settings.data_dir / "media").mkdir()
        (settings.data_dir / "media" / STORAGE_MARKER).write_bytes(marker_content)
    with pytest.raises(MediaStorageUnavailable, match="reconnect"):
        Database(settings.data_dir, "expected-library")
    assert not (settings.data_dir / "hikatube.sqlite3").exists()
    assert not (settings.data_dir / "imports").exists()


def test_storage_marker_must_be_a_regular_file(external_settings, tmp_path):
    import os

    marker = external_settings.data_dir / "media" / STORAGE_MARKER
    marker.unlink()
    original = tmp_path / "another-marker"
    original.write_text(external_settings.storage_id)
    marker.symlink_to(original)
    with pytest.raises(MediaStorageUnavailable):
        Database(external_settings.data_dir, external_settings.storage_id)
    marker.unlink()
    os.mkfifo(marker)
    with pytest.raises(MediaStorageUnavailable):
        Database(external_settings.data_dir, external_settings.storage_id)


def test_disconnected_recovery_preserves_library(external_settings):
    db = Database(external_settings.data_dir, external_settings.storage_id)
    item = prepared(db)
    db.media_path(item).unlink()
    before = db.get(item["id"])
    marker = db.media_root / STORAGE_MARKER
    marker.unlink()
    with pytest.raises(MediaStorageUnavailable):
        db.recover()
    assert db.get(item["id"]) == before
    with pytest.raises(MediaStorageUnavailable):
        with TestClient(create_app(external_settings, start_workers=False)):
            pass
    assert db.get(item["id"]) == before
    marker.write_text(external_settings.storage_id)
    db.recover()
    assert db.get(item["id"])["status"] == "failed"


@pytest.mark.parametrize("detached_directory", ["media", "imports"])
def test_disconnect_reports_unready_and_preserves_rows(external_settings, detached_directory):
    with TestClient(create_app(external_settings, start_workers=False)) as client:
        client.headers["Authorization"] = f"Bearer {external_settings.api_token}"
        db = client.app.state.db
        item = prepared(db)
        marker = db.root / detached_directory / STORAGE_MARKER
        marker.unlink()
        response = client.get("/readyz")
        assert response.status_code == 503
        assert response.json()["media_storage"] is False
        assert client.post(f"/api/v1/queue/{item['id']}/stream-url").status_code == 503
        assert client.delete(f"/api/v1/queue/{item['id']}").status_code == 503
        assert db.get(item["id"]) == item
        assert (db.media_root / item["id"] / "video.mp4").read_bytes() == b"video fixture"
        marker.write_text(external_settings.storage_id)
        assert client.get("/readyz").json()["media_storage"] is True
        assert client.get(f"/api/v1/queue/{item['id']}/stream").content == b"video fixture"


async def test_download_disconnect_stays_queued_and_resumes_on_reconnect(external_settings, monkeypatch):
    db = Database(external_settings.data_dir, external_settings.storage_id)
    item = db.add("https://media.example.org/a.mp4", "local_a", "A", 200)
    marker = db.media_root / STORAGE_MARKER
    marker.unlink()
    worker = MediaWorker(db, external_settings)
    worker.poll_interval_seconds = 0.01
    attempts = 0

    async def direct(_item, source):
        nonlocal attempts
        attempts += 1
        source.write_bytes(b"downloaded fixture")
        if attempts == 1:
            marker.unlink()
            raise OSError("Drive disconnected during download")

    async def prepare(source, destination):
        destination.write_bytes(source.read_bytes())
        return {}

    async def wait_for(predicate):
        async with asyncio.timeout(2):
            while not predicate():
                await asyncio.sleep(0.01)

    monkeypatch.setattr(worker, "direct", direct)
    monkeypatch.setattr("app.media.prepare_mp4", prepare)
    task = asyncio.create_task(worker.run())
    try:
        await asyncio.sleep(0.04)
        assert attempts == 0 and db.get(item["id"])["status"] == "queued"
        assert not (db.media_root / item["id"]).exists()
        marker.write_text(external_settings.storage_id)
        await wait_for(lambda: attempts == 1 and db.get(item["id"])["status"] == "queued")
        await asyncio.sleep(0.04)
        assert attempts == 1 and not task.done()
        assert (db.media_root / item["id"] / "source.mp4").exists()
        marker.write_text(external_settings.storage_id)
        await wait_for(lambda: db.get(item["id"])["status"] == "ready")
        assert attempts == 2
        assert db.media_path(db.get(item["id"])).read_bytes() == b"downloaded fixture"
    finally:
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)


async def test_cleanup_waits_for_storage_before_expiring_rows(external_settings):
    db = Database(external_settings.data_dir, external_settings.storage_id)
    item = prepared(db)
    now = datetime.now(UTC)
    db.record_playback(item["id"], "finished", now)
    cleanup = QueueCleanup(
        db, MediaWorker(db, external_settings), OverviewWorker(db, external_settings),
        clock=lambda: now + timedelta(hours=2),
    )
    marker = db.media_root / STORAGE_MARKER
    marker.unlink()
    await cleanup.sweep()
    assert db.get(item["id"]) is not None
    marker.write_text(external_settings.storage_id)
    await cleanup.sweep()
    assert db.get(item["id"]) is None
    assert not (db.media_root / item["id"]).exists()


async def test_overview_and_import_wait_for_storage(external_settings, monkeypatch):
    db = Database(external_settings.data_dir, external_settings.storage_id)
    item = prepared(db)
    db.update(item["id"], overview_status="generating")
    original = db.root / "imports" / "owned.mp4"
    original.write_bytes(b"owned fixture")
    marker = db.root / "imports" / STORAGE_MARKER
    marker.unlink()
    worker = OverviewWorker(db, external_settings)

    async def unexpected_transcript(_item):
        raise AssertionError("Unavailable storage must not invoke a transcript provider")

    monkeypatch.setattr(worker, "transcript", unexpected_transcript)
    await worker.generate(item)
    assert db.get(item["id"])["overview_status"] == "queued"
    before = db.list()
    with pytest.raises(MediaStorageUnavailable):
        await import_media(original, "Owned", external_settings)
    assert db.list() == before
    assert original.read_bytes() == b"owned fixture"
