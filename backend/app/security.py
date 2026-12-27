from __future__ import annotations

import hashlib
import hmac
import ipaddress
import re
import socket
import time
from urllib.parse import parse_qs, urlsplit, urlunsplit

from fastapi import HTTPException

from .settings import Settings

VIDEO_ID = re.compile(r"^[a-zA-Z0-9_-]{11}$")
YOUTUBE_HOSTS = {"youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be", "www.youtu.be"}


def bearer_valid(authorization: str, expected: str) -> bool:
    scheme, _, token = authorization.partition(" ")
    return scheme.lower() == "bearer" and hmac.compare_digest(token.encode(), expected.encode())


def youtube_id(url: str) -> str | None:
    try:
        parsed = urlsplit(url)
        if parsed.hostname not in YOUTUBE_HOSTS:
            return None
        if parsed.hostname in {"youtu.be", "www.youtu.be"}:
            candidate = parsed.path.strip("/")
        elif parsed.path == "/watch":
            candidate = parse_qs(parsed.query).get("v", [""])[0]
        elif parsed.path.startswith(("/shorts/", "/embed/", "/live/")):
            candidate = parsed.path.split("/")[2]
        else:
            return None
        return candidate if VIDEO_ID.fullmatch(candidate) else None
    except (ValueError, IndexError):
        return None


def validate_source(url: str, settings: Settings) -> tuple[str, str | None]:
    """Accept only deliberate public sources. Credentials and source query secrets stay out of SQLite."""
    try:
        parsed = urlsplit(url)
        host = parsed.hostname
        port = parsed.port
    except ValueError as exc:
        raise HTTPException(422, "Invalid media URL") from exc
    if parsed.scheme not in {"https", "http"} or not host or parsed.username or parsed.password:
        raise HTTPException(422, "Use a public HTTP(S) URL without credentials")
    if len(url) > 2048 or parsed.fragment:
        raise HTTPException(422, "Invalid media URL")
    if port not in {None, 80, 443} and not settings.allow_private_media_hosts:
        raise HTTPException(422, "Only standard HTTP(S) ports are supported")
    if host.lower() in YOUTUBE_HOSTS:
        video_id = youtube_id(url)
        if not video_id:
            raise HTTPException(422, "Use a single YouTube video URL")
        if not (settings.youtube_downloads_approved or settings.experimental_youtube_enabled):
            raise HTTPException(
                422,
                "YouTube downloads are disabled on this backend. The operator can enable the experimental "
                "personal downloader. Account-only, paywalled and protected videos are unsupported.",
            )
        return f"https://www.youtube.com/watch?v={video_id}", video_id
    if host.lower() not in settings.allowed_media_hosts:
        raise HTTPException(422, "This media host is not in HIKATUBE_ALLOWED_MEDIA_HOSTS")
    # Query credentials and signed access tokens must not be retained in the durable queue.
    if parsed.query:
        raise HTTPException(422, "Use a stable public media URL without query credentials or signed tokens")
    return urlunsplit((parsed.scheme, parsed.netloc.lower(), parsed.path, "", "")), None


async def require_public_dns(url: str, settings: Settings) -> None:
    import asyncio

    if settings.allow_private_media_hosts:
        return
    hostname = urlsplit(url).hostname
    try:
        records = await asyncio.get_running_loop().getaddrinfo(hostname, None, type=socket.SOCK_STREAM)
    except OSError as exc:
        raise ValueError("Media hostname could not be resolved") from exc
    addresses = {record[4][0] for record in records}
    if not addresses or any(not ipaddress.ip_address(address).is_global for address in addresses):
        raise ValueError("Media URL must resolve only to public internet addresses")


def sign_stream(item_id: str, expires: int, secret: str) -> str:
    return hmac.new(secret.encode(), f"stream:{item_id}:{expires}".encode(), hashlib.sha256).hexdigest()


def verify_stream(item_id: str, expires: int, signature: str, secret: str, max_ttl: int) -> bool:
    # compare_digest(str, str) raises TypeError for non-ASCII input. Reject
    # malformed public query values before constant-time comparison.
    if not re.fullmatch(r"[0-9a-f]{64}", signature):
        return False
    now = int(time.time())
    if expires <= now or expires > now + max_ttl + 5:
        return False
    return hmac.compare_digest(sign_stream(item_id, expires, secret), signature)
