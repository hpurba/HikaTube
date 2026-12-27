"""Ephemeral, read-only video previews; no queue, media files, or watch events."""
from __future__ import annotations

import asyncio
import ipaddress
import json
import os
import re
import socket
import sys
import time
from collections import OrderedDict
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from urllib.parse import parse_qs, urlsplit

import anyio
import httpx
from fastapi import HTTPException
from starlette.responses import Response, StreamingResponse
from starlette.types import Receive, Scope, Send

from .media import terminate
from .security import VIDEO_ID
from .settings import Settings
from .streaming import parse_range

MAX_METADATA_BYTES = 3 * 1024**2
MAX_PREVIEW_BYTES = 4 * 1024**3
MAX_CACHED_PREVIEWS = 32
CACHE_SECONDS = 300
RESOLVE_SECONDS = 20
PREVIEW_FORMAT = "bv[height<=360][fps<=30][ext=mp4][vcodec^=avc1]"
CONTENT_RANGE = re.compile(r"bytes ([0-9]{1,20})-([0-9]{1,20})/([0-9]{1,20})")
UNAVAILABLE = "This preview is unavailable. Open the video to watch it."


@dataclass(frozen=True)
class Preview:
    url: str
    size: int
    expires: int


@dataclass
class Resolution:
    task: asyncio.Task
    waiters: int = 0


class PreviewResponse(StreamingResponse):
    def __init__(self, content, *, close: Callable[[], Awaitable[None]], **kwargs):
        super().__init__(content, **kwargs)
        self.close_upstream = close

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        try:
            await super().__call__(scope, receive, send)
        finally:
            # Also covers disconnect before response.start/body iteration, when
            # neither an async generator's finally nor a background task runs.
            await self.close_upstream()


def validate_url(url: object) -> str:
    if not isinstance(url, str) or len(url) > 16_384 or any(ord(char) < 33 for char in url):
        raise ValueError("Invalid preview source")
    try:
        parsed = urlsplit(url)
        host = parsed.hostname or ""
        if (parsed.scheme != "https" or not host.endswith(".googlevideo.com")
                or not re.fullmatch(r"[a-zA-Z0-9.-]+", host)
                or parsed.username is not None or parsed.password is not None
                or parsed.port not in (None, 443) or parsed.fragment):
            raise ValueError("Invalid preview source")
    except ValueError:
        raise ValueError("Invalid preview source") from None
    return url


async def pinned_source(url: str) -> tuple[httpx.URL, dict, dict]:
    """Validate every DNS result and pin the actual TLS connection to one."""
    parsed = urlsplit(validate_url(url))
    async with asyncio.timeout(5):
        records = await asyncio.get_running_loop().getaddrinfo(
            parsed.hostname, 443, type=socket.SOCK_STREAM)
    addresses = {record[4][0] for record in records}
    if not addresses or any(not ipaddress.ip_address(address).is_global for address in addresses):
        raise ValueError("Invalid preview source address")
    address = sorted(addresses, key=lambda value: (ipaddress.ip_address(value).version, value))[0]
    return (httpx.URL(url).copy_with(host=address),
            {"Host": parsed.hostname, "Accept": "video/mp4", "Accept-Encoding": "identity"},
            {"sni_hostname": parsed.hostname})


def checked_range(response: httpx.Response, start: int, end: int, size: int | None = None) -> int:
    match = CONTENT_RANGE.fullmatch(response.headers.get("content-range", ""))
    if response.status_code != 206 or match is None:
        raise ValueError("Preview server did not honor byte range")
    first, last, total = map(int, match.groups())
    length = response.headers.get("content-length", "")
    if (first != start or last != end or not 0 < total <= MAX_PREVIEW_BYTES or end >= total
            or size is not None and total != size or length != str(end - start + 1)
            or response.headers.get("content-type", "").split(";")[0].strip().lower() != "video/mp4"
            or response.headers.get("content-encoding", "identity").lower() != "identity"):
        raise ValueError("Invalid preview range response")
    return total


async def extract_preview(video_id: str) -> dict:
    args = [sys.executable, "-m", "yt_dlp", "--ignore-config", "--no-cache-dir", "--no-playlist",
            "--no-plugin-dirs", "--no-remote-components", "--js-runtimes", "deno:/usr/local/bin/deno",
            "--no-warnings", "--quiet", "--no-progress", "--socket-timeout", "10", "--retries", "0",
            "--extractor-retries", "0", "--skip-download", "--dump-single-json", "--format", PREVIEW_FORMAT,
            "--", f"https://www.youtube.com/watch?v={video_id}"]
    process = await asyncio.create_subprocess_exec(
        *args, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL, start_new_session=True,
        env={key: value for key, value in os.environ.items()
             if key in {"PATH", "LANG", "LC_ALL", "SSL_CERT_FILE"}},
    )
    try:
        async with asyncio.timeout(RESOLVE_SECONDS):
            assert process.stdout is not None
            chunks, size = [], 0
            while chunk := await process.stdout.read(64 * 1024):
                size += len(chunk)
                if size > MAX_METADATA_BYTES:
                    raise ValueError("Preview metadata is too large")
                chunks.append(chunk)
            await process.wait()
            if process.returncode:
                raise ValueError("Preview metadata is unavailable")
            result = json.loads(b"".join(chunks))
            if not isinstance(result, dict):
                raise ValueError("Invalid preview metadata")
            return result
    finally:
        await terminate(process)


class PreviewService:
    def __init__(self, settings: Settings):
        self.settings = settings
        self.cache: OrderedDict[str, Preview] = OrderedDict()
        self.resolutions: dict[str, Resolution] = {}
        self.extract_slots = asyncio.Semaphore(2)
        self.stream_slots = asyncio.Semaphore(4)

    def cached(self, video_id: str) -> Preview | None:
        now = int(time.time())
        for expired in [key for key, value in self.cache.items() if value.expires <= now]:
            self.cache.pop(expired, None)
        value = self.cache.get(video_id)
        if value is not None:
            self.cache.move_to_end(video_id)
        return value

    async def close(self) -> None:
        tasks = [resolution.task for resolution in self.resolutions.values()]
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        self.resolutions.clear()
        self.cache.clear()

    async def resolve_connected(self, video_id: str,
                                is_disconnected: Callable[[], Awaitable[bool]]) -> Preview:
        """ASGI requests are not automatically canceled when their client leaves."""
        async def disconnected() -> None:
            while not await is_disconnected():
                await asyncio.sleep(0.1)

        request = asyncio.create_task(self.resolve(video_id))
        observer = asyncio.create_task(disconnected())
        try:
            done, _ = await asyncio.wait({request, observer}, return_when=asyncio.FIRST_COMPLETED)
            if request in done:
                return await request
            raise HTTPException(499, "Preview request was canceled")
        finally:
            observer.cancel()
            if not request.done():
                request.cancel()
            await asyncio.gather(request, observer, return_exceptions=True)

    async def resolve(self, video_id: str) -> Preview:
        if not VIDEO_ID.fullmatch(video_id):
            raise HTTPException(422, "Invalid YouTube video ID")
        if not self.settings.experimental_youtube_enabled:
            raise HTTPException(503, "Video previews are disabled on this backend")
        cached = self.cached(video_id)
        if cached is not None and cached.expires > int(time.time()) + 30:
            return cached
        resolution = self.resolutions.get(video_id)
        if resolution is None:
            if len(self.resolutions) >= MAX_CACHED_PREVIEWS:
                raise HTTPException(429, "Previews are busy. Try again shortly.")
            resolution = Resolution(asyncio.create_task(self._resolve(video_id)))
            self.resolutions[video_id] = resolution
        resolution.waiters += 1
        try:
            # Cancel the extraction only when its final viewer leaves.
            return await asyncio.shield(resolution.task)
        finally:
            resolution.waiters -= 1
            if resolution.waiters == 0:
                if self.resolutions.get(video_id) is resolution:
                    self.resolutions.pop(video_id, None)
                if not resolution.task.done():
                    resolution.task.cancel()
                await asyncio.gather(resolution.task, return_exceptions=True)

    async def _resolve(self, video_id: str) -> Preview:
        try:
            async with asyncio.timeout(RESOLVE_SECONDS + 5):
                async with self.extract_slots:
                    info = await extract_preview(video_id)
                    height, fps = info.get("height"), info.get("fps")
                    if (info.get("id") != video_id or info.get("is_live")
                            or info.get("ext") != "mp4" or not str(info.get("vcodec", "")).startswith("avc1")
                            or info.get("acodec") != "none" or info.get("protocol") != "https"
                            or not isinstance(height, (int, float)) or not 0 < height <= 360
                            or not isinstance(fps, (int, float)) or not 0 < fps <= 30):
                        raise ValueError("Unsupported preview format")
                    url = validate_url(info.get("url"))
                    expires = int(time.time()) + min(CACHE_SECONDS, self.settings.stream_ttl_seconds)
                    upstream_expiry = parse_qs(urlsplit(url).query).get("expire", [])
                    if upstream_expiry:
                        expires = min(expires, int(upstream_expiry[-1]) - 30)
                    if expires <= int(time.time()) + 30:
                        raise ValueError("Preview source expired")
                    size = await self._probe(url)
                    result = Preview(url, size, expires)
                    self.cache[video_id] = result
                    self.cache.move_to_end(video_id)
                    while len(self.cache) > MAX_CACHED_PREVIEWS:
                        self.cache.popitem(last=False)
                    return result
        except (ValueError, OSError, httpx.HTTPError, TimeoutError):
            raise HTTPException(503, UNAVAILABLE) from None

    @staticmethod
    def client() -> httpx.AsyncClient:
        return httpx.AsyncClient(timeout=httpx.Timeout(10, connect=5), trust_env=False,
                                 follow_redirects=False, limits=httpx.Limits(max_connections=1))

    async def _probe(self, url: str) -> int:
        request_url, headers, extensions = await pinned_source(url)
        headers["Range"] = "bytes=0-0"
        async with self.client() as client:
            async with client.stream("GET", request_url, headers=headers, extensions=extensions) as response:
                size = checked_range(response, 0, 0)
                received = 0
                async for chunk in response.aiter_raw():
                    received += len(chunk)
                    if received > 1:
                        raise ValueError("Invalid preview probe body")
                if received != 1:
                    raise ValueError("Invalid preview probe body")
                return size

    async def stream(self, video_id: str, range_header: str | None, *, head: bool = False) -> Response:
        preview = self.cached(video_id)
        if preview is None:
            raise HTTPException(410, "This preview expired. Open it again.")
        start, end, partial = parse_range(range_header, preview.size)
        length = end - start + 1
        headers = {"Accept-Ranges": "bytes", "Content-Type": "video/mp4", "Content-Length": str(length),
                   "Content-Disposition": 'inline; filename="preview.mp4"'}
        if partial:
            headers["Content-Range"] = f"bytes {start}-{end}/{preview.size}"
        if head:
            return Response(status_code=206 if partial else 200, headers=headers)
        try:
            await asyncio.wait_for(self.stream_slots.acquire(), timeout=2)
        except TimeoutError:
            raise HTTPException(429, "Previews are busy. Try again shortly.") from None
        client = self.client()
        response = None
        closed = False

        async def close() -> None:
            nonlocal closed
            if not closed:
                closed = True
                with anyio.CancelScope(shield=True):
                    try:
                        try:
                            if response is not None:
                                await response.aclose()
                        finally:
                            await client.aclose()
                    finally:
                        self.stream_slots.release()

        try:
            request_url, upstream_headers, extensions = await pinned_source(preview.url)
            upstream_headers["Range"] = f"bytes={start}-{end}"
            request = client.build_request(
                "GET", request_url, headers=upstream_headers, extensions=extensions)
            response = await client.send(request, stream=True)
            checked_range(response, start, end, preview.size)
        except BaseException as exc:
            await close()
            if isinstance(exc, asyncio.CancelledError):
                raise
            self.cache.pop(video_id, None)
            raise HTTPException(503, UNAVAILABLE) from None

        async def body():
            remaining = length
            try:
                async with asyncio.timeout(120):
                    async for chunk in response.aiter_raw(64 * 1024):
                        if len(chunk) > remaining:
                            raise ValueError("Invalid preview stream length")
                        remaining -= len(chunk)
                        yield chunk
                    if remaining:
                        raise ValueError("Incomplete preview stream")
            except (ValueError, httpx.HTTPError, TimeoutError):
                raise RuntimeError("Preview stream was interrupted") from None
            finally:
                await close()

        return PreviewResponse(body(), status_code=206 if partial else 200, headers=headers, close=close)
