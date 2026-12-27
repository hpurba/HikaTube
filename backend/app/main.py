from __future__ import annotations

import asyncio
import hashlib
import logging
import shutil
import time
from collections.abc import Callable
from contextlib import asynccontextmanager
from datetime import UTC, datetime
from pathlib import Path
from typing import Annotated, Literal
from urllib.parse import unquote, urlsplit

from fastapi import APIRouter, Depends, FastAPI, Header, HTTPException, Query, Request, Response
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse, StreamingResponse
from pydantic import BaseModel, ConfigDict, Field

from .cleanup import QueueCleanup, utc_now
from .db import Database, InvalidPlaybackTimestamp, public_item, public_overview
from .experimental_home import MAX_PAGE_TOKEN
from .experimental_home import home as experimental_home
from .experimental_home import subscriptions as experimental_subscriptions
from .http_security import RequestSecurityMiddleware
from .media import MediaWorker
from .overview import OverviewWorker
from .previews import PreviewService
from .recommendations import Recommendations
from .security import VIDEO_ID, bearer_valid, require_public_dns, sign_stream, validate_source, verify_stream
from .settings import Settings
from .storage import MediaStorageUnavailable
from .streaming import parse_range, read_chunks
from .worker_supervisor import supervise_worker
from .youtube import MAX_COMMENT_PAGE_TOKEN, MAX_SUGGESTION_PAGE_TOKEN, YouTube

logging.getLogger("httpx").setLevel(logging.WARNING)
logging.getLogger("httpcore").setLevel(logging.WARNING)


class QueueInput(BaseModel):
    model_config = ConfigDict(extra="forbid")
    url: str = Field(min_length=1, max_length=2048)
    download_requested: bool = False
    # Compatibility with older clients; never infer this from a download request.
    permission_confirmed: bool = False


class TranscriptInput(BaseModel):
    model_config = ConfigDict(extra="forbid")
    text: str = Field(min_length=1, max_length=1_000_000)


class PlaybackInput(BaseModel):
    model_config = ConfigDict(extra="forbid")
    event: Literal["started", "finished"]
    occurred_at: str | None = Field(default=None, max_length=64)


class PlaylistInput(BaseModel):
    model_config = ConfigDict(extra="forbid")
    video_id: str = Field(pattern=r"^[a-zA-Z0-9_-]{11}$")


class ExperimentalHomeInput(BaseModel):
    model_config = ConfigDict(extra="forbid")
    page_token: str | None = Field(default=None, min_length=1, max_length=MAX_PAGE_TOKEN)


class RecommendationsInput(BaseModel):
    model_config = ConfigDict(extra="forbid")
    page_token: str | None = Field(default=None, min_length=1, max_length=128)


class QueueOrderInput(BaseModel):
    model_config = ConfigDict(extra="forbid")
    ordered_ids: list[str] = Field(max_length=200)


def token_valid(request: Request) -> bool:
    return bearer_valid(request.headers.get("authorization", ""), request.app.state.settings.api_token)


async def authenticate(request: Request) -> None:
    if not token_valid(request):
        raise HTTPException(
            401, "A valid HikaTube bearer token is required", headers={"WWW-Authenticate": "Bearer"}
        )


def get_item(request: Request, item_id: str) -> dict:
    item = request.app.state.db.get(item_id)
    if item is None:
        raise HTTPException(404, "Queue item not found")
    return item


YouTubeToken = Annotated[str, Header(alias="X-YouTube-Access-Token", max_length=4096)]
PageToken = Annotated[str | None, Query(max_length=512)]


def create_app(
    settings: Settings | None = None,
    *,
    start_workers: bool = True,
    clock: Callable[[], datetime] = utc_now,
) -> FastAPI:
    @asynccontextmanager
    async def lifespan(app: FastAPI):
        configured = settings or Settings.from_env()
        configured.validate()
        app.state.settings = configured
        app.state.db = db = Database(configured.data_dir, configured.storage_id)
        db.recover()
        app.state.media = media = MediaWorker(db, configured)
        app.state.overviews = overviews = OverviewWorker(db, configured)
        app.state.cleanup = cleanup = QueueCleanup(db, media, overviews, clock=clock)
        # Remove overdue data before accepting requests, including after a long offline period.
        await cleanup.sweep()
        app.state.youtube = YouTube(configured)
        app.state.recommendations = Recommendations(db, app.state.youtube)
        app.state.previews = PreviewService(configured)
        worker_states = {name: {"running": False} for name in ("media", "overview", "cleanup")}
        workers = (("media", media.run), ("overview", overviews.run), ("cleanup", cleanup.run))
        tasks = (
            [
                asyncio.create_task(supervise_worker(name, run, worker_states))
                for name, run in workers
            ]
            if start_workers
            else []
        )
        app.state.worker_states = worker_states
        app.state.worker_tasks = tasks
        app.state.workers_enabled = start_workers
        app.state.cleanup_task = tasks[2] if start_workers else None
        try:
            yield
        finally:
            await app.state.recommendations.close()
            await app.state.youtube.close()
            await app.state.previews.close()
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)

    app = FastAPI(
        title="HikaTube private API",
        version="0.1.0",
        lifespan=lifespan,
        docs_url=None,
        redoc_url=None,
        openapi_url=None,
    )

    app.add_middleware(RequestSecurityMiddleware, configuration=lambda: app.state.settings)

    @app.exception_handler(MediaStorageUnavailable)
    async def storage_unavailable(_request: Request, exc: MediaStorageUnavailable):
        return JSONResponse({"detail": str(exc)}, status_code=503)

    @app.exception_handler(RequestValidationError)
    async def private_validation(_request: Request, exc: RequestValidationError):
        # Pydantic's default input/ctx may echo OAuth headers, transcripts, URLs
        # or nested request bodies. Keep actionable field locations, never data.
        errors = []
        for error in exc.errors():
            sanitized = {key: error[key] for key in ("type", "loc", "msg") if key in error}
            if error["type"] == "extra_forbidden":
                # Unknown JSON property names are arbitrary input as well.
                sanitized["loc"] = error["loc"][:1]
            errors.append(sanitized)
        return JSONResponse(
            {"detail": errors},
            status_code=422,
        )

    @app.get("/healthz")
    async def healthz():
        return {"status": "ok", "service": "hikatube", "version": "0.1.0"}

    @app.get("/readyz")
    async def readyz(request: Request):
        try:
            with request.app.state.db.connect() as conn:
                conn.execute("SELECT 1").fetchone()
            processor = bool(shutil.which("ffmpeg") and shutil.which("ffprobe"))
            states = request.app.state.worker_states
            workers_enabled = request.app.state.workers_enabled
            workers = not workers_enabled or all(states[name]["running"] for name in ("media", "overview"))
            cleanup_worker = not workers_enabled or states["cleanup"]["running"]
            media_storage = request.app.state.db.storage_available()
            ready = (
                media_storage
                and workers
                and cleanup_worker
                and (processor or not request.app.state.settings.downloads_enabled)
            )
            return JSONResponse(
                {
                    "status": "ready" if ready else "not_ready",
                    "media_processor": processor,
                    "workers": workers,
                    "cleanup_worker": cleanup_worker,
                    "media_storage": media_storage,
                },
                status_code=200 if ready else 503,
            )
        except Exception:
            return JSONResponse({"status": "not_ready"}, status_code=503)

    api = APIRouter(prefix="/api/v1", dependencies=[Depends(authenticate)])

    @api.get("/openapi.json", include_in_schema=False)
    async def openapi():
        return app.openapi()

    @api.get("/config")
    async def config(request: Request, youtube_token: YouTubeToken = ""):
        configured = request.app.state.settings
        browse = bool(configured.youtube_api_key or youtube_token)
        return {
            "app_name": "HikaTube",
            "version": "0.1.0",
            "capabilities": {
                "youtube_browse": browse,
                "youtube_account": True,
                "personalized_home_feed": False,
                "hikatube_recommendations": browse,
                "experimental_home_feed": configured.experimental_youtube_enabled,
                "comments": browse,
                "playlists": True,
                "downloads": configured.downloads_enabled,
                "direct_downloads": configured.downloads_enabled and bool(configured.allowed_media_hosts),
                "youtube_downloads": configured.downloads_enabled
                and (configured.youtube_downloads_approved or configured.experimental_youtube_enabled),
                "overviews": bool(configured.openai_api_key),
                "transcript_provider": bool(
                    configured.groq_api_key
                    if configured.transcript_mode == "groq"
                    else configured.transcript_provider_url
                ),
                "manual_transcripts": True,
                "airplay": True,
            },
            "download_sources": {"allowed_hosts": list(configured.allowed_media_hosts)},
            "playback_speeds": [step / 4 for step in range(2, 21)],
            "limits": {
                "max_queue_items": configured.max_queue_items,
                "max_download_bytes": configured.max_download_bytes,
            },
            "notices": [
                "YouTube's personalized Home feed is unavailable through the official API. "
                "HikaTube recommendations use Mac library playback and subscriptions, "
                "separately from YouTube Home.",
                (
                    "Experimental YouTube downloads and signed-in TV Home are enabled. "
                    "Availability can change; restricted media and unsupported sign-ins fail explicitly."
                    if configured.experimental_youtube_enabled
                    else "YouTube downloads are disabled unless separately configured. "
                    "Prepared media plays in HikaTube's native player."
                ),
                "AI overviews include spoilers and may contain errors. "
                "Video URLs/transcripts go only to configured providers.",
            ],
        }

    @api.get("/feed")
    async def feed(
        request: Request,
        source: Literal["popular", "subscriptions"] = "popular",
        page_token: PageToken = None,
        youtube_token: YouTubeToken = "",
    ):
        return await request.app.state.youtube.feed(source, youtube_token, page_token)

    @api.post("/experimental/youtube/home")
    async def experimental_youtube_home(
        payload: ExperimentalHomeInput, request: Request, youtube_token: YouTubeToken = ""
    ):
        if not request.app.state.settings.experimental_youtube_enabled:
            raise HTTPException(503, "Experimental YouTube integration is disabled")
        return await experimental_home(request.app.state.youtube, youtube_token, payload.page_token)

    @api.post("/recommendations")
    async def recommendations(
        payload: RecommendationsInput, request: Request, youtube_token: YouTubeToken = ""
    ):
        return await request.app.state.recommendations.feed(youtube_token, payload.page_token)

    @api.post("/experimental/youtube/subscriptions")
    async def experimental_youtube_subscriptions(
        payload: ExperimentalHomeInput, request: Request, youtube_token: YouTubeToken = ""
    ):
        if not request.app.state.settings.experimental_youtube_enabled:
            raise HTTPException(503, "Experimental YouTube integration is disabled")
        return await experimental_subscriptions(request.app.state.youtube, youtube_token, payload.page_token)

    @api.get("/search")
    async def search(
        request: Request,
        q: Annotated[str, Query(min_length=1, max_length=200)],
        page_token: PageToken = None,
        youtube_token: YouTubeToken = "",
    ):
        return await request.app.state.youtube.search(q, youtube_token, page_token)

    @api.get("/videos/{video_id}")
    async def video(request: Request, video_id: str, youtube_token: YouTubeToken = ""):
        if not VIDEO_ID.fullmatch(video_id):
            raise HTTPException(422, "Invalid YouTube video ID")
        items = await request.app.state.youtube.videos([video_id], youtube_token)
        if not items:
            raise HTTPException(404, "Video is unavailable")
        return items[0]

    @api.get("/videos/{video_id}/suggestions")
    async def suggestions(
        request: Request,
        video_id: str,
        page_token: Annotated[str | None, Query(max_length=MAX_SUGGESTION_PAGE_TOKEN)] = None,
        youtube_token: YouTubeToken = "",
    ):
        return await request.app.state.youtube.suggestions(video_id, youtube_token, page_token)

    @api.post("/videos/{video_id}/preview")
    async def video_preview(request: Request, video_id: str):
        if not VIDEO_ID.fullmatch(video_id):
            raise HTTPException(422, "Invalid YouTube video ID")
        configured = request.app.state.settings
        base = configured.public_base_url or str(request.base_url).rstrip("/")
        # Reuse an existing completed file without queue mutations or playback events.
        for item in request.app.state.db.ready_videos(video_id):
            path = request.app.state.db.media_path(item)
            if path and path.is_file():
                expires = int(time.time()) + configured.stream_ttl_seconds
                signature = sign_stream(item["id"], expires, configured.stream_secret)
                return {
                    "url": f"{base}/api/v1/queue/{item['id']}/stream?expires={expires}&signature={signature}",
                    "expires_at": datetime.fromtimestamp(expires, UTC).isoformat().replace("+00:00", "Z"),
                }
        preview = await request.app.state.previews.resolve_connected(video_id, request.is_disconnected)
        signature = sign_stream(f"preview:{video_id}", preview.expires, configured.stream_secret)
        return {
            "url": (f"{base}/api/v1/previews/{video_id}/stream?expires={preview.expires}"
                    f"&signature={signature}"),
            "expires_at": datetime.fromtimestamp(preview.expires, UTC).isoformat().replace("+00:00", "Z"),
        }

    @api.get("/videos/{video_id}/comments")
    async def comments(
        request: Request,
        video_id: str,
        page_token: Annotated[str | None, Query(max_length=MAX_COMMENT_PAGE_TOKEN)] = None,
        youtube_token: YouTubeToken = "",
        order: Literal["relevance", "time"] = "relevance",
    ):
        if not VIDEO_ID.fullmatch(video_id):
            raise HTTPException(422, "Invalid YouTube video ID")
        return await request.app.state.youtube.comments(video_id, youtube_token, page_token, order=order)

    @api.get("/playlists")
    async def playlists(request: Request, page_token: PageToken = None, youtube_token: YouTubeToken = ""):
        return await request.app.state.youtube.playlists(youtube_token, page_token)

    @api.get("/channels/{channel_id}")
    async def channel(request: Request, channel_id: str, youtube_token: YouTubeToken = ""):
        return await request.app.state.youtube.channel(channel_id, youtube_token)

    @api.get("/channels/{channel_id}/videos")
    async def channel_videos(
        request: Request,
        channel_id: str,
        order: Literal["recent", "popular"] = "recent",
        page_token: Annotated[str | None, Query(max_length=1024)] = None,
        youtube_token: YouTubeToken = "",
    ):
        return await request.app.state.youtube.channel_videos(channel_id, youtube_token, page_token, order)

    @api.get("/channels/{channel_id}/subscription")
    async def channel_subscription(request: Request, channel_id: str, youtube_token: YouTubeToken = ""):
        return await request.app.state.youtube.channel_subscription(channel_id, youtube_token)

    @api.post("/channels/{channel_id}/subscription")
    async def subscribe_channel(request: Request, channel_id: str, youtube_token: YouTubeToken = ""):
        return await request.app.state.youtube.channel_subscription(
            channel_id, youtube_token, subscribed=True)

    @api.delete("/channels/{channel_id}/subscription")
    async def unsubscribe_channel(request: Request, channel_id: str, youtube_token: YouTubeToken = ""):
        return await request.app.state.youtube.channel_subscription(
            channel_id, youtube_token, subscribed=False)

    @api.get("/playlists/{playlist_id}/items")
    async def playlist_items(
        request: Request,
        playlist_id: str,
        page_token: PageToken = None,
        youtube_token: YouTubeToken = "",
    ):
        if len(playlist_id) > 128:
            raise HTTPException(422, "Invalid playlist ID")
        return await request.app.state.youtube.playlist_items(playlist_id, youtube_token, page_token)

    @api.post("/playlists/{playlist_id}/items", status_code=201)
    async def save_playlist_item(
        request: Request,
        playlist_id: str,
        payload: PlaylistInput,
        youtube_token: YouTubeToken = "",
    ):
        if len(playlist_id) > 128:
            raise HTTPException(422, "Invalid playlist ID")
        return await request.app.state.youtube.save_to_playlist(playlist_id, payload.video_id, youtube_token)

    @api.get("/queue")
    async def queue(request: Request):
        return {"items": request.app.state.db.list_public()}

    @api.put("/queue/order")
    async def queue_order(request: Request, payload: QueueOrderInput):
        try:
            items = request.app.state.db.reorder(payload.ordered_ids)
        except ValueError as exc:
            raise HTTPException(422, str(exc)) from exc
        return {"items": [public_item(item) for item in items]}

    @api.post("/queue", status_code=201)
    async def enqueue(request: Request, payload: QueueInput):
        configured = request.app.state.settings
        if not (payload.download_requested or payload.permission_confirmed):
            raise HTTPException(403, "An explicit download request is required")
        url, video_id = validate_source(payload.url, configured)
        if not configured.downloads_enabled:
            raise HTTPException(
                503, "Downloading is disabled; the backend operator must configure permitted media hosts"
            )
        try:
            await require_public_dns(url, configured)
        except ValueError as exc:
            raise HTTPException(422, str(exc)) from exc
        identifier = video_id or "local_" + hashlib.sha256(url.encode()).hexdigest()[:16]
        title = (
            f"YouTube video {video_id}" if video_id else unquote(Path(urlsplit(url).path).stem)
        ) or "Queued video"
        try:
            item = request.app.state.db.add(
                url,
                identifier,
                title[:300],
                configured.max_queue_items,
                permission_confirmed=payload.permission_confirmed,
            )
        except ValueError as exc:
            raise HTTPException(409, str(exc)) from exc
        request.app.state.media.event.set()
        return public_item(item)

    @api.get("/queue/{item_id}")
    async def queue_item(request: Request, item_id: str):
        return public_item(get_item(request, item_id))

    @api.delete("/queue/{item_id}", status_code=204)
    async def remove_item(request: Request, item_id: str):
        get_item(request, item_id)
        await request.app.state.cleanup.remove(item_id)
        return Response(status_code=204)

    @api.post("/queue/{item_id}/playback")
    async def playback(request: Request, item_id: str, payload: PlaybackInput):
        cleanup = request.app.state.cleanup
        try:
            item = request.app.state.db.record_playback(
                item_id, payload.event, cleanup.clock(), payload.occurred_at
            )
        except InvalidPlaybackTimestamp as exc:
            raise HTTPException(422, str(exc)) from exc
        except ValueError as exc:
            raise HTTPException(409, str(exc)) from exc
        if item is None:
            raise HTTPException(404, "Queue item not found")
        cleanup.event.set()
        return public_item(item)

    @api.post("/queue/{item_id}/retry")
    async def retry(request: Request, item_id: str):
        item = get_item(request, item_id)
        if item["url"].startswith("import:"):
            raise HTTPException(409, "Re-import the original file using the backend CLI")
        if item["status"] != "failed":
            raise HTTPException(409, "Only failed downloads can be retried")
        if not request.app.state.settings.downloads_enabled:
            raise HTTPException(503, "Downloading is disabled in backend configuration")
        validate_source(item["url"], request.app.state.settings)
        request.app.state.db.update(
            item_id, status="queued", progress=0, downloaded_bytes=0, total_bytes=None, error=None
        )
        request.app.state.media.event.set()
        return public_item(get_item(request, item_id))

    @api.post("/queue/{item_id}/stream-url")
    async def stream_url(request: Request, item_id: str):
        item = get_item(request, item_id)
        path = request.app.state.db.media_path(item)
        if item["status"] != "ready" or not path or not path.is_file():
            raise HTTPException(409, "This video is not ready to stream")
        configured = request.app.state.settings
        expires = int(time.time()) + configured.stream_ttl_seconds
        signature = sign_stream(item_id, expires, configured.stream_secret)
        base = configured.public_base_url or str(request.base_url).rstrip("/")
        return {
            "url": f"{base}/api/v1/queue/{item_id}/stream?expires={expires}&signature={signature}",
            "expires_at": datetime.fromtimestamp(expires, UTC).isoformat().replace("+00:00", "Z"),
        }

    @api.get("/queue/{item_id}/overview")
    async def overview(request: Request, item_id: str):
        return public_overview(get_item(request, item_id))

    @api.post("/queue/{item_id}/overview", status_code=202)
    async def generate_overview(request: Request, item_id: str):
        item = request.app.state.db.request_overview(
            item_id, provider_available=bool(request.app.state.settings.openai_api_key)
        )
        if item is None:
            raise HTTPException(404, "Queue item not found or is being removed")
        if item["overview_status"] == "queued":
            request.app.state.overviews.event.set()
        return public_overview(item)

    @api.post("/queue/{item_id}/transcript")
    async def manual_transcript(request: Request, item_id: str, payload: TranscriptInput):
        item = get_item(request, item_id)
        if not payload.text.strip():
            raise HTTPException(422, "Transcript must contain text")
        if item["overview_status"] in {"generating", "queued"}:
            raise HTTPException(
                409, "Wait until the current overview request finishes before changing its transcript"
            )
        request.app.state.db.update(
            item_id,
            transcript=payload.text.strip(),
            overview_status="unavailable",
            overview=None,
            overview_error=None,
        )
        return {"status": "saved", "characters": len(payload.text.strip())}

    app.include_router(api)

    @app.api_route("/api/v1/previews/{video_id}/stream", methods=["GET", "HEAD"])
    async def preview_stream(
        request: Request,
        video_id: str,
        expires: int | None = None,
        signature: Annotated[str, Query(max_length=128)] = "",
    ):
        configured = request.app.state.settings
        signed = expires is not None and verify_stream(
            f"preview:{video_id}", expires, signature, configured.stream_secret,
            configured.stream_ttl_seconds)
        if not token_valid(request) and not signed:
            raise HTTPException(401, "A valid bearer token or unexpired preview URL is required")
        if not VIDEO_ID.fullmatch(video_id):
            raise HTTPException(422, "Invalid YouTube video ID")
        return await request.app.state.previews.stream(
            video_id, request.headers.get("range"), head=request.method == "HEAD")

    # AVPlayer does not reliably forward custom HTTP headers on range requests.
    # Signed URLs are scoped to one item.
    @app.api_route("/api/v1/queue/{item_id}/stream", methods=["GET", "HEAD"])
    async def stream(
        request: Request,
        item_id: str,
        expires: int | None = None,
        signature: Annotated[str, Query(max_length=128)] = "",
    ):
        configured = request.app.state.settings
        signed = expires is not None and verify_stream(
            item_id,
            expires,
            signature,
            configured.stream_secret,
            configured.stream_ttl_seconds,
        )
        if not token_valid(request) and not signed:
            raise HTTPException(401, "A valid bearer token or unexpired stream URL is required")
        item = get_item(request, item_id)
        path = request.app.state.db.media_path(item)
        if item["status"] != "ready" or not path or not path.is_file():
            raise HTTPException(409, "This video is not ready to stream")
        size = path.stat().st_size
        start, end, partial = parse_range(request.headers.get("range"), size)
        length = max(end - start + 1, 0)
        headers = {
            "Accept-Ranges": "bytes",
            "Content-Length": str(length),
            "Content-Type": "video/mp4",
            "Content-Disposition": 'inline; filename="video.mp4"',
        }
        if partial:
            headers["Content-Range"] = f"bytes {start}-{end}/{size}"
        if request.method == "HEAD":
            return Response(headers=headers, status_code=206 if partial else 200)
        return StreamingResponse(
            read_chunks(path, start, length), headers=headers, status_code=206 if partial else 200
        )

    return app


app = create_app()
