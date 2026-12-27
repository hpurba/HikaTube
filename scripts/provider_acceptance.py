#!/usr/bin/env python3
"""Secret-safe acceptance of the configured Groq → OpenAI workflow.

Run inside the production container; no host dependencies or external media:
    docker compose exec -T api python - < scripts/provider_acceptance.py
    docker compose exec -T api python - --fixture-only < scripts/provider_acceptance.py
    docker compose exec -T api python - --live < scripts/provider_acceptance.py

The default only checks configuration/tools and makes no network requests.
--fixture-only creates and removes synthetic spoken media without providers.
--live sends one short synthetic audio clip to Groq and its transcript to OpenAI,
using the backend's configured keys/models. It consumes their normal quota/credits.
All media, queue entries and responses stay in a temporary isolated library.
Never prints credentials, signed URLs, provider responses or transcript text.
"""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import re
import secrets
import subprocess
import sys
import tempfile
import time
from dataclasses import replace
from pathlib import Path
from unittest.mock import patch

import httpx
from fastapi.testclient import TestClient

from app.cli import import_media
from app.main import create_app
from app.settings import Settings

STORY = (
    "A blue robot planted a seed on the moon. "
    "At the end, the seed grew into a red tree, and the robot went home."
)
GROQ_URL = "https://api.groq.com/openai/v1/audio/transcriptions"
OPENAI_URL = "https://api.openai.com/v1/responses"


class AcceptanceFailure(Exception):
    """Only authored, non-sensitive diagnostic messages belong in this error."""


def command(*args: str) -> bytes:
    # Discard stderr on failure: never print arbitrary subprocess output.
    return subprocess.run(args, check=True, capture_output=True, timeout=60).stdout


def check(condition: bool, message: str) -> None:
    if not condition:
        raise AcceptanceFailure(message)


def tooling_ready() -> bool:
    try:
        command("ffprobe", "-version")
        filters = command("ffmpeg", "-filters").decode()
        return bool(re.search(r"\bflite\s", filters))
    except (OSError, subprocess.SubprocessError):
        return False


def preflight(settings: Settings, tools: bool) -> bool:
    checks = {
        "OpenAI credential configured": bool(settings.openai_api_key),
        "Groq credential configured": bool(settings.groq_api_key),
        "Backend transcript mode is groq": settings.transcript_mode == "groq",
        "ffmpeg speech synthesis and ffprobe available": tools,
    }
    for name, ready in checks.items():
        print(f"{'READY' if ready else 'MISSING'}: {name}")
    # These are identifiers, never keys. The live run preserves both choices.
    print(f"Configured models: Groq={settings.groq_model}; OpenAI={settings.openai_model}")
    return all(checks.values())


def fixture(settings: Settings) -> dict:
    imports = settings.data_dir / "imports"
    imports.mkdir(parents=True, mode=0o700)
    source = imports / "owned-synthetic-story.mp4"
    command(
        "ffmpeg", "-nostdin", "-v", "error", "-y",
        "-f", "lavfi", "-i", "color=c=0x202020:s=160x90:r=12",
        "-f", "lavfi", "-i", f"flite=text='{STORY}':voice=kal",
        "-t", "20", "-c:v", "libx264", "-pix_fmt", "yuv420p",
        "-c:a", "aac", "-b:a", "48k", "-shortest",
        "-movflags", "+faststart", str(source),
    )
    item = asyncio.run(import_media(source, "Owned synthetic provider acceptance story", settings))
    check(item["status"] == "ready", "Synthetic import did not become ready")
    check(3 < item["duration_seconds"] <= 20.5, "Synthetic speech duration exceeded its bound")
    print("PASS: bounded synthetic speech prepared as a real H.264/AAC video")
    return item


def accept(settings: Settings, item: dict) -> None:
    calls: list[str] = []

    async def observe(request: httpx.Request) -> None:
        # These hooks inspect real requests before sending; they never replace
        # provider responses. Unexpected destinations or repeat calls are blocked.
        url = str(request.url)
        check(request.method == "POST" and url in {GROQ_URL, OPENAI_URL}, "Unexpected provider request")
        check(url not in calls, "Acceptance would repeat a provider call")
        if url == OPENAI_URL:
            body = json.loads(request.content)
            check(body.get("store") is False, "OpenAI request must disable response storage")
            check(body.get("model") == settings.openai_model, "OpenAI model changed")
            check(body.get("max_output_tokens", 0) <= 1800, "Overview output bound changed")
            check(len(request.content) < 30_000, "Synthetic overview input exceeded its bound")
        else:
            # Multipart form requests are streamed by httpx. Buffer this tiny
            # synthetic upload once so its actual size can be bounded before I/O.
            content = await request.aread()
            check(len(content) < 500_000, "Synthetic audio upload exceeded its bound")
        calls.append(url)

    original_client = httpx.AsyncClient

    def observed_client(*args, **kwargs):
        kwargs["event_hooks"] = {"request": [observe]}
        return original_client(*args, **kwargs)

    with patch("httpx.AsyncClient", side_effect=observed_client), TestClient(create_app(settings)) as client:
        client.headers["Authorization"] = "Bearer " + settings.api_token
        prefix = "/api/v1/queue/" + item["id"]
        check(client.post(prefix + "/overview").status_code == 202, "Overview was not accepted")
        deadline = time.monotonic() + 300
        while time.monotonic() < deadline:
            response = client.get(prefix + "/overview")
            check(response.status_code == 200, "Overview status could not be read")
            state = response.json()
            if state["status"] not in {"queued", "generating"}:
                break
            time.sleep(1)
        else:
            raise AcceptanceFailure("Provider workflow exceeded five minutes")
        # State/error messages are deliberately not echoed: no provider data in logs.
        check(state["status"] == "ready", "Provider workflow did not produce a ready overview")
        stored = client.app.state.db.get(item["id"])
        transcript = (stored.get("transcript") or "").lower()
        summary = (stored.get("overview") or "").lower()
        check(
            all(word in transcript for word in ("robot", "seed", "tree")),
            "Speech recognition missed story anchors",
        )
        check("spoilers ahead" in summary[:100], "Overview lacks its spoiler warning")
        check("robot" in summary and "tree" in summary, "Overview missed the synthetic ending")
        check(calls == [GROQ_URL, OPENAI_URL], "Expected exactly one Groq call followed by one OpenAI call")
        print("PASS: live Groq recognized synthetic speech; live OpenAI returned a spoiler overview")

        # Repeating the request must use the cache, with no further provider calls.
        check(
            client.post(prefix + "/overview").json()["status"] == "ready", "Cached overview was unavailable"
        )
        check(calls == [GROQ_URL, OPENAI_URL], "Cached overview repeated a provider call")
        directory = client.app.state.db.media_root / item["id"]
        check(not list(directory.glob(".transcript-*")), "Temporary transcription audio remains")
        check(not (directory / "groq-transcript-progress.json").exists(), "Transcription checkpoint remains")
        signed = client.post(prefix + "/stream-url")
        check(signed.status_code == 200, "Prepared video could not be authorized")
        streamed = client.get(signed.json()["url"], headers={"Range": "bytes=0-127"})
        check(
            streamed.status_code == 206 and len(streamed.content) == 128, "Prepared video no longer streams"
        )
        check(
            client.delete(prefix).status_code == 204 and not directory.exists(),
            "Managed fixture was not removed",
        )
        print("PASS: cached result, temporary-audio cleanup, byte-range playback and managed deletion")


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument(
        "--live", action="store_true", help="Use configured providers once with synthetic audio"
    )
    mode.add_argument(
        "--fixture-only", action="store_true", help="Prepare synthetic speech without any provider calls"
    )
    args = parser.parse_args()
    stage = "configuration"
    try:
        settings = Settings.from_env()
        settings.validate()
        tools = tooling_ready()
        if not args.fixture_only:
            ready = preflight(settings, tools)
            if not ready:
                print("NOT RUN: required configuration/tools are missing; no providers were called.")
                return 2
        if not args.live and not args.fixture_only:
            print("Preflight only: no providers called. Use --live for real acceptance.")
            return 0
        check(tools, "ffmpeg speech synthesis or ffprobe is unavailable")
        os.umask(0o077)
        with tempfile.TemporaryDirectory(prefix="hikatube-provider-acceptance-") as temporary:
            isolated = replace(
                settings,
                api_token=secrets.token_urlsafe(48),
                stream_secret=secrets.token_urlsafe(48),
                public_base_url="",
                data_dir=Path(temporary),
                max_download_bytes=10 * 1024**2,
                max_queue_items=1,
                max_transcript_chars=10_000,
            )
            stage = "synthetic speech preparation"
            item = fixture(isolated)
            if args.live:
                stage = "live provider workflow"
                print("RUN: one bounded Groq transcription and one OpenAI overview with configured providers")
                accept(isolated, item)
        print("PASS: isolated temporary library removed; the running service's queue was never opened")
        if args.fixture_only:
            print("Fixture-only: no providers called. Live provider acceptance remains unverified.")
        return 0
    except Exception as exc:
        # Deliberately suppress exception text and tracebacks, which can contain
        # request data in third-party libraries. Stage/type are safe diagnostics.
        detail = str(exc) if isinstance(exc, AcceptanceFailure) else type(exc).__name__
        print(f"FAIL: {stage}: {detail}; no credentials or provider content logged.", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
