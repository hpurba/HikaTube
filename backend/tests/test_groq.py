from __future__ import annotations

import asyncio
import json
from dataclasses import replace
from pathlib import Path

import httpx
import pytest
from fastapi.testclient import TestClient

from app.db import Database
from app.main import create_app
from app.overview import OverviewWorker
from app.transcription import GROQ_ENDPOINT, TranscriptUnavailable, groq_transcript


@pytest.fixture
def groq_case(settings, monkeypatch):
    configured = replace(settings, transcript_mode="groq", groq_api_key="private-groq-key")
    db = Database(configured.data_dir)
    item = db.add("import:groq-fixture", "local_groq", "Groq fixture", 200)
    directory = db.media_root / item["id"]
    directory.mkdir()
    media = directory / "video.mp4"
    media.write_bytes(b"managed MP4 fixture")
    db.update(item["id"], status="ready", file_path=str(media.relative_to(db.root)))
    calls = []

    async def command(*args, **_kwargs):
        calls.append(args)
        assert args[args.index("-protocol_whitelist") + 1] == "file"
        # For ffmpeg, the first -f is the forced input demuxer, the second is output segmentation.
        assert args[args.index("-f") + 1] == "mov"
        if args[0] == "ffprobe":
            return json.dumps({"format": {"duration": "900"}, "streams": [{"codec_type": "audio"}]}).encode()
        pattern = str(args[-1])
        for index in range(2):
            Path(pattern % index).write_bytes(f"chunk-{index}".encode())
        return b""

    monkeypatch.setattr("app.transcription.run_command", command)
    return configured, db, db.get(item["id"]), directory, calls


def mock_http(monkeypatch, handler):
    original = httpx.AsyncClient
    monkeypatch.setattr(
        httpx,
        "AsyncClient",
        lambda **kwargs: original(
            transport=httpx.MockTransport(handler),
            **kwargs,
        ),
    )


async def test_groq_sequential_multipart_private_audio_and_cache(groq_case, monkeypatch):
    configured, db, item, directory, commands = groq_case
    requests = []

    def handler(request):
        requests.append(request)
        assert str(request.url) == GROQ_ENDPOINT
        assert request.headers["authorization"] == "Bearer private-groq-key"
        assert request.headers["content-type"].startswith("multipart/form-data; boundary=")
        body = request.content
        assert b'filename="audio.mp3"' in body and str(directory).encode() not in body
        assert b"whisper-large-v3-turbo" in body and b'"response_format"' in body
        return httpx.Response(200, json={"text": f"Transcript part {len(requests)}."})

    mock_http(monkeypatch, handler)
    result = await groq_transcript(db, item, configured)
    assert result == "Transcript part 1.\nTranscript part 2."
    assert db.get(item["id"])["transcript"] == result
    assert len(requests) == 2 and len(commands) == 2
    assert commands[1][commands[1].index("-ac") + 1] == "1"
    assert commands[1][commands[1].index("-ar") + 1] == "16000"
    assert commands[1][commands[1].index("-b:a") + 1] == "32k"
    assert not list(directory.glob(".transcript-*"))
    assert not (directory / "groq-transcript-progress.json").exists()
    # Existing whole-transcript cache bypasses both extraction and provider calls.
    assert await OverviewWorker(db, configured).transcript(db.get(item["id"])) == result
    assert len(requests) == 2 and len(commands) == 2


async def test_groq_429_retry_resumes_completed_chunks(groq_case, monkeypatch):
    configured, db, item, directory, _commands = groq_case
    requests = []

    def handler(request):
        requests.append(request)
        if len(requests) == 2:
            return httpx.Response(429, json={"error": "provider details must stay private"})
        return httpx.Response(200, json={"text": "First part" if len(requests) == 1 else "Ending"})

    mock_http(monkeypatch, handler)
    with pytest.raises(TranscriptUnavailable, match="rate limited"):
        await groq_transcript(db, item, configured)
    assert not list(directory.glob(".transcript-*"))
    assert (directory / "groq-transcript-progress.json").exists()
    assert db.get(item["id"])["transcript"] is None
    result = await groq_transcript(db, item, configured)
    assert result == "First part\nEnding" and len(requests) == 3
    assert b"chunk-1" in requests[2].content and b"chunk-0" not in requests[2].content
    assert not (directory / "groq-transcript-progress.json").exists()


@pytest.mark.parametrize(
    "response",
    [
        httpx.Response(401, json={"error": "secret"}),
        httpx.Response(500, json={"error": "secret"}),
        httpx.Response(200, json={}),
    ],
)
async def test_groq_failure_cleans_audio_and_preserves_media(groq_case, monkeypatch, response):
    configured, db, item, directory, _commands = groq_case
    mock_http(monkeypatch, lambda _request: response)
    with pytest.raises(TranscriptUnavailable) as exc:
        await groq_transcript(db, item, configured)
    assert "secret" not in str(exc.value)
    assert not list(directory.glob(".transcript-*"))
    assert db.media_path(item).is_file() and db.get(item["id"])["status"] == "ready"


async def test_groq_cancel_cleans_temporary_audio(groq_case, monkeypatch):
    configured, db, item, directory, _commands = groq_case
    started = asyncio.Event()

    async def handler(_request):
        started.set()
        await asyncio.Event().wait()

    mock_http(monkeypatch, handler)
    task = asyncio.create_task(groq_transcript(db, item, configured))
    await asyncio.wait_for(started.wait(), 2)
    assert list(directory.glob(".transcript-*"))
    task.cancel()
    with pytest.raises(asyncio.CancelledError):
        await task
    assert not list(directory.glob(".transcript-*"))


@pytest.mark.parametrize(
    "duration,audio,message",
    [
        ("7201", True, "duration limit"),
        ("nan", True, "could not be determined"),
        ("30", False, "no audio"),
    ],
)
async def test_groq_preflight_bounds_before_cloud_request(groq_case, monkeypatch, duration, audio, message):
    configured, db, item, directory, _commands = groq_case

    async def command(*_args, **_kwargs):
        return json.dumps(
            {"format": {"duration": duration}, "streams": [{"codec_type": "audio"}] if audio else []}
        ).encode()

    monkeypatch.setattr("app.transcription.run_command", command)
    with pytest.raises(TranscriptUnavailable, match=message):
        await groq_transcript(db, item, configured)
    assert not list(directory.glob(".transcript-*"))


async def test_groq_missing_key_and_unready_media(groq_case):
    configured, db, item, _directory, _commands = groq_case
    with pytest.raises(TranscriptUnavailable, match="HIKATUBE_GROQ_API_KEY"):
        await groq_transcript(db, item, replace(configured, groq_api_key=""))
    db.update(item["id"], status="downloading")
    with pytest.raises(TranscriptUnavailable, match="Prepare the video"):
        await groq_transcript(db, db.get(item["id"]), configured)


async def test_ready_media_to_groq_to_openai_overview(groq_case, monkeypatch):
    configured, db, item, directory, _commands = groq_case
    configured = replace(configured, openai_api_key="test-openai-key")
    requests = []

    def handler(request):
        requests.append(request)
        if request.url.host == "api.groq.com":
            return httpx.Response(200, json={"text": "The final outcome is revealed."})
        body = json.loads(request.content)
        assert "final outcome" in body["input"] and body["store"] is False
        return httpx.Response(
            200,
            json={
                "status": "completed",
                "output": [
                    {
                        "type": "message",
                        "content": [{"type": "output_text", "text": "Spoilers ahead. The outcome."}],
                    },
                ],
            },
        )

    mock_http(monkeypatch, handler)
    await OverviewWorker(db, configured).generate(item)
    result = db.get(item["id"])
    assert result["overview_status"] == "ready" and result["overview"].startswith("Spoilers ahead.")
    assert result["transcript"] and len(requests) == 3
    assert not list(directory.glob(".transcript-*"))


async def test_oversized_prepared_audio_never_uploads(groq_case, monkeypatch):
    configured, db, item, directory, _commands = groq_case
    from app import transcription

    original_command = transcription.run_command

    async def oversized(*args, **kwargs):
        result = await original_command(*args, **kwargs)
        if args[0] == "ffmpeg":
            with Path(str(args[-1]) % 0).open("r+b") as audio:
                audio.truncate(20_000_001)
        return result

    monkeypatch.setattr(transcription, "run_command", oversized)
    with pytest.raises(TranscriptUnavailable, match="size limit"):
        await groq_transcript(db, item, configured)
    assert not list(directory.glob(".transcript-*"))


def test_restart_cleans_audio_staging_preserves_text_checkpoint(groq_case):
    _configured, db, _item, directory, _commands = groq_case
    temporary = directory / ".transcript-interrupted"
    temporary.mkdir()
    (temporary / "audio-000.mp3").write_bytes(b"private audio")
    checkpoint = directory / "groq-transcript-progress.json"
    checkpoint.write_text('{"texts":["completed private text"]}')
    db.recover()
    assert not temporary.exists() and checkpoint.exists()


def test_groq_config_key_file_and_duration_limit(settings, monkeypatch, tmp_path):
    secret_file = tmp_path / "groq-key"
    secret_file.write_text("file-only-groq-key\n")
    monkeypatch.setenv("HIKATUBE_GROQ_API_KEY_FILE", str(secret_file))
    monkeypatch.setenv("HIKATUBE_TRANSCRIPT_MODE", "groq")
    configured = type(settings).from_env()
    assert configured.groq_api_key == "file-only-groq-key"
    for limit in (0, 7201):
        with pytest.raises(ValueError, match="60–7200"):
            replace(settings, max_transcription_seconds=limit).validate()
    with TestClient(
        create_app(replace(settings, transcript_mode="groq", groq_api_key="test-key"), start_workers=False)
    ) as client:
        response = client.get("/api/v1/config", headers={"Authorization": f"Bearer {settings.api_token}"})
        assert response.json()["capabilities"]["transcript_provider"] is True
