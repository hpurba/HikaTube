import sqlite3

import pytest

from app.db import Database


def test_queue_can_persist_an_exact_reordered_id_sequence(tmp_path):
    db = Database(tmp_path)
    first = db.add("https://media.example.org/a", "a", "A", 10)
    second = db.add("https://media.example.org/b", "b", "B", 10)
    third = db.add("https://media.example.org/c", "c", "C", 10)

    db.reorder([first["id"], second["id"], third["id"]])

    assert [item["id"] for item in db.list()] == [first["id"], second["id"], third["id"]]


def test_invalid_queue_orders_do_not_change_the_persisted_order(tmp_path):
    db = Database(tmp_path)
    first = db.add("https://media.example.org/a", "a", "A", 10)
    second = db.add("https://media.example.org/b", "b", "B", 10)
    before = [item["id"] for item in db.list()]
    assert set(before) == {first["id"], second["id"]}

    for invalid_order in ([first["id"]], [first["id"], first["id"]], [first["id"], "missing"]):
        with pytest.raises(ValueError, match="exact permutation"):
            db.reorder(list(invalid_order))
        assert [item["id"] for item in db.list()] == before


def test_new_items_are_inserted_at_top_and_removals_keep_relative_order(tmp_path):
    db = Database(tmp_path)
    first = db.add("https://media.example.org/a", "a", "A", 10)
    second = db.add("https://media.example.org/b", "b", "B", 10)
    third = db.add("https://media.example.org/c", "c", "C", 10)
    db.remove(second["id"])
    assert [x["id"] for x in db.list()] == [third["id"], first["id"]]


def test_legacy_database_migrates_created_order_and_bumps_schema_version(tmp_path):
    path = tmp_path / "hikatube.sqlite3"
    with sqlite3.connect(path) as conn:
        conn.execute(
            """
            CREATE TABLE queue (
                id TEXT PRIMARY KEY,
                url TEXT NOT NULL UNIQUE,
                video_id TEXT NOT NULL,
                title TEXT NOT NULL,
                thumbnail_url TEXT,
                channel TEXT NOT NULL DEFAULT '',
                duration_seconds REAL,
                status TEXT NOT NULL DEFAULT 'queued',
                progress REAL NOT NULL DEFAULT 0,
                downloaded_bytes INTEGER NOT NULL DEFAULT 0,
                total_bytes INTEGER,
                error TEXT,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                file_path TEXT,
                transcript TEXT,
                overview_status TEXT NOT NULL DEFAULT 'unavailable',
                overview TEXT,
                overview_error TEXT,
                permission_confirmed INTEGER NOT NULL DEFAULT 0
            )
            """
        )
        conn.executemany(
            "INSERT INTO queue(id,url,video_id,title,created_at,updated_at) VALUES(?,?,?,?,?,?)",
            [
                ("old", "u1", "v1", "Old", "2025-01-01", "2025"),
                ("new", "u2", "v2", "New", "2025-01-02", "2025"),
                ("tie-first", "u3", "v3", "Tie1", "2025-01-02", "2025"),
            ],
        )
        conn.execute("CREATE INDEX queue_status ON queue(status, created_at)")
        legacy_order = [row[0] for row in conn.execute("SELECT id FROM queue ORDER BY created_at DESC")]
    db = Database(tmp_path)
    assert [x["id"] for x in db.list()] == legacy_order
    with db.connect() as conn:
        assert conn.execute("PRAGMA user_version").fetchone()[0] == 3
    restarted = Database(tmp_path)
    assert [item["id"] for item in restarted.list()] == legacy_order
    assert all(item["queue_position"] is not None for item in restarted.list())


def test_partial_nullable_position_migration_preserves_existing_list_order(tmp_path):
    path = tmp_path / "hikatube.sqlite3"
    with sqlite3.connect(path) as conn:
        conn.execute(
            """
            CREATE TABLE queue (
                id TEXT PRIMARY KEY,
                url TEXT NOT NULL UNIQUE,
                video_id TEXT NOT NULL,
                title TEXT NOT NULL,
                status TEXT NOT NULL DEFAULT 'queued',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                queue_position INTEGER
            )
            """
        )
        conn.executemany(
            "INSERT INTO queue(id,url,video_id,title,created_at,updated_at,queue_position) "
            "VALUES(?,?,?,?,?,?,?)",
            [
                ("later", "u1", "v1", "Later", "2025-01-02", "2025", 1),
                ("unpositioned", "u2", "v2", "Unpositioned", "2025-01-03", "2025", None),
                ("first", "u3", "v3", "First", "2025-01-01", "2025", 0),
            ],
        )
        conn.execute("CREATE UNIQUE INDEX queue_position_unique ON queue(queue_position)")
        legacy_order = [row[0] for row in conn.execute("SELECT id FROM queue ORDER BY queue_position ASC")]

    db = Database(tmp_path)

    assert [item["id"] for item in db.list()] == legacy_order
    assert all(item["queue_position"] is not None for item in db.list())
