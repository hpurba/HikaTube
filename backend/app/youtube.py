from __future__ import annotations

import asyncio
import hashlib
import re
import time
import unicodedata
from collections import OrderedDict
from dataclasses import dataclass

import httpx
from fastapi import HTTPException

from .security import VIDEO_ID
from .settings import Settings

SUGGESTION_CACHE_SECONDS = 300
SUGGESTION_CACHE_PAGES = 64
MAX_SUGGESTION_REQUESTS = 8
SuggestionKey = tuple[str, str, str | None]
CHANNEL_ID = re.compile(r"UC[a-zA-Z0-9_-]{22}")
CHANNEL_DATE_TOKEN_PREFIX = "channel-date:"
MAX_COMMENT_PAGE_TOKEN = 4096
MAX_SUGGESTION_PAGE_TOKEN = 2048
SUGGESTION_CURSOR_VERSION = "r2"
TOPIC_FILLER = set("""
a an and are as at be been being but by can could did do does doing for from had has have he her hers him his
how i if in into is it its just me mine more most much my of on only or our ours out she so some than that
the their theirs them then there these they this those through to too up us very was we were what when where
which who why will with would you your yours official video videos channel youtube subscribe hd 4k 8k
full episode episodes documentary documentaries podcast podcasts new best top finally ready went go going
replaced replace tried trying try changed
change changes something anything everything nothing completely actually really ever again now today watch
watching look looking tested test tests testing explained explains explaining surprising surprised amazing
insane lazy laziest
review reviews tech technology guide guides tutorial tutorials world first invented invent inventing created
create creating made make making build built building workflow
not never ridiculously expensive inexpensive cheap cheaper cheapest costly affordable
""".split())
TOPIC_WEAK = {"pro", "max", "ultra"}


def topic_words(text: object) -> list[str]:
    if not isinstance(text, str):
        return []
    return re.findall(r"[^\W_]+", unicodedata.normalize("NFKC", text), re.UNICODE)


def topic_term(word: str) -> str:
    word = word.casefold()
    if word.endswith("ies") and len(word) > 5:
        return word[:-3] + "y"
    if word.endswith("sses"):
        return word[:-2]
    if word.endswith("s") and len(word) > 4 and not word.endswith(("ss", "us", "ics", "ous")):
        return word[:-1]
    return word


def topic_terms(text: str) -> list[str]:
    return [topic_term(word) for word in topic_words(text)
            if len(word) >= 2 and not word.isdecimal()
            and word.casefold() not in TOPIC_FILLER | TOPIC_WEAK]


def suggestion_score(seed: dict, candidate: dict) -> int:
    """Require title evidence; descriptions, categories and tags cannot qualify a hit."""
    source, target = seed.get("snippet", {}), candidate.get("snippet", {})
    if not isinstance(source, dict) or not isinstance(target, dict):
        return 0
    terms, title = topic_terms(source.get("title", "")), topic_terms(target.get("title", ""))
    unique, matched = set(terms), set(terms) & set(title)
    # Product variants such as Vision Pro can be specific even without the
    # manufacturer's name. A modifier alone never supplies topic evidence.
    def product_phrases(snippet: dict) -> set[tuple[str, str]]:
        words = [topic_term(word) for word in topic_words(snippet.get("title", ""))]
        return {(first, second) for first, second in zip(words, words[1:], strict=False)
                if first not in TOPIC_FILLER | TOPIC_WEAK and len(first) >= 4 and second in TOPIC_WEAK}

    source_products = product_phrases(source)
    products = source_products & product_phrases(target)
    if not unique or (len(matched) < min(2, len(unique)) and not products):
        return 0
    # Short acronyms alone are ambiguous; a one-word topic must be distinctive.
    if len(unique) == 1:
        term = next(iter(unique))
        if len(term) < 4 and re.fullmatch(r"[\u3040-\u30ff\u3400-\u9fff]{3}", term) is None:
            return 0
    if len(unique) == 1 and source_products and not products:
        return 0
    phrases = set(zip(terms, terms[1:], strict=False)) & set(zip(title, title[1:], strict=False))
    raw_tags = target.get("tags")
    tags = {term for tag in raw_tags if isinstance(tag, str) for term in topic_terms(tag)} if (
        isinstance(raw_tags, list)) else set()
    same_channel = bool(source.get("channelId") and source.get("channelId") == target.get("channelId"))
    return (len(matched) * 4 + len(phrases | products) * 3
            + min(len(unique & tags), 3) + int(same_channel))


def require_channel_id(channel_id: str) -> None:
    if not CHANNEL_ID.fullmatch(channel_id):
        raise HTTPException(422, "Invalid YouTube channel ID")


def channel_page_token(value: str | None, *, previous: str | None = None) -> str | None:
    if (not isinstance(value, str) or not value or len(value) > 512
            or not all(33 <= ord(char) <= 126 for char in value) or value == previous):
        return None
    return value


def optional_count(value: object) -> int | None:
    if isinstance(value, (str, int)) and not isinstance(value, bool):
        try:
            number = int(value)
            return number if number >= 0 else None
        except ValueError:
            pass
    return None


def suggestion_query(title: str, channel: str) -> str:
    """Keep the subject at either end of the title; never substitute a creator name."""
    words = list(dict.fromkeys(word for word in topic_words(title) if word.casefold() not in TOPIC_FILLER))
    if not topic_terms(title):
        return ""
    if len(words) > 14:
        words = words[:4] + words[-10:]
    while len(" ".join(words)) > 180 and len(words) > 1:
        words.pop(0)
    return " ".join(words)[:180].strip()


def explicitly_short(item: dict) -> bool:
    """Data API has no isShort filter; exclude explicit creator Shorts labels."""
    snippet = item.get("snippet", {})
    if not isinstance(snippet, dict):
        return False
    title = snippet.get("title", "")
    tags = snippet.get("tags", [])
    return (isinstance(title, str) and re.search(
                r"#(?:shorts|ytshorts|youtubeshorts)\b", title, re.IGNORECASE) is not None
            or isinstance(tags, list) and any(isinstance(tag, str) and tag.casefold() in {
                "shorts", "youtube shorts", "ytshorts", "youtubeshorts",
            } for tag in tags))


def duration_seconds(value: str | None) -> float | None:
    if not value:
        return None
    match = re.fullmatch(r"P(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+(?:\.\d+)?)S)?)?", value)
    if not match:
        return None
    return sum(
        float(part or 0) * multiplier
        for part, multiplier in zip(match.groups(), [86400, 3600, 60, 1], strict=True)
    )


def thumbnail(snippet: dict) -> str | None:
    thumbnails = snippet.get("thumbnails", {})
    return next(
        (thumbnails[key].get("url") for key in ("maxres", "high", "medium", "default") if key in thumbnails),
        None,
    )


def video_dto(item: dict) -> dict:
    snippet, details, stats = (
        item.get("snippet", {}),
        item.get("contentDetails", {}),
        item.get("statistics", {}),
    )
    item_id = item.get("id")
    if isinstance(item_id, dict):
        item_id = item_id.get("videoId")
    return {
        "id": item_id or details.get("videoId") or snippet.get("resourceId", {}).get("videoId"),
        "title": snippet.get("title", "Untitled video"),
        "channel": snippet.get("channelTitle", ""),
        "channel_id": snippet.get("channelId"),
        "channel_thumbnail_url": None,
        "thumbnail_url": thumbnail(snippet),
        "duration_seconds": duration_seconds(details.get("duration")),
        "view_count": int(stats["viewCount"]) if stats.get("viewCount") else None,
        "published_at": snippet.get("publishedAt"),
        "description": snippet.get("description", ""),
    }


@dataclass
class SuggestionRequest:
    task: asyncio.Task
    waiters: int = 0


class YouTube:
    def __init__(self, settings: Settings):
        self.settings = settings
        # Bounded, five-minute, in-memory pages only. Hash the caller credential
        # to isolate accounts without keeping raw access tokens in cache keys.
        self._suggestion_pages: OrderedDict[SuggestionKey, tuple[float, dict]] = OrderedDict()
        self._suggestion_requests: dict[SuggestionKey, SuggestionRequest] = {}
        self._closed = False

    async def close(self) -> None:
        self._closed = True
        tasks = [pending.task for pending in self._suggestion_requests.values()]
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        self._suggestion_requests.clear()
        self._suggestion_pages.clear()

    async def request(
        self,
        resource: str,
        params: dict,
        token: str = "",
        *,
        method: str = "GET",
        body: dict | None = None,
        account_required: bool = False,
        client: httpx.AsyncClient | None = None,
    ) -> dict:
        if len(token) > 4096 or any(char.isspace() for char in token):
            raise HTTPException(400, "Invalid YouTube access token")
        if account_required and not token:
            raise HTTPException(401, "Connect your YouTube account to use this feature")
        if not token and not self.settings.youtube_api_key:
            raise HTTPException(
                503, "Configure a YouTube Data API key or connect your YouTube account to browse"
            )
        params = {key: value for key, value in params.items() if value is not None}
        headers = {}
        if token:
            headers["Authorization"] = f"Bearer {token}"
        else:
            params["key"] = self.settings.youtube_api_key
        try:
            if client is not None:
                response = await client.request(
                    method,
                    f"https://www.googleapis.com/youtube/v3/{resource}",
                    params=params,
                    headers=headers,
                    json=body,
                )
            else:
                async with httpx.AsyncClient(timeout=30, trust_env=False, follow_redirects=False) as session:
                    response = await session.request(
                        method, f"https://www.googleapis.com/youtube/v3/{resource}",
                        params=params, headers=headers, json=body,
                    )
        except httpx.HTTPError as exc:
            raise HTTPException(502, "YouTube is temporarily unreachable") from exc
        success = {200, 201} if method == "POST" else {200, 204} if method == "DELETE" else {200}
        if response.status_code not in success:
            reasons = []
            try:
                reasons = [
                    error.get("reason") for error in response.json().get("error", {}).get("errors", [])
                ]
            except (ValueError, AttributeError, TypeError):
                pass
            if response.status_code == 401:
                raise HTTPException(401, "YouTube authorization expired; reconnect your account")
            if any(
                reason in {"quotaExceeded", "dailyLimitExceeded", "rateLimitExceeded"} for reason in reasons
            ):
                raise HTTPException(429, "YouTube API quota is exhausted or rate limited; try again later")
            if "commentsDisabled" in reasons:
                raise HTTPException(403, "Comments are disabled for this video")
            if "subscriptionDuplicate" in reasons:
                raise HTTPException(409, "You are already subscribed to this channel")
            if "subscriptionForbidden" in reasons:
                raise HTTPException(403, "YouTube could not change this subscription. "
                                    "Check your account or try again later.")
            if response.status_code == 403:
                raise HTTPException(
                    403, "YouTube denied access; check account permissions and API configuration"
                )
            if response.status_code == 404:
                raise HTTPException(404, "YouTube resource is unavailable")
            raise HTTPException(502, "YouTube could not complete this request")
        if response.status_code == 204:
            return {}
        try:
            result = response.json()
        except ValueError as exc:
            raise HTTPException(502, "YouTube returned an invalid response") from exc
        if not isinstance(result, dict):
            raise HTTPException(502, "YouTube returned an invalid response")
        return result

    async def videos(self, ids: list[str], token: str = "", *,
                     client: httpx.AsyncClient | None = None) -> list[dict]:
        if not ids:
            return []
        unique_ids = list(dict.fromkeys(ids))
        tasks = [asyncio.create_task(
                self.request(
                    "videos",
                    {
                        "part": "snippet,contentDetails,statistics",
                        "id": ",".join(unique_ids[index : index + 50]),
                    },
                    token,
                    client=client,
                )) for index in range(0, len(unique_ids), 50)]
        try:
            results = await asyncio.gather(*tasks)
        except BaseException:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            raise
        indexed = {item["id"]: video_dto(item) for result in results for item in result.get("items", [])}
        return [indexed[video_id] for video_id in ids if video_id in indexed]

    async def feed(self, source: str, token: str, page_token: str | None) -> dict:
        if source == "popular":
            result = await self.request(
                "videos",
                {
                    "part": "snippet,contentDetails,statistics",
                    "chart": "mostPopular",
                    "regionCode": self.settings.youtube_region,
                    "maxResults": 25,
                    "pageToken": page_token,
                },
                token,
            )
            return {
                "items": [video_dto(item) for item in result.get("items", [])],
                "next_page_token": result.get("nextPageToken"),
                "source": "popular",
                "notice": "Popular videos. YouTube's personalized Home feed has no public API.",
            }
        # One connection pool per page avoids a new TLS connection for each
        # followed channel. Smaller pages bound latency and initial quota use;
        # the provider token still walks the entire subscription collection.
        try:
            async with asyncio.timeout(25):
                async with httpx.AsyncClient(timeout=15, trust_env=False, follow_redirects=False) as client:
                    return await self._subscription_feed(token, page_token, client)
        except TimeoutError as exc:
            raise HTTPException(502, "Subscriptions are taking too long to load. Try again.") from exc

    async def _subscription_feed(self, token: str, page_token: str | None,
                                 client: httpx.AsyncClient) -> dict:
        subscriptions = await self.request(
            "subscriptions",
            {"part": "snippet", "mine": "true", "order": "unread", "maxResults": 20,
             "pageToken": page_token},
            token,
            account_required=True,
            client=client,
        )
        ids = list(dict.fromkeys(
            channel_id for item in subscriptions.get("items", [])
            if isinstance(item, dict)
            and isinstance(channel_id := item.get("snippet", {}).get("resourceId", {}).get("channelId"), str)
            and channel_id
        ))
        if not ids:
            return {"items": [], "source": "subscriptions",
                    "next_page_token": subscriptions.get("nextPageToken")}
        channels = await self.request("channels", {
            "part": "contentDetails", "id": ",".join(ids), "maxResults": 50,
        }, token, client=client)
        playlists = list(dict.fromkeys(
            item.get("contentDetails", {}).get("relatedPlaylists", {}).get("uploads")
            for item in channels.get("items", [])
        ))
        semaphore = asyncio.Semaphore(4)
        inaccessible: list[HTTPException] = []

        async def uploads(playlist_id: str) -> list[str]:
            async with semaphore:
                try:
                    result = await self.request(
                        "playlistItems",
                        {"part": "contentDetails", "playlistId": playlist_id, "maxResults": 5},
                        token, client=client,
                    )
                except HTTPException as exc:
                    # A removed/private channel's uploads must not erase every
                    # other channel. Account expiration and quota errors remain
                    # visible so they can be recovered rather than hidden.
                    if exc.status_code in (403, 404):
                        inaccessible.append(exc)
                        return []
                    raise
            return [video_id for item in result.get("items", [])
                    if isinstance(video_id := item.get("contentDetails", {}).get("videoId"), str)
                    and video_id]

        tasks = [asyncio.create_task(uploads(playlist_id)) for playlist_id in playlists if playlist_id]
        try:
            groups = await asyncio.gather(*tasks)
        except BaseException:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            raise
        if tasks and len(inaccessible) == len(tasks):
            denied = next((exc for exc in inaccessible if exc.status_code == 403), None)
            if denied is not None:
                raise denied
        video_ids = list(dict.fromkeys(video_id for group in groups for video_id in group))
        videos = await self.videos(video_ids, token, client=client)
        videos.sort(key=lambda video: video.get("published_at") or "", reverse=True)
        return {
            "items": videos,
            "source": "subscriptions",
            "next_page_token": subscriptions.get("nextPageToken"),
            "notice": "Recent uploads from subscribed channels, not YouTube's personalized Home feed.",
        }

    async def search(self, query: str, token: str, page_token: str | None) -> dict:
        result = await self.request(
            "search",
            {"part": "snippet", "q": query, "type": "video", "maxResults": 25, "pageToken": page_token},
            token,
        )
        ids = [item["id"]["videoId"] for item in result.get("items", []) if item.get("id", {}).get("videoId")]
        return {"items": await self.videos(ids, token), "next_page_token": result.get("nextPageToken")}

    async def _channel(self, channel_id: str, token: str, client: httpx.AsyncClient) -> dict:
        result = await self.request("channels", {
            "part": "snippet,statistics,contentDetails,brandingSettings", "id": channel_id,
        }, token, client=client)
        item = next((item for item in result.get("items", [])
                     if isinstance(item, dict) and item.get("id") == channel_id), None)
        if item is None:
            raise HTTPException(404, "This channel is unavailable")
        return item

    @staticmethod
    def channel_dto(item: dict) -> dict:
        snippet, stats = item.get("snippet", {}), item.get("statistics", {})
        return {
            "id": item["id"], "title": snippet.get("title", ""),
            "description": snippet.get("description", ""),
            "thumbnail_url": thumbnail(snippet), "custom_url": snippet.get("customUrl"),
            "banner_url": item.get("brandingSettings", {}).get("image", {}).get("bannerExternalUrl"),
            "subscriber_count": (None if stats.get("hiddenSubscriberCount")
                                 else optional_count(stats.get("subscriberCount"))),
            "video_count": optional_count(stats.get("videoCount")),
        }

    async def channel(self, channel_id: str, token: str) -> dict:
        require_channel_id(channel_id)
        try:
            async with asyncio.timeout(20):
                async with httpx.AsyncClient(timeout=10, trust_env=False, follow_redirects=False) as client:
                    return self.channel_dto(await self._channel(channel_id, token, client))
        except TimeoutError as exc:
            raise HTTPException(502, "This channel is taking too long to load. Try again.") from exc

    async def channel_videos(self, channel_id: str, token: str, page_token: str | None,
                             order: str = "recent") -> dict:
        require_channel_id(channel_id)
        if order not in ("recent", "popular"):
            raise HTTPException(422, "Invalid channel video order")
        provider_page = page_token
        search_recent = bool(page_token and page_token.startswith(CHANNEL_DATE_TOKEN_PREFIX))
        if search_recent:
            parts = page_token.split(":", 2)
            if len(parts) != 3 or parts[1] != channel_id or order != "recent":
                raise HTTPException(422, "This channel page belongs to a different channel or sort order")
            provider_page = parts[2]
        if provider_page is not None and channel_page_token(provider_page) is None:
            raise HTTPException(422, "Invalid channel page token")
        try:
            async with asyncio.timeout(20):
                async with httpx.AsyncClient(timeout=10, trust_env=False, follow_redirects=False) as client:
                    channel = await self._channel(channel_id, token, client)
                    result = None
                    if order == "recent" and not search_recent:
                        uploads = channel.get("contentDetails", {}).get("relatedPlaylists", {}).get("uploads")
                        if not uploads:
                            return {"items": [], "next_page_token": None}
                        try:
                            result = await self.request("playlistItems", {
                                "part": "contentDetails", "playlistId": uploads,
                                "maxResults": 25, "pageToken": provider_page,
                            }, token, client=client)
                        except HTTPException as exc:
                            # Topic/artist channels can expose an unavailable uploads
                            # playlist. Never replay a playlist continuation in search.
                            if exc.status_code != 404 or provider_page is not None:
                                raise
                            search_recent = True
                    if order == "popular" or search_recent:
                        # The official search endpoint ranks actual channel videos by
                        # views and limits channel searches to 500 results in total.
                        result = await self.request("search", {
                            "part": "snippet", "channelId": channel_id, "type": "video",
                            "order": "date" if search_recent else "viewCount",
                            "maxResults": 25, "pageToken": provider_page,
                        }, token, client=client)
                        candidates = [item.get("id", {}).get("videoId")
                                      for item in result.get("items", []) if isinstance(item, dict)
                                      and isinstance(item.get("id"), dict)]
                    else:
                        candidates = [item.get("contentDetails", {}).get("videoId")
                                      for item in result.get("items", []) if isinstance(item, dict)]
                    ids = list(dict.fromkeys(value for value in candidates
                                             if isinstance(value, str) and VIDEO_ID.fullmatch(value)))
                    items = []
                    if ids:
                        details = await self.request("videos", {
                            "part": "snippet,contentDetails,statistics", "id": ",".join(ids),
                        }, token, client=client)
                        indexed = {item["id"]: video_dto(item) for item in details.get("items", [])
                                   if isinstance(item, dict) and item.get("id") in ids
                                   and item.get("snippet", {}).get("channelId") == channel_id
                                   and not explicitly_short(item)}
                        items = [indexed[identifier] for identifier in ids if identifier in indexed]
                        avatar = thumbnail(channel.get("snippet", {}))
                        for item in items:
                            item["channel_thumbnail_url"] = avatar
                    next_page = channel_page_token(result.get("nextPageToken"), previous=provider_page)
                    if search_recent and next_page:
                        next_page = f"{CHANNEL_DATE_TOKEN_PREFIX}{channel_id}:{next_page}"
                    return {"items": items, "next_page_token": next_page}
        except TimeoutError as exc:
            raise HTTPException(502, "Channel videos are taking too long to load. Try again.") from exc

    async def _subscription_id(self, channel_id: str, token: str,
                               client: httpx.AsyncClient) -> str | None:
        # Resolve under this exact caller credential on every write. Never trust
        # a subscription identifier retained by the UI across account changes.
        result = await self.request("subscriptions", {
            "part": "id,snippet", "mine": "true", "forChannelId": channel_id, "maxResults": 1,
        }, token, account_required=True, client=client)
        items = result.get("items")
        if not isinstance(items, list):
            raise HTTPException(502, "YouTube returned an invalid subscription response")
        if not items:
            return None
        item = items[0]
        if (not isinstance(item, dict) or not isinstance(item.get("id"), str) or not item["id"]
                or item.get("snippet", {}).get("resourceId", {}).get("channelId") != channel_id):
            raise HTTPException(502, "YouTube returned an invalid subscription response")
        return item["id"]

    async def channel_subscription(self, channel_id: str, token: str,
                                   subscribed: bool | None = None) -> dict:
        require_channel_id(channel_id)
        if not token:
            raise HTTPException(401, "Connect your YouTube account to manage subscriptions")
        try:
            async with asyncio.timeout(20):
                async with httpx.AsyncClient(timeout=10, trust_env=False, follow_redirects=False) as client:
                    identifier = await self._subscription_id(channel_id, token, client)
                    if subscribed is True and identifier is None:
                        try:
                            created = await self.request("subscriptions", {"part": "snippet"}, token,
                                method="POST", account_required=True, client=client, body={
                                    "snippet": {"resourceId": {
                                        "kind": "youtube#channel", "channelId": channel_id}},
                                })
                            if not isinstance(created.get("id"), str) or not created["id"]:
                                raise HTTPException(502, "YouTube returned an invalid subscription response")
                            identifier = created["id"]
                        except HTTPException as exc:
                            if exc.status_code != 409:
                                raise
                            # A concurrent subscribe may win between the read and
                            # insert. Confirm the resulting state before success.
                            identifier = await self._subscription_id(channel_id, token, client)
                            if identifier is None:
                                raise exc
                    elif subscribed is False and identifier is not None:
                        try:
                            await self.request("subscriptions", {"id": identifier}, token,
                                               method="DELETE", account_required=True, client=client)
                        except HTTPException as exc:
                            if exc.status_code != 404:
                                raise
                            # Another client may already have deleted this exact
                            # subscription. Verify it is absent before reporting it.
                            if await self._subscription_id(channel_id, token, client) is not None:
                                raise exc
                        identifier = None
                    return {"channel_id": channel_id, "subscribed": identifier is not None}
        except TimeoutError as exc:
            raise HTTPException(502, "This subscription is taking too long to update. "
                                "Check its status before retrying.") from exc

    async def suggestions(self, video_id: str, token: str, page_token: str | None = None) -> dict:
        if not VIDEO_ID.fullmatch(video_id):
            raise HTTPException(422, "Invalid YouTube video ID")
        if page_token is not None and (not page_token or len(page_token) > MAX_SUGGESTION_PAGE_TOKEN
                                       or not all(33 <= ord(char) <= 126 for char in page_token)):
            raise HTTPException(422, "Invalid suggestions page token")
        provider_page, cursor_digest = None, None
        if page_token is not None:
            parts = page_token.split(".", 2)
            if (len(parts) != 3 or parts[0] != SUGGESTION_CURSOR_VERSION
                    or not re.fullmatch(r"[a-f0-9]{32}", parts[1]) or not 0 < len(parts[2]) <= 1024):
                raise HTTPException(410, "Suggestions changed. Reopen this video to load a fresh list.")
            _, cursor_digest, provider_page = parts
        if len(token) > 4096 or any(char.isspace() for char in token):
            raise HTTPException(400, "Invalid YouTube access token")
        if self._closed:
            raise HTTPException(503, "Suggestions are temporarily unavailable. Try again.")
        key = (hashlib.sha256(token.encode()).hexdigest(), video_id, page_token)
        now = time.monotonic()
        for expired in [key for key, (created, _) in self._suggestion_pages.items()
                        if now - created >= SUGGESTION_CACHE_SECONDS]:
            self._suggestion_pages.pop(expired)
        cached = self._suggestion_pages.get(key)
        if cached is not None:
            self._suggestion_pages.move_to_end(key)
            return cached[1]
        pending = self._suggestion_requests.get(key)
        if pending is None:
            if len(self._suggestion_requests) >= MAX_SUGGESTION_REQUESTS:
                raise HTTPException(503, "Suggestions are busy. Try again shortly.")
            pending = SuggestionRequest(asyncio.create_task(
                self._load_suggestions(key, video_id, token, provider_page, cursor_digest)))
            self._suggestion_requests[key] = pending
        pending.waiters += 1
        try:
            # A disappearing watch view must not cancel another caller's feed.
            return await asyncio.shield(pending.task)
        finally:
            pending.waiters -= 1
            if not pending.waiters:
                if self._suggestion_requests.get(key) is pending:
                    self._suggestion_requests.pop(key)
                if not pending.task.done():
                    pending.task.cancel()
                await asyncio.gather(pending.task, return_exceptions=True)

    async def _load_suggestions(
        self, key: SuggestionKey, video_id: str, token: str,
        provider_page: str | None, cursor_digest: str | None,
    ) -> dict:
        try:
            async with asyncio.timeout(20):
                async with httpx.AsyncClient(timeout=10, trust_env=False, follow_redirects=False) as client:
                    raw_seed = await self.request("videos", {
                        "part": "snippet,contentDetails,statistics", "id": video_id,
                    }, token, client=client)
                    seed_rows = raw_seed.get("items", [])
                    if not isinstance(seed_rows, list):
                        raise HTTPException(502, "YouTube returned invalid video metadata. Try again.")
                    seeds = [item for item in seed_rows
                             if isinstance(item, dict) and item.get("id") == video_id]
                    if not seeds:
                        raise HTTPException(404, "This video's suggestions are unavailable")
                    seed = seeds[0]
                    snippet = seed.get("snippet", {})
                    if not isinstance(snippet, dict) or not isinstance(snippet.get("title"), str):
                        raise HTTPException(502, "YouTube returned invalid video metadata. Try again.")
                    query = suggestion_query(snippet.get("title", ""), snippet.get("channelTitle", ""))
                    identity = video_id + "\0" + query + "\0" + token
                    digest = hashlib.sha256(identity.encode()).hexdigest()[:32]
                    if cursor_digest is not None and cursor_digest != digest:
                        raise HTTPException(410, "Suggestions changed. Reopen this video for a fresh list.")
                    if not query:
                        page = {"items": [], "next_page_token": None, "source": "related_search",
                                "personalized": False, "notice": "No clear topic to match for this video."}
                        self._suggestion_pages[key] = (time.monotonic(), page)
                        while len(self._suggestion_pages) > SUGGESTION_CACHE_PAGES:
                            self._suggestion_pages.popitem(last=False)
                        return page
                    # relatedToVideoId was removed from Data API in August 2023.
                    # A single topic search provides real, non-personalized
                    # alternatives without TV cookies, AI, or extra searches.
                    result = await self.request("search", {
                        "part": "snippet", "type": "video", "q": query, "order": "relevance",
                        "maxResults": 15, "regionCode": self.settings.youtube_region,
                        "pageToken": provider_page,
                    }, token, client=client)
                    ids = []
                    seen = {video_id}
                    search_rows = result.get("items", [])
                    if not isinstance(search_rows, list):
                        raise HTTPException(502, "YouTube returned invalid search results. Try again.")
                    for item in search_rows[:15]:
                        identifier = item.get("id", {}) if isinstance(item, dict) else {}
                        candidate = identifier.get("videoId") if isinstance(identifier, dict) else None
                        if (isinstance(candidate, str) and VIDEO_ID.fullmatch(candidate)
                                and candidate not in seen):
                            seen.add(candidate)
                            ids.append(candidate)
                    items = []
                    if ids:
                        details = await self.request("videos", {
                            "part": "snippet,contentDetails,statistics", "id": ",".join(ids),
                        }, token, client=client)
                        detail_rows = details.get("items", [])
                        if not isinstance(detail_rows, list):
                            raise HTTPException(502, "YouTube returned invalid video metadata. Try again.")
                        indexed = {item["id"]: item for item in detail_rows
                                   if isinstance(item, dict) and isinstance(item.get("id"), str)
                                   and item.get("id") in seen
                                   and item.get("id") != video_id and not explicitly_short(item)}
                        candidates = [(suggestion_score(seed, indexed[identifier]), indexed[identifier])
                                      for identifier in ids if identifier in indexed]
                        # Stable sort retains provider ordering when evidence is equal.
                        candidates.sort(key=lambda pair: pair[0], reverse=True)
                        items = [video_dto(item) for score, item in candidates if score > 0]
                    next_token = result.get("nextPageToken")
                    if (not isinstance(next_token, str) or not next_token or len(next_token) > 1024
                            or not all(33 <= ord(char) <= 126 for char in next_token)
                            or next_token == provider_page):
                        next_token = None
                    else:
                        next_token = f"{SUGGESTION_CURSOR_VERSION}.{digest}.{next_token}"
                    page = {"items": items, "next_page_token": next_token, "source": "related_search",
                            "personalized": False,
                            "notice": "Search results with matching video topics, ranked by title relevance."}
        except TimeoutError as exc:
            raise HTTPException(502, "Suggestions are taking too long to load. Try again.") from exc
        self._suggestion_pages[key] = (time.monotonic(), page)
        while len(self._suggestion_pages) > SUGGESTION_CACHE_PAGES:
            self._suggestion_pages.popitem(last=False)
        return page

    async def comments(self, video_id: str, token: str, page_token: str | None,
                       order: str = "relevance") -> dict:
        if not VIDEO_ID.fullmatch(video_id):
            raise HTTPException(422, "Invalid YouTube video ID")
        if order not in ("relevance", "time"):
            raise HTTPException(422, "Invalid comment order")
        if page_token is not None and (
            not page_token or len(page_token) > MAX_COMMENT_PAGE_TOKEN
            or not all(33 <= ord(char) <= 126 for char in page_token)
        ):
            raise HTTPException(422, "Invalid comments page token")
        if not self.settings.youtube_api_key and not token:
            raise HTTPException(503, {
                "code": "youtube_public_key_unavailable", "message": "Sign in to load comments.",
            })
        # Published comments do not require viewer authorization. Prefer the
        # configured public API key so a stale optional sign-in cannot hide
        # them; keyless backends still support the caller's existing OAuth.
        credential = "" if self.settings.youtube_api_key else token
        try:
            async with asyncio.timeout(15):
                async with httpx.AsyncClient(timeout=10, trust_env=False, follow_redirects=False) as client:
                    result = await self.request(
                        "commentThreads",
                        {"part": "snippet", "videoId": video_id, "maxResults": 50,
                         "textFormat": "plainText", "pageToken": page_token, "order": order},
                        credential, client=client,
                    )
        except TimeoutError as exc:
            raise HTTPException(502, "Comments are taking too long to load. Try again.") from exc
        items = []
        seen = set()
        rows = result.get("items", [])
        if not isinstance(rows, list):
            raise HTTPException(502, "YouTube returned an invalid comments response")
        for item in rows:
            if not isinstance(item, dict):
                continue
            thread = item.get("snippet")
            comment = thread.get("topLevelComment") if isinstance(thread, dict) else None
            if not isinstance(comment, dict):
                continue
            snippet = comment.get("snippet", {})
            if not isinstance(snippet, dict):
                continue
            identifier = comment.get("id") or item.get("id")
            text = snippet.get("textDisplay")
            if (not isinstance(identifier, str) or not identifier or identifier in seen
                    or not isinstance(text, str) or not text.strip()):
                continue
            seen.add(identifier)
            author, published, avatar = (snippet.get("authorDisplayName"), snippet.get("publishedAt"),
                                         snippet.get("authorProfileImageUrl"))
            items.append(
                {
                    "id": identifier,
                    "author": author if isinstance(author, str) else "",
                    "text": text,
                    "published_at": published if isinstance(published, str) else None,
                    "like_count": optional_count(snippet.get("likeCount")) or 0,
                    "author_thumbnail_url": avatar if isinstance(avatar, str) else None,
                }
            )
        next_token = result.get("nextPageToken")
        if (not isinstance(next_token, str) or not next_token or len(next_token) > MAX_COMMENT_PAGE_TOKEN
                or not all(33 <= ord(char) <= 126 for char in next_token) or next_token == page_token):
            next_token = None
        return {"items": items, "next_page_token": next_token}

    async def playlists(self, token: str, page_token: str | None) -> dict:
        result = await self.request(
            "playlists",
            {"part": "snippet,contentDetails", "mine": "true", "maxResults": 50, "pageToken": page_token},
            token,
            account_required=True,
        )
        return {
            "items": [
                {
                    "id": item["id"],
                    "title": item.get("snippet", {}).get("title", ""),
                    "description": item.get("snippet", {}).get("description", ""),
                    "thumbnail_url": thumbnail(item.get("snippet", {})),
                    "item_count": item.get("contentDetails", {}).get("itemCount", 0),
                }
                for item in result.get("items", [])
            ],
            "next_page_token": result.get("nextPageToken"),
        }

    async def playlist_items(self, playlist_id: str, token: str, page_token: str | None) -> dict:
        result = await self.request(
            "playlistItems",
            {"part": "contentDetails", "playlistId": playlist_id, "maxResults": 50, "pageToken": page_token},
            token,
            account_required=True,
        )
        ids = [item["contentDetails"]["videoId"] for item in result.get("items", [])]
        return {"items": await self.videos(ids, token), "next_page_token": result.get("nextPageToken")}

    async def save_to_playlist(self, playlist_id: str, video_id: str, token: str) -> dict:
        result = await self.request(
            "playlistItems",
            {"part": "snippet"},
            token,
            method="POST",
            account_required=True,
            body={
                "snippet": {
                    "playlistId": playlist_id,
                    "resourceId": {"kind": "youtube#video", "videoId": video_id},
                }
            },
        )
        return {"id": result["id"], "video_id": video_id, "playlist_id": playlist_id}
