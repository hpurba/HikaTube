"""Bounded admission for the single-owner API, including behind a public proxy.

Limits are process-wide, deliberately independent of spoofable forwarding headers.
They are basic resource protection, not a substitute for an edge DDoS service.
"""
from __future__ import annotations

import asyncio
import re
from collections import deque
from collections.abc import Callable
from time import monotonic
from urllib.parse import parse_qs

from starlette.datastructures import Headers, MutableHeaders
from starlette.responses import JSONResponse
from starlette.types import ASGIApp, Message, Receive, Scope, Send

from .security import bearer_valid, verify_stream
from .settings import Settings

MAX_BODY_BYTES = 2 * 1024**2
BODY_TIMEOUT_SECONDS = 30
PUBLIC_REQUESTS_PER_MINUTE = 120
API_REQUESTS_PER_MINUTE = 300
STREAM_PATH = re.compile(r"^/api/v1/(queue|previews)/([^/]{1,128})/stream$")


def signed_stream(scope: Scope, settings: Settings) -> bool:
    match = STREAM_PATH.fullmatch(scope.get("path", ""))
    if scope["method"] not in {"GET", "HEAD"} or not match:
        return False
    try:
        query = parse_qs(scope.get("query_string", b"").decode("ascii"), keep_blank_values=True)
        # Match Starlette's last-value handling for repeated query parameters.
        expiry = query.get("expires", [""])[-1]
        if not expiry.isascii() or not expiry.isdecimal() or len(expiry) > 20:
            return False
        signature = query.get("signature", [""])[-1]
        item_id = f"preview:{match[2]}" if match[1] == "previews" else match[2]
        return verify_stream(
            item_id, int(expiry), signature, settings.stream_secret, settings.stream_ttl_seconds
        )
    except (UnicodeError, ValueError):
        return False


class RequestSecurityMiddleware:
    def __init__(self, app: ASGIApp, configuration: Callable[[], Settings]):
        self.app = app
        self.configuration = configuration
        self.public_requests: deque[float] = deque()
        self.api_requests: deque[float] = deque()

    @staticmethod
    def admitted(requests: deque[float], limit: int) -> bool:
        now = monotonic()
        while requests and requests[0] <= now - 60:
            requests.popleft()
        if len(requests) >= limit:
            return False
        requests.append(now)
        return True

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return

        async def private_send(message: Message) -> None:
            if message["type"] == "http.response.start":
                headers = MutableHeaders(scope=message)
                headers["Cache-Control"] = "no-store"
                headers["X-Content-Type-Options"] = "nosniff"
                headers["Referrer-Policy"] = "no-referrer"
            await send(message)

        async def reject(status: int, detail: str, *, headers: dict | None = None) -> None:
            await JSONResponse({"detail": detail}, status_code=status, headers=headers)(
                scope, receive, private_send
            )

        settings = self.configuration()
        headers = Headers(scope=scope)
        authorized = bearer_valid(headers.get("authorization", ""), settings.api_token)
        stream = bool(
            scope["method"] in {"GET", "HEAD"} and STREAM_PATH.fullmatch(scope["path"])
            and (authorized or signed_stream(scope, settings))
        )
        protected = scope["path"] == "/api/v1" or scope["path"].startswith("/api/v1/")
        if not authorized and not stream:
            if not self.admitted(self.public_requests, PUBLIC_REQUESTS_PER_MINUTE):
                await reject(429, "Too many requests; retry shortly", headers={"Retry-After": "60"})
                return
            # Reject before reading/parsing attacker-supplied API request bodies.
            if protected:
                await reject(
                    401, "A valid HikaTube bearer token or unexpired stream URL is required",
                    headers={"WWW-Authenticate": "Bearer"},
                )
                return
        elif protected and not stream:
            if not self.admitted(self.api_requests, API_REQUESTS_PER_MINUTE):
                await reject(429, "Too many API requests; retry shortly", headers={"Retry-After": "60"})
                return

        if scope["method"] in {"POST", "PUT", "PATCH"}:
            lengths = headers.getlist("content-length")
            if not lengths:
                await reject(411, "Content-Length is required")
                return
            if len(lengths) != 1 or headers.get("transfer-encoding"):
                await reject(400, "Ambiguous request body framing")
                return
            length = lengths[0]
            if not length.isascii() or not length.isdecimal() or len(length) > 10:
                await reject(413, "Request body exceeds the supported size")
                return
            expected = int(length)
            if expected > MAX_BODY_BYTES:
                await reject(413, "Request body exceeds the supported size")
                return
            # Check actual received bytes too; Content-Length alone is not a
            # memory bound for ASGI clients or a misconfigured reverse proxy.
            chunks, size = [], 0
            try:
                async with asyncio.timeout(BODY_TIMEOUT_SECONDS):
                    while True:
                        message = await receive()
                        if message["type"] == "http.disconnect":
                            return
                        chunk = message.get("body", b"")
                        size += len(chunk)
                        if size > MAX_BODY_BYTES:
                            await reject(413, "Request body exceeds the supported size")
                            return
                        chunks.append(chunk)
                        if not message.get("more_body", False):
                            break
            except TimeoutError:
                await reject(408, "Request body was not received in time")
                return
            if size != expected:
                await reject(400, "Request body length does not match Content-Length")
                return
            body = b"".join(chunks)
            delivered = False

            async def bounded_receive() -> Message:
                nonlocal delivered
                if not delivered:
                    delivered = True
                    return {"type": "http.request", "body": body, "more_body": False}
                return await receive()

            await self.app(scope, bounded_receive, private_send)
        else:
            await self.app(scope, receive, private_send)
