from __future__ import annotations

import asyncio
import json
import os
import shutil
import signal
import socket
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urljoin, urlsplit

import httpx

from .db import Database
from .security import require_public_dns, validate_source, youtube_id
from .settings import Settings
from .storage import MediaStorageUnavailable


@dataclass(frozen=True)
class StreamProfile:
    video_kbps: int = 1200
    audio_kbps: int = 96
    max_height: int = 720
    max_fps: int = 30
    threads: int = 2
    keyframe_interval_seconds: int = 2


YOUTUBE_STREAM_PROFILE = StreamProfile()
YOUTUBE_FORMAT = (
    "bv[height<=720][fps<=30][ext=mp4][vcodec^=avc1]+ba[ext=m4a]/"
    "b[height<=720][fps<=30][ext=mp4][vcodec^=avc1]"
)


async def terminate(process: asyncio.subprocess.Process) -> None:
    if process.returncode is None:
        try:
            os.killpg(process.pid, signal.SIGTERM)
        except ProcessLookupError:
            return
        try:
            await asyncio.wait_for(process.wait(), timeout=5)
        except TimeoutError:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            await process.wait()


async def run_command(*args: str, timeout: int = 120) -> bytes:
    process = await asyncio.create_subprocess_exec(
        *args,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL,
        start_new_session=True,
    )
    try:
        stdout, _ = await asyncio.wait_for(process.communicate(), timeout)
        if process.returncode:
            raise ValueError(
                "Media inspection or preparation failed; check that the source is a supported unprotected MP4"
            )
        return stdout
    finally:
        await terminate(process)


async def prepare_mp4(source: Path, destination: Path, *, profile: StreamProfile | None = None) -> dict:
    """Prepare AVPlayer MP4; imports retain their streams unless a profile is explicitly supplied."""
    try:
        raw = await run_command(
            "ffprobe",
            "-v",
            "error",
            "-protocol_whitelist",
            "file",
            "-f",
            "mov",
            "-show_entries",
            "format=duration:stream=codec_name,codec_type,codec_tag_string",
            "-of",
            "json",
            str(source),
        )
        info = json.loads(raw)
        streams = info.get("streams", [])
        videos = [stream for stream in streams if stream.get("codec_type") == "video"]
        if not videos or any(stream.get("codec_name") != "h264" for stream in videos):
            raise ValueError("Use an unprotected H.264 MP4 video for reliable iOS playback")
        if any(stream.get("codec_tag_string") in {"encv", "enca"} for stream in streams):
            raise ValueError("Protected media cannot be prepared")
        if any(
            stream.get("codec_type") == "audio" and stream.get("codec_name") not in {"aac", "mp3"}
            for stream in streams
        ):
            raise ValueError("Use AAC or MP3 audio in the source MP4")
        encoding = ("-c", "copy") if profile is None else (
            "-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p",
            "-b:v", f"{profile.video_kbps}k", "-maxrate", f"{profile.video_kbps}k",
            "-bufsize", f"{profile.video_kbps * 2}k", "-threads", str(profile.threads),
            # Time-based forcing keeps random-access intervals short even when
            # the source runs below the profile's maximum frame rate.
            "-g", str(profile.max_fps * profile.keyframe_interval_seconds),
            "-force_key_frames", f"expr:gte(t,n_forced*{profile.keyframe_interval_seconds})",
            "-x264-params", "open-gop=0",
            "-vf", (
                f"scale=-2:'trunc(min(ih,{profile.max_height})/2)*2',"
                f"fps='min(source_fps,{profile.max_fps})'"
            ),
            "-c:a", "aac", "-b:a", f"{profile.audio_kbps}k",
        )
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
            "-map",
            "0:v:0",
            "-map",
            "0:a:0?",
            *encoding,
            "-movflags",
            "+faststart",
            str(destination),
            timeout=600,
        )
        duration = float(info.get("format", {}).get("duration", 0)) or None
        return {"duration_seconds": duration}
    except FileNotFoundError as exc:
        raise ValueError("ffmpeg and ffprobe must be installed on the backend") from exc


class MediaWorker:
    poll_interval_seconds = 1

    def __init__(self, db: Database, settings: Settings):
        self.db, self.settings = db, settings
        self.event = asyncio.Event()
        self.active_id: str | None = None
        self.active: asyncio.Task | None = None

    async def run(self) -> None:
        while True:
            self.event.clear()
            item = self.db.claim("status", "queued", "downloading") if self.db.storage_available() else None
            if item:
                self.active_id = item["id"]
                self.active = asyncio.create_task(self.download(item))
                try:
                    await self.active
                except asyncio.CancelledError:
                    # An individual removal cancels its child; a service stop cancels the worker itself.
                    if asyncio.current_task().cancelling():
                        if self.db.get(item["id"]):
                            self.db.update(item["id"], status="queued", progress=0, downloaded_bytes=0)
                        raise
                finally:
                    self.active = None
                    self.active_id = None
                continue
            # Recheck removable storage even when reconnecting produces no API event.
            try:
                await asyncio.wait_for(self.event.wait(), timeout=self.poll_interval_seconds)
            except TimeoutError:
                pass

    async def cancel(self, item_id: str) -> None:
        if self.active_id == item_id and self.active:
            task = self.active
            task.cancel()
            try:
                await task
            except asyncio.CancelledError:
                pass

    async def download(self, item: dict) -> None:
        directory = self.db.media_root / item["id"]
        source, destination = directory / "source.mp4", directory / "video.mp4"
        try:
            self.db.require_storage()
            directory.mkdir(exist_ok=True, mode=0o700)
            if not self.settings.downloads_enabled:
                raise ValueError("Downloading is disabled in the backend configuration")
            url, _ = validate_source(item["url"], self.settings)
            await require_public_dns(url, self.settings)
            async with asyncio.timeout(self.settings.download_timeout_seconds):
                if youtube_id(url):
                    await self.youtube(item, source)
                    self.db.require_storage()
                    metadata = await prepare_mp4(source, destination, profile=YOUTUBE_STREAM_PROFILE)
                else:
                    await self.direct(item, source)
                    self.db.require_storage()
                    metadata = await prepare_mp4(source, destination)
            self.db.require_storage()
            source.unlink(missing_ok=True)
            size = destination.stat().st_size
            if size > self.settings.max_download_bytes:
                raise ValueError("Prepared media exceeds the configured size limit")
            self.db.update(
                item["id"],
                status="ready",
                progress=1.0,
                downloaded_bytes=size,
                total_bytes=size,
                file_path=str(destination.relative_to(self.db.root)),
                error=None,
                **metadata,
            )
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            if isinstance(exc, MediaStorageUnavailable) or not self.db.storage_available():
                # A detached drive is temporary, not a failed source; retry after reconnecting.
                self.db.update(item["id"], status="queued", progress=0, downloaded_bytes=0, error=None)
                return
            # Never expose subprocess output, provider URLs, query strings, or credentials to clients/logs.
            from fastapi import HTTPException

            if isinstance(exc, TimeoutError):
                message = "Download exceeded the configured time limit"
            elif isinstance(exc, (ValueError, HTTPException)):
                message = str(exc.detail) if isinstance(exc, HTTPException) else str(exc)
            else:
                message = "Media preparation failed; the source may be unavailable or unsupported"
            self.db.update(item["id"], status="failed", error=message[:500])
            shutil.rmtree(directory, ignore_errors=True)

    async def direct(self, item: dict, source: Path) -> None:
        url = item["url"]
        async with httpx.AsyncClient(timeout=httpx.Timeout(60, connect=20), trust_env=False) as client:
            for _ in range(6):
                validate_source(url, self.settings)
                await require_public_dns(url, self.settings)
                parsed = urlsplit(url)
                # Pin the validated public address for the actual connection, preventing DNS rebinding.
                headers = {
                    "Host": parsed.netloc,
                    "Accept": "video/mp4,application/octet-stream",
                    "Accept-Encoding": "identity",
                }
                request_url = httpx.URL(url)
                extensions = {}
                if not self.settings.allow_private_media_hosts:
                    records = await asyncio.get_running_loop().getaddrinfo(
                        parsed.hostname,
                        parsed.port or (443 if parsed.scheme == "https" else 80),
                        type=socket.SOCK_STREAM,
                    )
                    import ipaddress

                    if any(not ipaddress.ip_address(record[4][0]).is_global for record in records):
                        raise ValueError("Media hostname resolved to a private address")
                    address = records[0][4][0]
                    request_url = request_url.copy_with(host=address)
                    extensions = {"sni_hostname": parsed.hostname}
                async with client.stream(
                    "GET",
                    request_url,
                    headers=headers,
                    follow_redirects=False,
                    extensions=extensions,
                ) as response:
                    if response.is_redirect:
                        location = response.headers.get("location")
                        if not location:
                            raise ValueError("Media source returned an invalid redirect")
                        url = urljoin(url, location)
                        continue
                    if response.status_code != 200:
                        raise ValueError(
                            "Media source is unavailable or requires access that HikaTube does not support"
                        )
                    if response.headers.get("content-encoding", "identity").lower() != "identity":
                        raise ValueError("Media source must serve an uncompressed MP4 response")
                    try:
                        total = (
                            int(response.headers["content-length"])
                            if "content-length" in response.headers
                            else None
                        )
                    except ValueError:
                        total = None
                    if total and total > self.settings.max_download_bytes:
                        raise ValueError("Media exceeds the configured size limit")
                    downloaded, last_update = 0, 0.0
                    self.db.require_storage()
                    with source.open("wb") as handle:
                        async for chunk in response.aiter_bytes(256 * 1024):
                            downloaded += len(chunk)
                            if downloaded > self.settings.max_download_bytes:
                                raise ValueError("Media exceeds the configured size limit")
                            handle.write(chunk)
                            if time.monotonic() - last_update > 0.5:
                                self.db.require_storage()
                                self.db.update(
                                    item["id"],
                                    downloaded_bytes=downloaded,
                                    total_bytes=total,
                                    progress=min(downloaded / total, 0.99) if total else 0,
                                )
                                last_update = time.monotonic()
                    if not downloaded:
                        raise ValueError("Media source was empty")
                    return
            raise ValueError("Media source exceeded the redirect limit")

    async def youtube(self, item: dict, source: Path) -> None:
        # No login cookies, browser profiles, token generators, DRM support, plugins, or extractor overrides.
        args = [
            sys.executable,
            "-u",  # Flush early metadata immediately when stdout is a pipe (including in Docker).
            "-m",
            "yt_dlp",
            "--ignore-config",
            "--no-cache-dir",
            "--no-playlist",
            "--no-plugin-dirs",
            "--js-runtimes",
            "deno:/usr/local/bin/deno",
            "--no-remote-components",
            "--no-warnings",
            "--no-colors",
            "--no-simulate",
            "--newline",
            "--progress",
            "--max-filesize",
            str(self.settings.max_download_bytes),
            "--socket-timeout",
            "30",
            "--retries",
            "2",
            "--fragment-retries",
            "2",
            "--concurrent-fragments",
            "1",
            "--format",
            YOUTUBE_FORMAT,
            "--merge-output-format",
            "mp4",
            "--write-subs",
            "--sub-langs",
            "en.*",
            "--sub-format",
            "vtt",
            "--progress-template",
            "download:HIKAPROGRESS:%(progress.downloaded_bytes)s:%(progress.total_bytes,progress.total_bytes_estimate)s",
            "--print",
            # Publish identity before media transfer so queue polling can show it immediately.
            "video:HIKAMETA:%(.{title,channel,thumbnail,duration})j",
            "--output",
            str(source),
            "--",
            item["url"],
        ]
        process = await asyncio.create_subprocess_exec(
            *args,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL,
            start_new_session=True,
            env={
                key: value
                for key, value in os.environ.items()
                if key in {"PATH", "LANG", "LC_ALL", "SSL_CERT_FILE"}
            },
        )
        last_update = 0.0
        try:
            assert process.stdout
            async for line in process.stdout:
                self.db.require_storage()
                if line.startswith(b"HIKAMETA:"):
                    try:
                        metadata = json.loads(line.decode().split(":", 1)[1])
                        self.db.update(
                            item["id"],
                            title=str(metadata.get("title") or item["title"]),
                            channel=str(metadata.get("channel") or ""),
                            thumbnail_url=metadata.get("thumbnail"),
                            duration_seconds=metadata.get("duration"),
                        )
                    except (ValueError, AttributeError):
                        pass
                if line.startswith(b"HIKAPROGRESS:"):
                    try:
                        _, count, expected = line.decode().strip().split(":")
                        downloaded = int(float(count))
                        total = int(float(expected)) if expected not in {"NA", "None"} else None
                        if downloaded > self.settings.max_download_bytes:
                            raise ValueError("Media exceeds the configured size limit")
                        if time.monotonic() - last_update > 0.5:
                            self.db.update(
                                item["id"],
                                downloaded_bytes=downloaded,
                                total_bytes=total,
                                progress=min(downloaded / total, 0.99) if total else 0,
                            )
                            last_update = time.monotonic()
                    except (ValueError, OverflowError) as exc:
                        if "exceeds" in str(exc):
                            raise
                if sum(p.stat().st_size for p in source.parent.iterdir() if p.is_file()) > (
                    self.settings.max_download_bytes * 2 + 1024**2
                ):
                    raise ValueError("Media working files exceeded the configured limit")
            await process.wait()
            if process.returncode or not source.exists():
                raise ValueError(
                    "This video could not be downloaded. It may require an account, be protected "
                    "or unavailable, or be blocked by YouTube. Try another public video."
                )
        finally:
            await terminate(process)
