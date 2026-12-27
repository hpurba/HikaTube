"""Request-scoped, read-only TV Home probe; no cookies or refresh credentials.

TV context follows YouTube.js ec7ef07; TV browse/section shapes follow its
unmerged TV-client PR 872, including grid/section subscriptions continuations.
This private protocol is experimental:
an iOS youtube.readonly access token is not guaranteed to work with TV.
https://github.com/LuanRT/YouTube.js/blob/ec7ef07/src/utils/Constants.ts
https://github.com/LuanRT/YouTube.js/pull/872
"""

from __future__ import annotations

import asyncio
import json
import logging
import re
from collections.abc import Iterator
from urllib.parse import urlsplit

import httpx
from fastapi import HTTPException

from .security import VIDEO_ID
from .youtube import CHANNEL_ID, YouTube

TV_URL = "https://www.youtube.com/youtubei/v1/browse"
TV_VERSION = "7.20260311.12.00"
MAX_RESPONSE_BYTES = 2 * 1024 * 1024
MAX_PAGE_TOKEN = 8192
MAX_DEPTH = 40
MAX_NODES = 50_000
MAX_ITEMS = 500
logger = logging.getLogger(__name__)
DIAGNOSTIC_HEADER = "X-HikaTube-TV-Reason"
DIAGNOSTIC_REASONS = frozenset({
    "none", "unsupported_shape", "traversal_nodes_limit", "traversal_depth_limit", "object_required",
    "auth_proof_missing", "provider_error", "continuation_shape", "continuation_token_invalid",
    "surface_container_missing", "subscriptions_continuation_shape", "subscriptions_navigation_shape",
    "subscriptions_tab_shape", "subscriptions_surface_missing", "subscriptions_cards_shape",
    "home_continuation_shape", "home_container_missing", "home_contents_shape",
    "no_supported_videos", "item_limit", "official_account_shape", "tv_http_rejected",
    "tv_body_limit", "tv_json_invalid", "missing_token", "invalid_token", "invalid_page_token",
    "official_http_error", "tv_rate_limited", "tv_http_error", "network_error", "timeout",
})
UNSUPPORTED = (
    "Experimental TV Home is unavailable for this sign-in or response format. "
    "The existing Google sign-in may not support YouTube's TV client; "
    "Popular and Subscriptions remain available."
)


def unsupported(reason: str = "unsupported_shape") -> HTTPException:
    # Only fixed codes may reach response headers or logs. Never pass provider
    # error messages, identifiers, continuation tokens, or arbitrary JSON keys.
    code = reason if reason in DIAGNOSTIC_REASONS else "unsupported_shape"
    return HTTPException(503, UNSUPPORTED, headers={DIAGNOSTIC_HEADER: code})


def response_shape(data: object) -> str:
    """Describe known envelope shapes without collecting any provider values."""
    if not isinstance(data, dict):
        return "non_object"
    if "continuationContents" in data:
        continuation = data["continuationContents"]
        if not isinstance(continuation, dict):
            return "continuation_non_object"
        for key, label in (("sectionListContinuation", "section_continuation"),
                           ("gridContinuation", "grid_continuation"),
                           ("tvSurfaceContentContinuation", "surface_continuation")):
            if key in continuation:
                return label
        return "continuation_other"
    contents = data.get("contents")
    if not isinstance(contents, dict):
        return "contents_missing"
    browse = contents.get("tvBrowseRenderer")
    if not isinstance(browse, dict):
        return "contents_other"
    content = browse.get("content")
    if isinstance(content, dict):
        if "sectionListRenderer" in content:
            return "tv_section_list"
        if "tvSecondaryNavRenderer" in content:
            return "tv_secondary_nav"
    return "tv_browse_other"


def valid_page_token(token: str) -> bool:
    return bool(token) and len(token) <= MAX_PAGE_TOKEN and all(33 <= ord(c) <= 126 for c in token)


def walk(value: object) -> Iterator[dict]:
    """Bound every traversal, including ignored branches of provider JSON."""
    stack = [(value, 0)]
    count = 0
    while stack:
        node, depth = stack.pop()
        count += 1
        if count > MAX_NODES:
            raise unsupported("traversal_nodes_limit")
        if depth > MAX_DEPTH:
            raise unsupported("traversal_depth_limit")
        if isinstance(node, dict):
            yield node
            stack.extend((child, depth + 1) for child in reversed(list(node.values())))
        elif isinstance(node, list):
            stack.extend((child, depth + 1) for child in reversed(node))


def text(value: object, limit: int = 1000) -> str:
    if isinstance(value, str):
        return value[:limit]
    if not isinstance(value, dict):
        return ""
    if isinstance(value.get("simpleText"), str):
        return value["simpleText"][:limit]
    runs = value.get("runs", [])
    if not isinstance(runs, list):
        return ""
    return "".join(run.get("text", "") for run in runs if isinstance(run, dict)
                   and isinstance(run.get("text"), str))[:limit]


def authentication_proof(data: object) -> str:
    if not isinstance(data, dict):
        return "missing"
    context = data.get("responseContext")
    if not isinstance(context, dict):
        return "missing"
    web = context.get("mainAppWebResponseContext", {})
    # An explicit logged-out response always wins over contradictory tracking.
    if isinstance(web, dict) and web.get("loggedOut") is True:
        return "logged_out"
    web_authenticated = isinstance(web, dict) and web.get("loggedOut") is False
    tracking = context.get("serviceTrackingParams", [])
    if not isinstance(tracking, list):
        return "web" if web_authenticated else "missing"
    values = []
    for service in tracking:
        if not isinstance(service, dict) or not isinstance(service.get("params"), list):
            continue
        values.extend(param.get("value") for param in service["params"]
                      if isinstance(param, dict) and param.get("key") == "logged_in")
    if "0" in values:
        return "logged_out"
    if web_authenticated:
        return "web_and_tracking" if "1" in values else "web"
    return "tracking" if "1" in values else "missing"


def authenticated(data: dict) -> bool:
    return authentication_proof(data) in {"web", "tracking", "web_and_tracking"}


def thumbnail(card: dict, *, channel: bool = False) -> str | None:
    for node in walk(card):
        thumbnails = node.get("thumbnails")
        if not isinstance(thumbnails, list):
            continue
        for item in reversed(thumbnails):
            url = item.get("url") if isinstance(item, dict) else None
            if not isinstance(url, str) or len(url) > 2048:
                continue
            try:
                parts = urlsplit(url)
                host = parts.hostname or ""
                if (parts.scheme == "https" and not parts.username and not parts.password
                        and parts.port in (None, 443)
                        and (host == "ytimg.com" or host.endswith(".ytimg.com")
                             or channel and host in {"yt3.ggpht.com", "yt3.googleusercontent.com"})):
                    return url
            except ValueError:
                continue
    return None


def linked_channel_id(owner: object) -> str | None:
    ids = set()
    for node in walk(owner):
        endpoint = node.get("browseEndpoint")
        identifier = endpoint.get("browseId") if isinstance(endpoint, dict) else None
        if isinstance(identifier, str) and CHANNEL_ID.fullmatch(identifier):
            ids.add(identifier)
    # Ambiguous linked metadata is not enough to attribute a channel.
    return next(iter(ids)) if len(ids) == 1 else None


def channel_thumbnail(card: dict, channel_id: str | None) -> str | None:
    if channel_id is None:
        return None
    for node in walk(card.get("channelThumbnailSupportedRenderers")):
        for key in ("channelThumbnailWithLinkRenderer", "channelThumbnailRenderer"):
            renderer = node.get(key)
            if isinstance(renderer, dict) and linked_channel_id(renderer) == channel_id:
                return thumbnail(renderer, channel=True)
    return None


def published_time_text(card: dict) -> str | None:
    # Preserve only the provider's explicitly named publication field. Generic
    # metadata lines can be views, badges, or channel names; never infer dates.
    for node in walk(card):
        value = text(node.get("publishedTimeText"), 80)
        clean = " ".join("".join(c for c in value if c.isprintable() or c.isspace()).split())
        if clean:
            return clean
    return None


def video(card: dict, *, tile: bool = False) -> dict | None:
    channel_id = None
    if tile:
        if card.get("contentType") not in (None, "TILE_CONTENT_TYPE_VIDEO", "TILE_CONTENT_TYPE_SHORTS"):
            return None
        command = card.get("onSelectCommand", {})
        endpoint = command.get("watchEndpoint", {}) if isinstance(command, dict) else {}
        video_id = endpoint.get("videoId") if isinstance(endpoint, dict) else None
        video_id = video_id or card.get("contentId")
        metadata = card.get("metadata", {})
        metadata = metadata.get("tileMetadataRenderer", {}) if isinstance(metadata, dict) else {}
        metadata = metadata if isinstance(metadata, dict) else {}
        title = text(metadata.get("title"))
        channel = ""
        # TV channel metadata is a linked line item; avoid labelling view counts
        # or relative publication dates as a channel name.
        for node in walk(metadata.get("lines", [])):
            line = node.get("lineItemRenderer")
            if not isinstance(line, dict):
                continue
            if any(isinstance(n.get("browseEndpoint"), dict) for n in walk(line)):
                channel = text(line.get("text"), 300)
                if channel:
                    channel_id = linked_channel_id(line)
                    break
    else:
        video_id = card.get("videoId")
        title = text(card.get("title"))
        owner = card.get("ownerText") or card.get("shortBylineText") or card.get("longBylineText")
        channel = text(owner, 300)
        channel_id = linked_channel_id(owner)
    if not isinstance(video_id, str) or not VIDEO_ID.fullmatch(video_id) or not title:
        return None
    duration = None
    for node in walk(card):
        overlay = node.get("thumbnailOverlayTimeStatusRenderer")
        value = text(overlay.get("text")) if isinstance(overlay, dict) else ""
        if re.fullmatch(r"\d{1,3}:\d{2}(?::\d{2})?", value):
            duration = sum(int(part) * 60 ** index for index, part in enumerate(reversed(value.split(":"))))
            break
    return {
        "id": video_id, "title": title, "channel": channel, "thumbnail_url": thumbnail(card),
        "channel_id": channel_id, "channel_thumbnail_url": channel_thumbnail(card, channel_id),
        "duration_seconds": duration, "view_count": None, "published_at": None, "description": "",
        "published_time_text": published_time_text(card),
    }


def continuation_token(container: dict) -> str | None:
    """Read only this page's continuation, never a shelf's nested token."""
    continuations = container.get("continuations", [])
    if not isinstance(continuations, list):
        raise unsupported("continuation_shape")
    single = container.get("continuation")
    if single is not None:
        if not isinstance(single, dict):
            raise unsupported("continuation_shape")
        continuations = [*continuations, single]
    for entry in continuations:
        if not isinstance(entry, dict):
            raise unsupported("continuation_shape")
        for key in ("nextContinuationData", "reloadContinuationData"):
            value = entry.get(key)
            if isinstance(value, dict) and "continuation" in value:
                candidate = value["continuation"]
                if not isinstance(candidate, str) or not valid_page_token(candidate):
                    raise unsupported("continuation_token_invalid")
                return candidate
    return None


def surface_container(surface: dict) -> dict:
    content = surface.get("content")
    if isinstance(content, dict):
        for renderer in ("gridRenderer", "sectionListRenderer"):
            container = content.get(renderer)
            if isinstance(container, dict):
                return container
    raise unsupported("surface_container_missing")


def parse_subscriptions(data: object) -> dict:
    if not isinstance(data, dict):
        raise unsupported("object_required")
    for _ in walk(data):
        pass
    if not authenticated(data):
        raise unsupported("auth_proof_missing")
    if "error" in data:
        raise unsupported("provider_error")
    surface = None
    continuation_page = data.get("continuationContents")
    if continuation_page is not None:
        if not isinstance(continuation_page, dict):
            raise unsupported("subscriptions_continuation_shape")
        # Current TV feeds use grid/section continuations directly. Older
        # responses wrap the same page in a TV surface continuation.
        container = continuation_page.get("gridContinuation",
                                          continuation_page.get("sectionListContinuation"))
        if container is None:
            surface = continuation_page.get("tvSurfaceContentContinuation")
            if not isinstance(surface, dict):
                raise unsupported("subscriptions_continuation_shape")
            container = surface_container(surface)
        if not isinstance(container, dict):
            raise unsupported("subscriptions_continuation_shape")
    else:
        contents = data.get("contents")
        browse = contents.get("tvBrowseRenderer") if isinstance(contents, dict) else None
        content = browse.get("content") if isinstance(browse, dict) else None
        nav = content.get("tvSecondaryNavRenderer") if isinstance(content, dict) else None
        sections = nav.get("sections") if isinstance(nav, dict) else None
        if not isinstance(sections, list) or not sections:
            raise unsupported("subscriptions_navigation_shape")
        first = sections[0].get("tvSecondaryNavSectionRenderer") if isinstance(sections[0], dict) else None
        tabs = first.get("tabs") if isinstance(first, dict) else None
        if not isinstance(tabs, list):
            raise unsupported("subscriptions_tab_shape")
        valid_tabs = [entry["tabRenderer"] for entry in tabs if isinstance(entry, dict)
                      and isinstance(entry.get("tabRenderer"), dict)]
        all_tabs = [tab for tab in valid_tabs if tab.get("title") == "All"]
        if not all_tabs:
            # Localized TV responses need not call the active tab "All".
            all_tabs = [tab for tab in valid_tabs if tab.get("selected") is True]
        if not all_tabs:
            # Some clients omit selected but include content for only one tab.
            all_tabs = [tab for tab in valid_tabs if isinstance(tab.get("content"), dict)]
        if len(all_tabs) != 1:
            raise unsupported("subscriptions_tab_shape")
        tab_content = all_tabs[0].get("content")
        surface = tab_content.get("tvSurfaceContentRenderer") if isinstance(tab_content, dict) else None
        if not isinstance(surface, dict):
            raise unsupported("subscriptions_surface_missing")
        container = surface_container(surface)
    cards = container.get("items", container.get("contents"))
    if not isinstance(cards, list):
        raise unsupported("subscriptions_cards_shape")
    items = []
    for entry in walk(cards):
        for renderer in ("tileRenderer", "videoRenderer", "gridVideoRenderer", "compactVideoRenderer"):
            card = entry.get(renderer)
            item = video(card, tile=renderer == "tileRenderer") if isinstance(card, dict) else None
            if item:
                items.append(item)
                if len(items) > MAX_ITEMS:
                    raise unsupported("item_limit")
    if cards and not items:
        raise unsupported("no_supported_videos")
    page_token = continuation_token(container)
    surface_token = continuation_token(surface) if surface is not None else None
    page_token = page_token or surface_token
    return {"items": items, "next_page_token": page_token,
            "source": "experimental_tv_subscriptions", "personalized": True,
            "notice": "Experimental signed-in YouTube TV subscriptions."}


def parse_home(data: object) -> dict:
    if not isinstance(data, dict):
        raise unsupported("object_required")
    # Complete this pass before accepting auth proof or partially parsing items.
    for _ in walk(data):
        pass
    if not authenticated(data):
        raise unsupported("auth_proof_missing")
    if "error" in data:
        raise unsupported("provider_error")
    continuation_contents = data.get("continuationContents")
    container = (continuation_contents.get("sectionListContinuation")
                 if isinstance(continuation_contents, dict) else None)
    if continuation_contents is not None and container is None:
        raise unsupported("home_continuation_shape")
    if container is None:
        for node in walk(data.get("contents")):
            if "sectionListRenderer" in node:
                container = node["sectionListRenderer"]
                break
    if not isinstance(container, dict):
        raise unsupported("home_container_missing")
    if not isinstance(container.get("contents"), list):
        raise unsupported("home_contents_shape")
    items = []
    ids = set()
    for node in walk(container["contents"]):
        for renderer in ("tileRenderer", "videoRenderer", "gridVideoRenderer", "compactVideoRenderer"):
            card = node.get(renderer)
            if not isinstance(card, dict):
                continue
            item = video(card, tile=renderer == "tileRenderer")
            if item and item["id"] not in ids:
                ids.add(item["id"])
                items.append(item)
                if len(items) > MAX_ITEMS:
                    raise unsupported("item_limit")
    if container["contents"] and not items:
        raise unsupported("no_supported_videos")
    page_token = continuation_token(container)
    return {
        "items": items, "next_page_token": page_token, "source": "experimental_tv",
        "personalized": True,
        "notice": "Experimental signed-in YouTube TV Home. Recommendations can differ from YouTube's app.",
    }


async def home(youtube: YouTube, token: str, page_token: str | None = None,
               *, subscriptions: bool = False) -> dict:
    stage = "validation"
    official_status = None
    tv_status = None
    auth = "not_checked"
    shape = "not_checked"
    reason = "unsupported_shape"

    async def observe_official(response: httpx.Response) -> None:
        nonlocal official_status
        official_status = response.status_code

    def diagnostic(*, failed: bool) -> None:
        # No exception interpolation or extra context: every string below is a
        # fixed category, and the only numbers are upstream HTTP statuses.
        log = logger.warning if failed else logger.info
        log("youtube_tv_diagnostic feed=%s stage=%s outcome=%s official_status=%s "
            "tv_status=%s auth=%s shape=%s reason=%s",
            "subscriptions" if subscriptions else "home", stage, "failed" if failed else "ok",
            official_status if official_status is not None else "unknown",
            tv_status if tv_status is not None else "unknown", auth, shape,
            reason if reason in DIAGNOSTIC_REASONS else "unsupported_shape")

    try:
        if not token:
            reason = "missing_token"
            raise HTTPException(401, "Connect your YouTube account to try experimental TV Home")
        if len(token) > 4096 or not all(33 <= ord(c) <= 126 for c in token):
            reason = "invalid_token"
            raise HTTPException(400, "Invalid YouTube access token")
        if page_token is not None and not valid_page_token(page_token):
            reason = "invalid_page_token"
            raise HTTPException(422, "Invalid experimental Home page token")
        async with asyncio.timeout(25):
            stage = "official_probe"
            reason = "official_http_error"
            # Capture only the actual HTTP status before YouTube.request maps
            # provider errors. The hook never reads URLs, headers, or bodies.
            async with httpx.AsyncClient(timeout=30, trust_env=False, follow_redirects=False,
                                         event_hooks={"response": [observe_official]}) as client:
                account = await youtube.request(
                    "channels", {"part": "id", "mine": "true", "maxResults": 1}, token,
                    account_required=True, client=client,
                )
            # mine=true requires OAuth even when the viewer owns no channels.
            # Explicit TV authentication proof remains mandatory below.
            if (not isinstance(account, dict) or not isinstance(account.get("items"), list)
                    or not all(isinstance(item, dict) and isinstance(item.get("id"), str)
                               and item["id"] for item in account["items"])):
                raise unsupported("official_account_shape")
            body = {"context": {"client": {
                "clientName": "TVHTML5", "clientVersion": TV_VERSION,
                "hl": "en", "gl": youtube.settings.youtube_region,
            }}}
            body.update({"continuation": page_token} if page_token else
                        {"browseId": "FEsubscriptions" if subscriptions else "default"})
            headers = {
                "Authorization": f"Bearer {token}", "X-Youtube-Client-Name": "7",
                "X-Youtube-Client-Version": TV_VERSION,
                "User-Agent": "Mozilla/5.0 (ChromiumStylePlatform) Cobalt/Version",
                "Origin": "https://www.youtube.com", "Referer": "https://www.youtube.com/tv",
            }
            stage = "tv_request"
            reason = "tv_http_error"
            async with httpx.AsyncClient(timeout=15, trust_env=False, follow_redirects=False) as client:
                async with client.stream("POST", TV_URL, headers=headers, json=body) as response:
                    tv_status = response.status_code
                    if response.status_code in (400, 401, 403):
                        raise unsupported("tv_http_rejected")
                    if response.status_code == 429:
                        reason = "tv_rate_limited"
                        raise HTTPException(429, "Experimental TV Home is rate limited; try later")
                    if response.status_code != 200:
                        raise HTTPException(502, "Experimental TV Home is temporarily unavailable")
                    stage = "tv_body"
                    content = bytearray()
                    async for chunk in response.aiter_bytes(chunk_size=8192):
                        if len(content) + len(chunk) > MAX_RESPONSE_BYTES:
                            raise unsupported("tv_body_limit")
                        content.extend(chunk)
            stage = "tv_parse"
            try:
                data = json.loads(content)
            except (ValueError, RecursionError) as exc:
                raise unsupported("tv_json_invalid") from exc
            auth = authentication_proof(data)
            shape = response_shape(data)
            result = parse_subscriptions(data) if subscriptions else parse_home(data)
            reason = "none"
            diagnostic(failed=False)
            return result
    except HTTPException as exc:
        code = (exc.headers or {}).get(DIAGNOSTIC_HEADER, reason)
        reason = code if code in DIAGNOSTIC_REASONS else "unsupported_shape"
        diagnostic(failed=True)
        raise
    except (httpx.HTTPError, TimeoutError) as exc:
        reason = "timeout" if isinstance(exc, (TimeoutError, httpx.TimeoutException)) else "network_error"
        diagnostic(failed=True)
        raise HTTPException(502, "Experimental TV Home is temporarily unreachable") from exc


async def subscriptions(youtube: YouTube, token: str, page_token: str | None = None) -> dict:
    return await home(youtube, token, page_token, subscriptions=True)
