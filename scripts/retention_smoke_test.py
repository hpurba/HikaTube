"""Run in the built container: docker compose exec -T api python < scripts/retention_smoke_test.py

Generate real H.264/AAC clips, import and stream them, then advance an injected
clock through watch-retention boundaries. This uses its own temporary library
and random credentials, never the running service's queue, secrets, or /data.
No network or paid providers are used; import originals remain intact.
"""
from __future__ import annotations

import asyncio
import secrets
import subprocess
import tempfile
import time
from datetime import UTC, datetime, timedelta
from pathlib import Path
from urllib.parse import urlsplit

from fastapi.testclient import TestClient

from app.cli import import_media
from app.db import Database
from app.main import create_app
from app.settings import Settings


class Clock:
    def __init__(self):
        # Keep synthetic observations after real import creation timestamps.
        self.now = datetime.now(UTC) + timedelta(minutes=1)

    def __call__(self) -> datetime:
        return self.now


def make_clip(path: Path, color: str) -> None:
    subprocess.run(
        [
            "ffmpeg", "-nostdin", "-v", "error", "-y",
            "-f", "lavfi", "-i", f"color=c={color}:s=160x90:r=12",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=44100",
            "-t", "1", "-c:v", "libx264", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-movflags", "+faststart", str(path),
        ],
        check=True,
        timeout=30,
    )


def main() -> None:
    with tempfile.TemporaryDirectory(prefix="hikatube-retention-check-") as directory:
        settings = Settings(
            api_token=secrets.token_urlsafe(48),
            stream_secret=secrets.token_urlsafe(48),
            data_dir=Path(directory),
        )
        imports = settings.data_dir / "imports"
        imports.mkdir()
        cases = {}
        for name, color in [
            ("finished", "red"), ("abandoned", "blue"), ("unwatched", "green"),
            ("restart", "yellow"), ("delayed", "purple"),
        ]:
            source = imports / f"{name}.mp4"
            make_clip(source, color)
            cases[name] = asyncio.run(import_media(source, f"Retention check: {name}", settings))
            assert cases[name]["status"] == "ready"
            # Exercise every private-data boundary, including transcription checkpoints.
            db = Database(settings.data_dir)
            managed = db.media_root / cases[name]["id"]
            (managed / "captions.en.vtt").write_text("WEBVTT\n\nThis is synthetic caption data.")
            (managed / "groq-transcript-progress.json").write_text('{"texts":["Synthetic checkpoint"]}')

        originals = {path: path.read_bytes() for path in imports.glob("*.mp4")}
        clock = Clock()
        base = clock.now
        app = create_app(settings, clock=clock)
        headers = {"Authorization": "Bearer " + settings.api_token}

        def item_path(name: str) -> str:
            return "/api/v1/queue/" + cases[name]["id"]

        def report(client: TestClient, name: str, event: str, observed: datetime | None = None) -> dict:
            response = client.post(item_path(name) + "/playback", json={
                "event": event, "occurred_at": (observed or clock.now).isoformat(),
            })
            assert response.status_code == 200, response.text
            return response.json()

        def assert_removed(client: TestClient, name: str) -> None:
            assert client.get(item_path(name)).status_code == 404
            assert app.state.db.get(cases[name]["id"]) is None
            assert not (app.state.db.media_root / cases[name]["id"]).exists()

        def wake_and_wait_for_removal(client: TestClient, name: str) -> None:
            # Wake the actual background worker after advancing time; do not
            # directly remove rows or invoke the deletion endpoint.
            client.portal.call(app.state.cleanup.event.set)
            deadline = time.monotonic() + 3
            while client.get(item_path(name)).status_code != 404:
                assert time.monotonic() < deadline, f"Background cleanup did not remove {name}"
                time.sleep(0.01)
            assert_removed(client, name)

        with TestClient(app, headers=headers) as client:
            ready = client.get("/readyz")
            assert ready.status_code == 200 and ready.json()["cleanup_worker"] is True
            signed_streams = {}
            for name in cases:
                response = client.post(item_path(name) + "/stream-url", json={})
                assert response.status_code == 200
                signed = urlsplit(response.json()["url"])
                stream_path = signed.path + "?" + signed.query
                signed_streams[name] = stream_path
                stream = client.get(stream_path, headers={"Range": "bytes=0-511"})
                assert stream.status_code == 206 and b"ftyp" in stream.content
                # Requesting or buffering a stream must not count as watching it.
                assert client.get(item_path(name)).json()["first_started_at"] is None
                transcript = client.post(item_path(name) + "/transcript", json={"text": "Synthetic private transcript."})
                assert transcript.status_code == 200
                app.state.db.update(cases[name]["id"], overview_status="ready", overview="Synthetic private overview.")

            started = report(client, "finished", "started")
            abandoned = report(client, "abandoned", "started")
            assert datetime.fromisoformat(started["delete_after"]) == base + timedelta(days=2)
            assert abandoned["finished_at"] is None

            clock.now = base + timedelta(minutes=5)
            finished = report(client, "finished", "finished")
            finish_deadline = base + timedelta(hours=1, minutes=5)
            assert datetime.fromisoformat(finished["delete_after"]) == finish_deadline
            # Replays/retries cannot extend either deadline.
            clock.now = base + timedelta(minutes=10)
            assert report(client, "finished", "started")["delete_after"] == finished["delete_after"]
            assert report(client, "finished", "finished")["finished_at"] == finished["finished_at"]
            assert report(client, "abandoned", "started")["delete_after"] == abandoned["delete_after"]

            clock.now = finish_deadline - timedelta(seconds=1)
            client.portal.call(app.state.cleanup.sweep)
            assert client.get(item_path("finished")).status_code == 200
            clock.now = finish_deadline
            wake_and_wait_for_removal(client, "finished")
            assert client.get(signed_streams["finished"], headers={"Authorization": ""}).status_code == 404
            print("PASS: real prepared media, transcript, overview, captions and cache expire at finish + 1 hour; retries do not extend retention")

            clock.now = base + timedelta(days=2) - timedelta(seconds=1)
            client.portal.call(app.state.cleanup.sweep)
            assert client.get(item_path("abandoned")).status_code == 200
            clock.now = base + timedelta(days=2)
            wake_and_wait_for_removal(client, "abandoned")
            print("PASS: unfinished media expires at first playback + 48 hours, with no premature removal")

            report(client, "delayed", "started", observed=base + timedelta(hours=2))
            delayed = report(client, "delayed", "finished", observed=base + timedelta(hours=3))
            assert datetime.fromisoformat(delayed["delete_after"]) == base + timedelta(hours=4)
            wake_and_wait_for_removal(client, "delayed")
            print("PASS: delayed device events preserve the observed watch times and expire already-overdue media immediately")

            report(client, "restart", "started")
            restart_finished = report(client, "restart", "finished")
            restart_deadline = datetime.fromisoformat(restart_finished["delete_after"])

        # Restart before expiry: persisted timestamps and managed data survive.
        clock.now = restart_deadline - timedelta(seconds=1)
        app = create_app(settings, clock=clock)
        with TestClient(app, headers=headers) as client:
            persisted = client.get(item_path("restart"))
            assert persisted.status_code == 200
            assert persisted.json()["delete_after"] == restart_finished["delete_after"]

        # Restart overdue with periodic workers disabled. Startup itself must
        # sweep expired data before it accepts requests.
        clock.now = restart_deadline
        app = create_app(settings, start_workers=False, clock=clock)
        with TestClient(app, headers=headers) as client:
            assert_removed(client, "restart")
            untouched = client.get(item_path("unwatched"))
            assert untouched.status_code == 200 and untouched.json()["delete_after"] is None
            assert client.get(item_path("unwatched") + "/stream").status_code == 200
            remaining = client.get("/api/v1/queue").json()["items"]
            assert [item["id"] for item in remaining] == [cases["unwatched"]["id"]]
        assert all(path.read_bytes() == content for path, content in originals.items())
        print("PASS: deadlines survive restart; overdue data is removed during startup; unwatched media and original imports remain intact")
    print("PASS: isolated retention lifecycle completed; all synthetic temporary data removed, no providers called")


if __name__ == "__main__":
    main()
