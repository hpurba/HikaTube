#!/usr/bin/env python3
"""Real MP4/audio preparation plus mocked cloud APIs; no credentials, network, or API credits.

Run from the repository root:
    docker compose exec -T api python < scripts/overview_smoke_test.py
"""

from __future__ import annotations

import asyncio
import json
import secrets
import subprocess
import tempfile
import time
from email import policy
from email.parser import BytesParser
from pathlib import Path
from unittest.mock import patch

import httpx
from app.cli import import_media
from app.main import create_app
from app.settings import Settings
from fastapi.testclient import TestClient


def command(*args: str) -> bytes:
    result = subprocess.run(args, check=True, capture_output=True, timeout=60)
    return result.stdout


def multipart(request: httpx.Request) -> dict:
    header = request.headers["content-type"]
    assert header.startswith("multipart/form-data; boundary="), header
    message = BytesParser(policy=policy.default).parsebytes(
        f"Content-Type: {header}\r\nMIME-Version: 1.0\r\n\r\n".encode()
        + request.content,
    )
    return {
        part.get_param("name", header="content-disposition"): part
        for part in message.iter_parts()
    }


def main() -> None:
    with tempfile.TemporaryDirectory(prefix="hikatube-overview-smoke-") as temporary:
        root = Path(temporary)
        data = root / "private-data"
        imports = data / "imports"
        imports.mkdir(parents=True, mode=0o700)
        fixture = imports / "synthetic-owned-video.mp4"
        command(
            "ffmpeg",
            "-nostdin",
            "-v",
            "error",
            "-y",
            "-f",
            "lavfi",
            "-i",
            "color=c=0x202020:s=160x90:r=24",
            "-f",
            "lavfi",
            "-i",
            "sine=frequency=660:sample_rate=16000",
            "-t",
            "2",
            "-c:v",
            "libx264",
            "-pix_fmt",
            "yuv420p",
            "-c:a",
            "aac",
            "-b:a",
            "48k",
            "-shortest",
            "-movflags",
            "+faststart",
            str(fixture),
        )
        configured = Settings(
            api_token="smoke-api-" + secrets.token_urlsafe(32),
            stream_secret="smoke-stream-" + secrets.token_urlsafe(32),
            data_dir=data,
            openai_api_key="smoke-openai-key-not-a-real-credential",
            transcript_mode="groq",
            groq_api_key="smoke-groq-key-not-a-real-credential",
        )
        item = asyncio.run(
            import_media(
                fixture, "Isolated synthetic overview smoke fixture", configured
            )
        )
        assert item["status"] == "ready" and item["duration_seconds"] >= 1.5
        item_id = item["id"]
        provider_calls: list[str] = []
        transcript = "The synthetic smoke story begins with a question. The final answer is revealed."
        summary = "Spoilers ahead. The synthetic smoke story ends by revealing the final answer."

        def provider(request: httpx.Request) -> httpx.Response:
            # MockTransport handles every AsyncClient request: an unexpected URL fails the test.
            assert request.method == "POST"
            if (
                str(request.url)
                == "https://api.groq.com/openai/v1/audio/transcriptions"
            ):
                provider_calls.append("groq")
                assert (
                    request.headers["authorization"]
                    == f"Bearer {configured.groq_api_key}"
                )
                parts = multipart(request)
                assert (
                    parts["model"].get_payload(decode=True).decode()
                    == configured.groq_model
                )
                assert parts["response_format"].get_payload(decode=True) == b"json"
                assert parts["file"].get_filename() == "audio.mp3"
                audio = parts["file"].get_payload(decode=True)
                assert audio and len(audio) > 1000, (
                    "Upload must contain real extracted MP3 audio"
                )
                uploaded_audio = root / "verified-upload.mp3"
                uploaded_audio.write_bytes(audio)
                probe = json.loads(
                    command(
                        "ffprobe",
                        "-v",
                        "error",
                        "-protocol_whitelist",
                        "file",
                        "-f",
                        "mp3",
                        "-show_entries",
                        "stream=codec_name,sample_rate,channels:format=duration",
                        "-of",
                        "json",
                        str(uploaded_audio),
                    )
                )
                assert probe["streams"][0]["codec_name"] == "mp3"
                assert probe["streams"][0]["sample_rate"] == "16000"
                assert probe["streams"][0]["channels"] == 1
                assert float(probe["format"]["duration"]) >= 1.5
                assert str(data).encode() not in request.content
                return httpx.Response(200, json={"text": transcript})
            assert str(request.url) == "https://api.openai.com/v1/responses", (
                "Unexpected cloud request"
            )
            provider_calls.append("openai")
            assert (
                request.headers["authorization"]
                == f"Bearer {configured.openai_api_key}"
            )
            body = json.loads(request.content)
            assert body["store"] is False and body["model"] == configured.openai_model
            assert (
                transcript in body["input"]
                and "spoiler" in body["instructions"].lower()
            )
            return httpx.Response(
                200,
                json={
                    "status": "completed",
                    "output": [
                        {
                            "type": "message",
                            "content": [{"type": "output_text", "text": summary}],
                        }
                    ],
                },
            )

        original_async_client = httpx.AsyncClient

        def isolated_client(*args, **kwargs):
            kwargs["transport"] = httpx.MockTransport(provider)
            return original_async_client(*args, **kwargs)

        with (
            patch("httpx.AsyncClient", side_effect=isolated_client),
            TestClient(create_app(configured)) as client,
        ):
            client.headers["Authorization"] = f"Bearer {configured.api_token}"
            prefix = f"/api/v1/queue/{item_id}"
            assert client.get("/readyz").status_code == 200
            assert (
                client.get("/api/v1/config").json()["capabilities"][
                    "transcript_provider"
                ]
                is True
            )
            requested = client.post(prefix + "/overview")
            assert requested.status_code == 202
            deadline = time.monotonic() + 30
            while time.monotonic() < deadline:
                overview = client.get(prefix + "/overview").json()
                if overview["status"] not in {"queued", "generating"}:
                    break
                time.sleep(0.05)
            assert overview["status"] == "ready", overview
            assert overview["summary"] == summary
            assert provider_calls == ["groq", "openai"], provider_calls
            stored = client.app.state.db.get(item_id)
            assert stored["transcript"] == transcript and stored["status"] == "ready"
            item_directory = data / "media" / item_id
            assert not list(item_directory.glob(".transcript-*")), (
                "Temporary audio was not cleaned"
            )
            assert not (item_directory / "groq-transcript-progress.json").exists()
            assert client.post(prefix + "/overview").json()["status"] == "ready"
            assert provider_calls == ["groq", "openai"], (
                "Cached overview must not spend more provider quota"
            )
            signed = client.post(prefix + "/stream-url").json()["url"]
            client.headers.pop("Authorization")
            streamed = client.get(signed, headers={"Range": "bytes=0-127"})
            assert streamed.status_code == 206 and len(streamed.content) == 128
            assert client.head(signed).status_code == 200
            assert client.get(prefix + "/stream").status_code == 401
            client.headers["Authorization"] = f"Bearer {configured.api_token}"
            assert client.delete(prefix).status_code == 204
            assert not item_directory.exists()
        print(
            "PASS: real synthetic H.264/AAC import and real mono 16 kHz MP3 extraction"
        )
        print(
            "PASS: mocked Groq transcript → OpenAI spoiler overview, store=false, cache and audio cleanup"
        )
        print(
            "PASS: prepared video remains playable through signed byte ranges; isolated data deleted"
        )
        print("No provider credentials, external requests, or API credits were used.")


if __name__ == "__main__":
    main()
