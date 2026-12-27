from __future__ import annotations

import json
import math
import os
import tempfile
from pathlib import Path

import httpx

from .db import Database
from .media import run_command
from .settings import Settings

GROQ_ENDPOINT = "https://api.groq.com/openai/v1/audio/transcriptions"
CHUNK_SECONDS = 840  # Leave room below 15 minutes for MP3 frame boundaries.
MAX_CHUNK_BYTES = 20_000_000  # Below Groq's published free-plan 25 MB upload limit.
MAX_RESPONSE_BYTES = 1_000_000


class TranscriptUnavailable(ValueError):
    pass


def read_checkpoint(path: Path, fingerprint: dict) -> list[str]:
    try:
        if path.stat().st_size > 5 * 1024**2:
            return []
        cached = json.loads(path.read_text())
        texts = cached.get("texts", [])
        if (
            cached.get("source") == fingerprint
            and isinstance(texts, list)
            and all(isinstance(text, str) and len(text) <= MAX_RESPONSE_BYTES for text in texts)
        ):
            return texts
    except (OSError, ValueError, AttributeError):
        pass
    return []


def save_checkpoint(path: Path, fingerprint: dict, texts: list[str]) -> None:
    staging = path.with_suffix(".tmp")
    descriptor = os.open(staging, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(descriptor, "w") as handle:
        json.dump({"source": fingerprint, "texts": texts}, handle)
    staging.replace(path)


async def groq_transcript(db: Database, item: dict, settings: Settings) -> str:
    """Transcribe only managed, ready media, with bounded uploads and resumable completed chunks."""
    if not settings.groq_api_key:
        raise TranscriptUnavailable("Set HIKATUBE_GROQ_API_KEY to use automatic audio transcription.")
    source = db.media_path(item)
    if item["status"] != "ready" or not source or not source.is_file():
        raise TranscriptUnavailable("Prepare the video before requesting automatic audio transcription.")
    try:
        inspection = json.loads(
            await run_command(
                "ffprobe",
                "-v",
                "error",
                "-protocol_whitelist",
                "file",
                "-f",
                "mov",
                "-show_entries",
                "format=duration:stream=codec_type",
                "-of",
                "json",
                str(source),
            )
        )
        duration = float(inspection.get("format", {}).get("duration", 0))
        if not math.isfinite(duration) or duration <= 0:
            raise TranscriptUnavailable(
                "The video's audio duration could not be determined; paste a transcript."
            )
        if duration > settings.max_transcription_seconds:
            raise TranscriptUnavailable(
                "Video exceeds the configured automatic transcription duration limit; paste a transcript."
            )
        if not any(stream.get("codec_type") == "audio" for stream in inspection.get("streams", [])):
            raise TranscriptUnavailable(
                "This video has no audio track; paste an authorized transcript if available."
            )
        stat = source.stat()
        fingerprint = {"size": stat.st_size, "mtime_ns": stat.st_mtime_ns, "model": settings.groq_model}
        checkpoint = source.parent / "groq-transcript-progress.json"
        texts = read_checkpoint(checkpoint, fingerprint)
        with tempfile.TemporaryDirectory(prefix=".transcript-", dir=source.parent) as temporary:
            pattern = Path(temporary) / "audio-%03d.mp3"
            await run_command(
                "ffmpeg",
                "-nostdin",
                "-v",
                "error",
                "-y",
                "-protocol_whitelist",
                "file",
                "-f",
                "mov",
                "-i",
                str(source),
                "-t",
                str(duration),
                "-map",
                "0:a:0",
                "-vn",
                "-map_metadata",
                "-1",
                "-map_chapters",
                "-1",
                "-ac",
                "1",
                "-ar",
                "16000",
                "-c:a",
                "libmp3lame",
                "-b:a",
                "32k",
                "-f",
                "segment",
                "-segment_time",
                str(CHUNK_SECONDS),
                "-segment_format",
                "mp3",
                "-reset_timestamps",
                "1",
                str(pattern),
                timeout=600,
            )
            chunks = sorted(Path(temporary).glob("audio-*.mp3"))
            if not chunks or len(chunks) > math.ceil(settings.max_transcription_seconds / CHUNK_SECONDS) + 1:
                raise TranscriptUnavailable("Audio preparation produced an unsupported number of chunks.")
            if any(not 0 < chunk.stat().st_size <= MAX_CHUNK_BYTES for chunk in chunks):
                raise TranscriptUnavailable("Prepared audio exceeded the transcription upload size limit.")
            if len(texts) > len(chunks):
                texts = []
            async with httpx.AsyncClient(timeout=120, trust_env=False, follow_redirects=False) as client:
                for index, chunk in enumerate(chunks):
                    if index < len(texts):
                        continue
                    with chunk.open("rb") as audio:
                        response = await client.post(
                            GROQ_ENDPOINT,
                            headers={"Authorization": f"Bearer {settings.groq_api_key}"},
                            data={
                                "model": settings.groq_model,
                                "response_format": "json",
                                "temperature": "0",
                            },
                            files={"file": ("audio.mp3", audio, "audio/mpeg")},
                        )
                    if response.status_code == 429:
                        raise TranscriptUnavailable(
                            "Audio transcription is rate limited. Retry later; completed chunks are cached."
                        )
                    if response.status_code in {401, 403}:
                        raise TranscriptUnavailable("The backend Groq key or model access needs attention.")
                    if response.status_code != 200:
                        raise TranscriptUnavailable(
                            "Audio transcription is unavailable; retry later or paste a transcript."
                        )
                    if len(response.content) > MAX_RESPONSE_BYTES:
                        raise TranscriptUnavailable(
                            "The audio transcription response exceeded the supported size."
                        )
                    text = response.json().get("text")
                    if not isinstance(text, str):
                        raise TranscriptUnavailable("Audio transcription did not return a usable transcript.")
                    texts.append(text.strip())
                    save_checkpoint(checkpoint, fingerprint, texts)
            transcript = "\n".join(text for text in texts if text).strip()
            if not transcript:
                raise TranscriptUnavailable("The video's audio did not contain recognizable speech.")
            # Persist before removing checkpoints, so an overview retry does not upload the audio again.
            db.update(item["id"], transcript=transcript)
            checkpoint.unlink(missing_ok=True)
            return transcript
    except FileNotFoundError as exc:
        raise TranscriptUnavailable(
            "ffmpeg and ffprobe are required for automatic audio transcription."
        ) from exc
    except httpx.HTTPError as exc:
        raise TranscriptUnavailable("Audio transcription is temporarily unreachable; retry later.") from exc
