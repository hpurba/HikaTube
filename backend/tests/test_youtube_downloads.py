from __future__ import annotations

import asyncio
import json
import time
from dataclasses import replace
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread

import pytest

from app.db import Database
from app.media import YOUTUBE_FORMAT, YOUTUBE_STREAM_PROFILE, MediaWorker


@pytest.mark.parametrize("youtube", [True, False])
async def test_only_remote_youtube_downloads_use_stream_profile(settings, monkeypatch, youtube):
    configured = replace(settings, experimental_youtube_enabled=True)
    db = Database(configured.data_dir)
    url = "https://www.youtube.com/watch?v=abcdefghijk" if youtube else "https://media.example.org/a.mp4"
    item = db.add(url, "abcdefghijk" if youtube else "local_fixture", "Fixture", 200)
    worker = MediaWorker(db, configured)
    profiles = []

    async def download(_item, source):
        source.write_bytes(b"fixture source")

    async def prepare(_source, destination, *, profile=None):
        profiles.append(profile)
        destination.write_bytes(b"prepared fixture")
        return {"duration_seconds": 1.0}

    monkeypatch.setattr(worker, "youtube", download)
    monkeypatch.setattr(worker, "direct", download)
    monkeypatch.setattr("app.media.prepare_mp4", prepare)
    await worker.download(item)
    assert profiles == [YOUTUBE_STREAM_PROFILE if youtube else None]
    result = db.get(item["id"])
    assert result["status"] == "ready" and result["progress"] == 1
    assert result["first_started_at"] is None and result["delete_after"] is None


async def test_downloader_uses_bounded_formats_and_installed_runtime_without_remote_components(
    settings, monkeypatch
):
    calls = []

    async def empty_output():
        if False:
            yield b""

    class Process:
        returncode = 0
        stdout = empty_output()

        async def wait(self):
            return 0

    async def subprocess(*args, **kwargs):
        calls.append((args, kwargs))
        source.write_bytes(b"fixture source")
        return Process()

    configured = replace(settings, experimental_youtube_enabled=True)
    db = Database(configured.data_dir)
    item = db.add("https://www.youtube.com/watch?v=abcdefghijk", "abcdefghijk", "Fixture", 200)
    source = configured.data_dir / "source.mp4"
    monkeypatch.setenv("OPENAI_API_KEY", "test-secret-must-not-reach-extractor")
    monkeypatch.setattr("app.media.asyncio.create_subprocess_exec", subprocess)
    await MediaWorker(db, configured).youtube(item, source)
    args, kwargs = calls[0]
    assert args[1] == "-u"
    assert args[args.index("--js-runtimes") + 1] == "deno:/usr/local/bin/deno"
    assert "--no-remote-components" in args and "--no-plugin-dirs" in args
    assert args[args.index("--format") + 1] == YOUTUBE_FORMAT
    for branch in YOUTUBE_FORMAT.split("/"):
        assert "[height<=720]" in branch and "[fps<=30]" in branch and "[vcodec^=avc1]" in branch
    assert not {"--cookies", "--cookies-from-browser", "--remote-components"}.intersection(args)
    assert set(kwargs["env"]) <= {"PATH", "LANG", "LC_ALL", "SSL_CERT_FILE"}


async def test_real_downloader_publishes_identity_before_receiving_media(settings, monkeypatch):
    """Exercise yt-dlp's actual print stage, buffering and non-simulation behavior."""
    db = Database(settings.data_dir)
    item = db.add(
        "https://www.youtube.com/watch?v=abcdefghijk", "abcdefghijk", "YouTube video", 200,
        initial_status="downloading",
    )
    identity = {
        "title": "An early title — 日本語",
        "channel": "Fixture channel",
        "thumbnail": "https://i.ytimg.com/vi/abcdefghijk/hqdefault.jpg",
        "duration": 42,
    }
    observed = []
    content = b"fixture media bytes"

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            # Let the async pipe reader run regardless of subprocess/HTTP thread scheduling.
            deadline = time.monotonic() + 3
            while db.get(item["id"])["title"] != identity["title"] and time.monotonic() < deadline:
                time.sleep(0.01)
            observed.append(db.list_public()[0])
            self.send_response(200)
            self.send_header("Content-Type", "video/mp4")
            self.send_header("Content-Length", str(len(content)))
            self.end_headers()
            self.wfile.write(content)

        def log_message(self, *_args):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = Thread(target=server.serve_forever, daemon=True)
    thread.start()
    info = settings.data_dir / "fixture.info.json"
    info.write_text(json.dumps({
        "id": "abcdefghijk", "extractor": "generic", "extractor_key": "Generic",
        "webpage_url": item["url"], **identity,
        "formats": [{
            "format_id": "fixture", "url": f"http://127.0.0.1:{server.server_port}/video.mp4",
            "ext": "mp4", "vcodec": "avc1", "acodec": "mp4a", "height": 360, "fps": 24,
        }],
    }))
    source = settings.data_dir / "source.mp4"
    real_subprocess = asyncio.create_subprocess_exec

    async def local_fixture_subprocess(*args, **kwargs):
        # Retain every production option; substitute a local extractor result for YouTube.
        return await real_subprocess(*args[:-2], "--load-info-json", str(info), **kwargs)

    monkeypatch.setattr("app.media.asyncio.create_subprocess_exec", local_fixture_subprocess)
    try:
        await asyncio.wait_for(MediaWorker(db, settings).youtube(item, source), timeout=15)
    finally:
        await asyncio.to_thread(server.shutdown)
        server.server_close()
        thread.join(timeout=2)

    assert source.read_bytes() == content  # Printing early must still perform the download.
    assert observed
    for row in observed:
        assert row["title"] == identity["title"]
        assert row["thumbnail_url"] == identity["thumbnail"]
        assert row["channel"] == identity["channel"]
        assert row["duration_seconds"] == identity["duration"]
        assert row["status"] == "downloading"
        assert row["downloaded_bytes"] == 0
