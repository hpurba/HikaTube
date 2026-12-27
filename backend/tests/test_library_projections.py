from __future__ import annotations

import sqlite3
from contextlib import contextmanager
from datetime import UTC, datetime, timedelta
from unittest.mock import AsyncMock

from app.db import public_item
from app.recommendations import watch_activity

VIDEO = "abcdefghijk"


def forbid_large_columns(db, monkeypatch, columns):
    connect = db.connect

    @contextmanager
    def protected():
        with connect() as connection:
            connection.set_authorizer(lambda action, table, column, *_:
                sqlite3.SQLITE_DENY if action == sqlite3.SQLITE_READ
                and table == "queue" and column in columns else sqlite3.SQLITE_OK)
            yield connection

    monkeypatch.setattr(db, "connect", protected)


def test_queue_poll_omits_private_transcript_at_sql_boundary_but_preserves_public_payload(
    client, ready, monkeypatch,
):
    item, _ = ready(transcript="Private transcript " * 1000, overview="Existing public overview")
    db = client.app.state.db
    assert db.list()[0]["transcript"] == item["transcript"], "Full internal/CLI reads remain available."
    expected = [public_item(row) for row in db.list()]
    forbid_large_columns(db, monkeypatch, {"transcript"})
    response = client.get("/api/v1/queue")
    assert response.status_code == 200 and response.json()["items"] == expected


def test_activity_and_retention_scan_do_not_read_transcript_or_overview(client, ready, monkeypatch):
    item, _ = ready(transcript="Private transcript", overview="Long overview")
    db = client.app.state.db
    with db.connect() as connection:
        connection.execute(
            "UPDATE queue SET video_id=?,title=? WHERE id=?", (VIDEO, "Ocean waves", item["id"]),
        )
    now = datetime.now(UTC)
    db.record_playback(item["id"], "finished", now)
    forbid_large_columns(db, monkeypatch, {"transcript", "overview"})
    seeds, watched, _ = watch_activity(db)
    assert seeds == [VIDEO] and watched == {VIDEO}
    assert [row["id"] for row in db.due_for_removal(now + timedelta(hours=1))] == [item["id"]]


def test_ready_preview_lookup_never_materializes_library_transcripts_or_calls_provider(
    client, ready, monkeypatch,
):
    item, _ = ready(transcript="Private transcript", overview="Long overview")
    db = client.app.state.db
    with db.connect() as connection:
        connection.execute("UPDATE queue SET video_id=? WHERE id=?", (VIDEO, item["id"]))
    db.add("import:pending", VIDEO, "Pending duplicate", 200)
    resolve = AsyncMock(side_effect=AssertionError("Ready media must not resolve externally"))
    monkeypatch.setattr(client.app.state.previews, "resolve_connected", resolve)
    forbid_large_columns(db, monkeypatch, {"transcript", "overview"})
    response = client.post(f"/api/v1/videos/{VIDEO}/preview", json={})
    assert response.status_code == 200 and f"/queue/{item['id']}/stream?" in response.json()["url"]
    resolve.assert_not_awaited()
