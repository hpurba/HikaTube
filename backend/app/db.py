from __future__ import annotations

import sqlite3
import uuid
from contextlib import contextmanager
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any

from .storage import MediaStorageUnavailable, require_storage

MEDIA_FAILED_OVERVIEW_ERROR = "The download failed. Retry the download, then retry the overview."
OPENAI_UNAVAILABLE_ERROR = "Set OPENAI_API_KEY on the backend to enable spoiler overviews."
PUBLIC_ITEM_FIELDS = (
    "id", "video_id", "title", "thumbnail_url", "channel", "duration_seconds", "status", "progress",
    "downloaded_bytes", "total_bytes", "error", "created_at", "updated_at", "overview_status", "overview",
    "first_started_at", "finished_at", "delete_after",
)


def timestamp(value: datetime | None = None) -> str:
    return (value or datetime.now(UTC)).astimezone(UTC).isoformat().replace("+00:00", "Z")


class InvalidPlaybackTimestamp(ValueError):
    pass


class Database:
    def __init__(self, data_dir: Path, storage_id: str = ""):
        self.removing_ids: set[str] = set()
        self.root = data_dir.resolve()
        self.storage_id = storage_id
        self.require_storage()
        self.root.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.media_root = self.root / "media"
        self.media_root.mkdir(exist_ok=True, mode=0o700)
        (self.root / "imports").mkdir(exist_ok=True, mode=0o700)
        self.path = self.root / "hikatube.sqlite3"
        with self.connect() as conn:
            conn.execute("PRAGMA journal_mode=WAL")
            conn.executescript("""
                CREATE TABLE IF NOT EXISTS queue (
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
                    permission_confirmed INTEGER NOT NULL DEFAULT 0,
                    queue_position INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX IF NOT EXISTS queue_status ON queue(status, created_at);
            """)
            # Upgrade the existing queue in place; adding nullable columns preserves unwatched entries.
            columns = {row["name"] for row in conn.execute("PRAGMA table_info(queue)")}
            if "queue_position" not in columns:
                conn.execute("ALTER TABLE queue ADD COLUMN queue_position INTEGER NOT NULL DEFAULT 0")
            # Fill positions on every startup, including partially migrated rows.
            rows = conn.execute(
                """
                SELECT id FROM queue
                ORDER BY queue_position ASC, created_at DESC, rowid ASC
                """
            ).fetchall()
            # Rebuild through negative sentinels to avoid collisions with the unique index.
            conn.execute("DROP INDEX IF EXISTS queue_position_unique")
            conn.executemany(
                "UPDATE queue SET queue_position=? WHERE id=?",
                [(-(i + 1), row["id"]) for i, row in enumerate(rows)],
            )
            conn.executemany(
                "UPDATE queue SET queue_position=? WHERE id=?", [(i, row["id"]) for i, row in enumerate(rows)]
            )
            conn.execute("CREATE UNIQUE INDEX IF NOT EXISTS queue_position_unique ON queue(queue_position)")
            for name in ("first_started_at", "finished_at", "delete_after"):
                if name not in columns:
                    conn.execute(f"ALTER TABLE queue ADD COLUMN {name} TEXT")
            conn.execute("CREATE INDEX IF NOT EXISTS queue_delete_after ON queue(delete_after)")
            version = conn.execute("PRAGMA user_version").fetchone()[0]
            if version < 3:
                conn.execute("PRAGMA user_version=3")
        self.path.chmod(0o600)

    @contextmanager
    def connect(self):
        conn = sqlite3.connect(self.path, timeout=15)
        conn.row_factory = sqlite3.Row
        try:
            with conn:
                yield conn
        finally:
            conn.close()

    def list(self) -> list[dict]:
        with self.connect() as conn:
            return [dict(row) for row in conn.execute("SELECT * FROM queue ORDER BY queue_position ASC")]

    def list_public(self) -> list[dict]:
        # Polling the library must never materialize every private transcript.
        # Column names are fixed application constants, never request input.
        with self.connect() as conn:
            return [dict(row) for row in conn.execute(
                "SELECT " + ",".join(PUBLIC_ITEM_FIELDS) + " FROM queue ORDER BY queue_position ASC")]

    def activity(self) -> list[dict]:
        with self.connect() as conn:
            return [dict(row) for row in conn.execute(
                "SELECT video_id,title,first_started_at FROM queue WHERE first_started_at IS NOT NULL")]

    def ready_videos(self, video_id: str) -> list[dict]:
        with self.connect() as conn:
            return [dict(row) for row in conn.execute(
                "SELECT id,file_path FROM queue WHERE video_id=? AND status='ready' ORDER BY queue_position",
                (video_id,))]

    def reorder(self, item_ids: list[str]) -> list[dict]:
        with self.connect() as conn:
            conn.execute("BEGIN IMMEDIATE")
            existing = [row[0] for row in conn.execute("SELECT id FROM queue ORDER BY queue_position")]
            if (
                len(item_ids) != len(existing)
                or len(set(item_ids)) != len(item_ids)
                or set(item_ids) != set(existing)
            ):
                raise ValueError("Order must be an exact permutation of queue IDs")
            conn.execute("UPDATE queue SET queue_position = -queue_position - 1")
            conn.executemany(
                "UPDATE queue SET queue_position=? WHERE id=?",
                [(i, item_id) for i, item_id in enumerate(item_ids)],
            )
            return [dict(row) for row in conn.execute("SELECT * FROM queue ORDER BY queue_position")]

    def get(self, item_id: str) -> dict | None:
        with self.connect() as conn:
            row = conn.execute("SELECT * FROM queue WHERE id=?", (item_id,)).fetchone()
            return dict(row) if row else None

    def add(
        self,
        url: str,
        video_id: str,
        title: str,
        limit: int,
        *,
        initial_status: str = "queued",
        permission_confirmed: bool = False,
        **fields,
    ) -> dict:
        if initial_status not in {"queued", "downloading", "ready", "failed"}:
            raise ValueError("Invalid initial queue status")
        now, item_id = timestamp(), str(uuid.uuid4())
        with self.connect() as conn:
            conn.execute("BEGIN IMMEDIATE")
            existing = conn.execute("SELECT * FROM queue WHERE url=?", (url,)).fetchone()
            if existing:
                return dict(existing)
            if conn.execute("SELECT COUNT(*) FROM queue").fetchone()[0] >= limit:
                raise ValueError("Queue is full; remove an item before adding another")
            # Temporarily move existing positions out of the target range before shifting.
            conn.execute("UPDATE queue SET queue_position = -queue_position - 1")
            conn.execute("UPDATE queue SET queue_position = -queue_position")
            conn.execute(
                """
                INSERT INTO queue(
                    id, url, video_id, title, created_at, updated_at,
                    status, permission_confirmed, queue_position
                ) VALUES(?,?,?,?,?,?,?,?,0)
                """,
                (item_id, url, video_id, title, now, now, initial_status, int(permission_confirmed)),
            )
        if fields:
            self.update(item_id, **fields)
        return self.get(item_id)  # type: ignore[return-value]

    def update(self, item_id: str, **fields: Any) -> None:
        allowed = {
            "title",
            "thumbnail_url",
            "channel",
            "duration_seconds",
            "status",
            "progress",
            "downloaded_bytes",
            "total_bytes",
            "error",
            "file_path",
            "transcript",
            "overview_status",
            "overview",
            "overview_error",
        }
        if not fields or not fields.keys() <= allowed:
            raise ValueError("Invalid database update")
        fields["updated_at"] = timestamp()
        names = list(fields)
        with self.connect() as conn:
            conn.execute(
                "UPDATE queue SET " + ",".join(f"{name}=?" for name in names) + " WHERE id=?",
                [fields[name] for name in names] + [item_id],
            )

    def claim(self, field: str, pending: str, active: str) -> dict | None:
        if field not in {"status", "overview_status"}:
            raise ValueError("Invalid state field")
        with self.connect() as conn:
            conn.execute("BEGIN IMMEDIATE")
            exclusions = ""
            if field == "overview_status":
                # A durable overview request can predate the prepared media.
                # It must not consume transcript/provider quota until ready.
                exclusions += " AND status='ready'"
            excluded_ids = sorted(self.removing_ids)
            if excluded_ids:
                exclusions += " AND id NOT IN (" + ",".join("?" for _ in excluded_ids) + ")"
            row = conn.execute(
                f"SELECT * FROM queue WHERE {field}=?{exclusions} ORDER BY created_at LIMIT 1",
                [pending, *excluded_ids],
            ).fetchone()
            if not row:
                return None
            conn.execute(
                f"UPDATE queue SET {field}=?, updated_at=? WHERE id=?", (active, timestamp(), row["id"])
            )
            return dict(row)

    def request_overview(self, item_id: str, *, provider_available: bool) -> dict | None:
        """Persist explicit intent once, independently of media readiness."""
        with self.connect() as conn:
            conn.execute("BEGIN IMMEDIATE")
            row = conn.execute("SELECT * FROM queue WHERE id=?", (item_id,)).fetchone()
            if row is None or item_id in self.removing_ids:
                return None
            if row["overview_status"] in {"ready", "generating"}:
                return dict(row)
            if row["status"] == "failed":
                state, error = "failed", MEDIA_FAILED_OVERVIEW_ERROR
            elif row["overview_status"] == "queued":
                return dict(row)
            elif not provider_available:
                state, error = "unavailable", OPENAI_UNAVAILABLE_ERROR
            else:
                state, error = "queued", None
            conn.execute(
                "UPDATE queue SET overview_status=?, overview_error=?, updated_at=? WHERE id=?",
                (state, error, timestamp(), item_id),
            )
            return dict(conn.execute("SELECT * FROM queue WHERE id=?", (item_id,)).fetchone())

    def fail_pending_overviews(self) -> None:
        """A failed download cannot satisfy a waiting explicit overview request."""
        with self.connect() as conn:
            conn.execute(
                "UPDATE queue SET overview_status='failed', overview_error=?, updated_at=? "
                "WHERE overview_status='queued' AND status='failed'",
                (MEDIA_FAILED_OVERVIEW_ERROR, timestamp()),
            )

    def remove(self, item_id: str) -> None:
        with self.connect() as conn:
            conn.execute("DELETE FROM queue WHERE id=?", (item_id,))

    def record_playback(
        self, item_id: str, event: str, now: datetime, occurred_at: str | None = None
    ) -> dict | None:
        """Record earliest valid observations atomically; delayed delivery never extends retention."""
        if event not in {"started", "finished"}:
            raise ValueError("Invalid playback event")
        with self.connect() as conn:
            conn.execute("BEGIN IMMEDIATE")
            row = conn.execute("SELECT * FROM queue WHERE id=?", (item_id,)).fetchone()
            if row is None:
                return None
            if row["status"] != "ready":
                raise ValueError("Only ready videos can record playback")
            observed = now
            if occurred_at is not None:
                try:
                    observed = datetime.fromisoformat(occurred_at)
                except ValueError as exc:
                    raise InvalidPlaybackTimestamp(
                        "occurred_at must be an ISO-8601 date with a timezone"
                    ) from exc
                if observed.tzinfo is None or observed.utcoffset() is None:
                    raise InvalidPlaybackTimestamp("occurred_at must include a timezone")
                if observed > now + timedelta(minutes=5):
                    raise InvalidPlaybackTimestamp("occurred_at is more than five minutes in the future")
                created = datetime.fromisoformat(row["created_at"])
                # Phone timestamps may round to milliseconds or have a small NTP offset.
                if observed < created - timedelta(seconds=5):
                    raise InvalidPlaybackTimestamp(
                        "occurred_at must not be more than five seconds before this queue item was created"
                    )
                observed = min(max(observed, created), now)
            started = (
                min(datetime.fromisoformat(row["first_started_at"]), observed)
                if row["first_started_at"]
                else observed
            )
            finished = datetime.fromisoformat(row["finished_at"]) if row["finished_at"] else None
            if event == "finished":
                finished = min(finished, observed) if finished is not None else observed
            deadline = started + timedelta(days=2)
            if finished is not None:
                deadline = min(deadline, finished + timedelta(hours=1))
            # Preserve an existing earlier deadline even if the server clock moves backward.
            if row["delete_after"] is not None:
                deadline = min(deadline, datetime.fromisoformat(row["delete_after"]))
            conn.execute(
                "UPDATE queue SET first_started_at=?, finished_at=?, delete_after=?, updated_at=? WHERE id=?",
                (
                    timestamp(started),
                    timestamp(finished) if finished is not None else None,
                    timestamp(deadline),
                    timestamp(now),
                    item_id,
                ),
            )
            return dict(conn.execute("SELECT * FROM queue WHERE id=?", (item_id,)).fetchone())

    def due_for_removal(self, now: datetime) -> list[dict]:
        with self.connect() as conn:
            return [
                dict(row)
                for row in conn.execute(
                    "SELECT id,delete_after FROM queue WHERE delete_after IS NOT NULL ORDER BY delete_after",
                )
                # Compare real instants, preserving microseconds at the exact expiry boundary.
                if datetime.fromisoformat(row["delete_after"]) <= now
            ]

    def recover(self) -> None:
        self.require_storage()
        for item in self.list():
            if item["status"] == "downloading":
                if item["url"].startswith("import:"):
                    self.update(
                        item["id"], status="failed", error="Local import was interrupted; re-import the file"
                    )
                else:
                    self.update(item["id"], status="queued", progress=0, downloaded_bytes=0, error=None)
            elif item["status"] == "ready":
                path = self.media_path(item)
                if path is None or not path.is_file():
                    self.require_storage()
                    self.update(
                        item["id"], status="failed", error="Prepared media is missing; retry the download"
                    )
            if item["overview_status"] == "generating":
                self.update(item["id"], overview_status="queued", overview_error=None)
        # A crash between staging a download and committing its row must not leave undeletable private media.
        known_ids = {item["id"] for item in self.list()}
        import shutil

        for entry in self.media_root.iterdir():
            self.require_storage()
            if entry.is_dir() and entry.name not in known_ids:
                shutil.rmtree(entry)
            elif entry.is_dir():
                # Remove audio staging left by a hard container stop; preserve completed text checkpoints.
                for temporary in entry.glob(".transcript-*"):
                    if temporary.is_dir():
                        shutil.rmtree(temporary)

    def require_storage(self) -> None:
        require_storage(self.root, self.storage_id)

    def storage_available(self) -> bool:
        try:
            self.require_storage()
            return True
        except MediaStorageUnavailable:
            return False

    def media_path(self, item: dict) -> Path | None:
        self.require_storage()
        if not item.get("file_path"):
            return None
        path = (self.root / item["file_path"]).resolve()
        if not path.is_relative_to(self.media_root / item["id"]):
            return None
        return path


def public_item(item: dict) -> dict:
    return {key: item.get(key) for key in PUBLIC_ITEM_FIELDS}


def public_overview(item: dict) -> dict:
    return {"status": item["overview_status"], "summary": item["overview"], "error": item["overview_error"]}
