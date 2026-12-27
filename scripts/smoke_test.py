#!/usr/bin/env python3
"""Exercise the real running Docker service with owned synthetic media, without API credits."""
from __future__ import annotations

import json
import argparse
import subprocess
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path
from datetime import datetime

ROOT = Path(__file__).resolve().parents[1]


def compose(*arguments: str) -> str:
    result = subprocess.run(
        ["docker", "compose", *arguments], cwd=ROOT, capture_output=True, text=True,
    )
    if result.returncode:
        # Do not print arbitrary command output: service errors can include configuration.
        raise RuntimeError("Docker smoke-test command failed; inspect the local container logs")
    return result.stdout


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verify-cleanup", action="store_true", help="Expire only this synthetic test item and wait for the live cleanup worker")
    arguments = parser.parse_args()
    configuration: dict[str, str] = {}
    for line in (ROOT / ".env").read_text().splitlines():
        if line and not line.lstrip().startswith("#") and "=" in line:
            key, value = line.split("=", 1)
            configuration[key.strip()] = value.strip().strip("\"'")
    port = int(configuration.get("HIKATUBE_PORT", "8765"))
    origin = f"http://127.0.0.1:{port}"
    token = configuration["HIKATUBE_API_TOKEN"]

    def request(path: str, method: str = "GET", body=None, authenticated: bool = True, headers=None):
        target = origin + path
        request_headers = dict(headers or {})
        if authenticated:
            request_headers["Authorization"] = "Bearer " + token
        payload = None
        if body is not None:
            payload = json.dumps(body).encode()
            request_headers["Content-Type"] = "application/json"
        req = urllib.request.Request(target, data=payload, headers=request_headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=15) as response:
                return response.status, response.headers, response.read()
        except urllib.error.HTTPError as response:
            return response.code, response.headers, response.read()

    def ready():
        for _ in range(40):
            try:
                if request("/readyz", authenticated=False)[0] == 200:
                    return
            except (OSError, urllib.error.URLError):
                pass
            time.sleep(0.5)
        raise RuntimeError("Backend did not become ready")

    ready()
    assert request("/api/v1/queue", authenticated=False)[0] == 401, "Queue must require authentication"
    assert request("/api/v1/config")[0] == 200, "Authenticated config request failed"
    print("PASS: readiness and API authentication")

    name = "hikatube-smoke-" + uuid.uuid4().hex
    source = f"/data/imports/{name}.mp4"
    item_id = None
    try:
        compose(
            "exec", "-T", "api", "ffmpeg", "-nostdin", "-v", "error", "-y",
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=44100",
            "-t", "4", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac",
            "-movflags", "+faststart", source,
        )
        imported = json.loads(compose("exec", "-T", "api", "python", "-m", "app.cli", "import", source, "--title", "HikaTube smoke test"))
        item_id = imported["id"]
        status, _, payload = request(f"/api/v1/queue/{item_id}")
        assert status == 200
        item = json.loads(payload)
        assert item["status"] == "ready", "Imported media should be ready"
        assert item["duration_seconds"] > 3
        status, _, payload = request(f"/api/v1/queue/{item_id}/stream-url", "POST", {})
        assert status == 200
        signed = urllib.parse.urlsplit(json.loads(payload)["url"])
        path = signed.path + "?" + signed.query
        status, headers, chunk = request(path, authenticated=False, headers={"Range": "bytes=0-1023"})
        assert status == 206 and len(chunk) == 1024
        assert headers["Content-Range"].startswith("bytes 0-1023/")
        assert b"ftyp" in chunk, "Response should contain an MP4 header"
        assert request(path, "HEAD", authenticated=False)[0] == 200
        assert request(path, authenticated=False, headers={"Range": "bytes=999999999999-"})[0] == 416
        unsigned = signed.path
        assert request(unsigned, authenticated=False)[0] in {401, 403, 422}
        print("PASS: MP4 import, signed playback, HEAD, byte seeking and invalid ranges")

        status, _, _ = request(f"/api/v1/queue/{item_id}/transcript", "POST", {"text": "This is a user-owned synthetic test clip with moving colors and a tone. It ends after four seconds."})
        assert status in {200, 201, 202}, "Manual transcript upload failed"
        assert request(f"/api/v1/queue/{item_id}/overview")[0] == 200
        print("PASS: manual transcript and overview status without API spending")

        playback_path = f"/api/v1/queue/{item_id}/playback"
        status, _, payload = request(playback_path, "POST", {"event": "started"})
        assert status == 200
        started = json.loads(payload)
        start_time = datetime.fromisoformat(started["first_started_at"].replace("Z", "+00:00"))
        first_deadline = datetime.fromisoformat(started["delete_after"].replace("Z", "+00:00"))
        assert (first_deadline - start_time).total_seconds() == 48 * 3600
        status, _, payload = request(playback_path, "POST", {"event": "finished"})
        assert status == 200
        finished = json.loads(payload)
        finish_time = datetime.fromisoformat(finished["finished_at"].replace("Z", "+00:00"))
        deadline = datetime.fromisoformat(finished["delete_after"].replace("Z", "+00:00"))
        assert (deadline - finish_time).total_seconds() == 3600
        status, _, payload = request(playback_path, "POST", {"event": "started"})
        replayed = json.loads(payload)
        assert status == 200 and replayed["delete_after"] == finished["delete_after"]
        assert replayed["first_started_at"] == started["first_started_at"]
        print("PASS: watch deadlines are 48 hours from first start or one hour from finish; replay does not extend them")

        compose("restart", "api")
        ready()
        status, _, payload = request(f"/api/v1/queue/{item_id}")
        assert status == 200 and json.loads(payload)["status"] == "ready"
        restored = json.loads(payload)
        assert restored["delete_after"] == finished["delete_after"]
        assert restored["first_started_at"] == started["first_started_at"]
        assert request(path, authenticated=False, headers={"Range": "bytes=-512"})[0] == 206
        print("PASS: queue, media and stream signature survive container restart")

        if arguments.verify_cleanup:
            # Accelerate the clock only for this script's unique synthetic entry.
            # The service must then delete it through its real periodic worker.
            compose("exec", "-T", "api", "python", "-c", """
from datetime import UTC, datetime, timedelta
import sqlite3, sys
now = datetime.now(UTC)
stamp = lambda value: value.isoformat().replace('+00:00', 'Z')
with sqlite3.connect('/data/hikatube.sqlite3') as connection:
    changed = connection.execute(
        'UPDATE queue SET created_at=?, first_started_at=?, finished_at=?, delete_after=? WHERE id=? AND title=?',
        (stamp(now-timedelta(days=3)), stamp(now-timedelta(days=2, seconds=5)), stamp(now-timedelta(hours=1, seconds=5)), stamp(now-timedelta(seconds=5)), sys.argv[1], 'HikaTube smoke test'),
    ).rowcount
    assert changed == 1, 'Only the synthetic smoke entry may be expired'
""", item_id)
            print("Waiting for the live cleanup worker to remove the expired synthetic item…", flush=True)
            timeout = time.monotonic() + 75
            while time.monotonic() < timeout:
                if request(f"/api/v1/queue/{item_id}")[0] == 404:
                    break
                time.sleep(1)
            else:
                raise AssertionError("Live cleanup worker did not remove overdue media within 75 seconds")
            compose("exec", "-T", "api", "python", "-c", "from pathlib import Path; import sys; assert not Path('/data/media', sys.argv[1]).exists(); assert Path(sys.argv[2]).is_file()", item_id, source)
            assert request(path, authenticated=False)[0] == 404
            print("PASS: live automatic cleanup removed overdue queue/media/transcript data while preserving the import original")
    finally:
        if item_id is not None:
            status, _, _ = request(f"/api/v1/queue/{item_id}", "DELETE")
            assert status in {200, 204, 404}, "Smoke item cleanup failed"
        compose("exec", "-T", "api", "python", "-c", "from pathlib import Path; import sys; Path(sys.argv[1]).unlink(missing_ok=True)", source)
    print("PASS: synthetic media removed; no provider credits used")


if __name__ == "__main__":
    main()
