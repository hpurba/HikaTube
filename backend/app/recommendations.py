"""Read-only HikaTube recommendations, separate from YouTube's Home algorithm."""
from __future__ import annotations

import asyncio
import hashlib
import re
import secrets
import time
from collections import OrderedDict
from dataclasses import dataclass
from itertools import zip_longest

import httpx
from fastapi import HTTPException

from .db import Database
from .security import VIDEO_ID
from .youtube import CHANNEL_ID, YouTube, explicitly_short, suggestion_query, video_dto

SNAPSHOT_SECONDS = 600
TOPIC_SECONDS = 3600
MAX_SNAPSHOTS = 16
MAX_TOPICS = 32
MAX_BUILDS = 4
PAGE_SIZE = 20
BUILD_SECONDS = 20
SOURCE_SECONDS = 17
CURSOR = re.compile(r"([A-Za-z0-9_-]{32}):([0-9]{1,3})")
REFRESH = "These recommendations have expired. Refresh For you."


@dataclass
class Group:
    basis: str
    items: list[dict]
    errors: list[int]


@dataclass
class Snapshot:
    identifier: str
    account: str
    activity: str
    expires: float
    items: list[dict]
    basis: list[str]
    partial: bool
    notice: str
    empty_reason: str | None


@dataclass
class Pending:
    task: asyncio.Task
    waiters: int = 0


@dataclass
class AccountLease:
    valid: bool = True

    def require_valid(self):
        if not self.valid:
            raise HTTPException(401, "YouTube authorization expired; reconnect your account")


async def shared(pending: Pending, collection: dict, key):
    pending.waiters += 1
    try:
        return await asyncio.shield(pending.task)
    finally:
        pending.waiters -= 1
        if not pending.waiters:
            if collection.get(key) is pending:
                collection.pop(key, None)
            if not pending.task.done():
                pending.task.cancel()
            await asyncio.gather(pending.task, return_exceptions=True)


async def together(tasks: list[asyncio.Task]) -> list:
    try:
        return await asyncio.gather(*tasks)
    except BaseException:
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        raise


def watch_activity(db: Database) -> tuple[list[str], set[str], str]:
    # Existing playback observations only: queue membership, previewing, media
    # preparation, and overview generation do not create recommendation seeds.
    rows = sorted((row for row in db.activity()
                   if row.get("first_started_at") and VIDEO_ID.fullmatch(row.get("video_id", ""))),
                  key=lambda row: (row["first_started_at"], row["video_id"]), reverse=True)
    watched = list(dict.fromkeys(row["video_id"] for row in rows))
    # Generic titles need no provider lookup and must not displace an older
    # useful topic. Keep their IDs in watched exclusion, with at most two
    # searchable seeds and no extra requests to fill weak provider results.
    seeds = list(dict.fromkeys(row["video_id"] for row in rows
                              if suggestion_query(row.get("title", ""), "")))[:2]
    fingerprint = hashlib.sha256("\n".join([*watched, "", *seeds]).encode()).hexdigest()
    return seeds, set(watched), fingerprint


def interleave(groups: list[Group], watched: set[str]) -> tuple[list[dict], list[str]]:
    seen, counts, items, basis = set(watched), {}, [], []
    for batch in zip_longest(*(group.items for group in groups)):
        for group, item in zip(groups, batch, strict=True):
            if not isinstance(item, dict):
                continue
            identifier = item.get("id")
            if (not isinstance(identifier, str) or not VIDEO_ID.fullmatch(identifier)
                    or identifier in seen
                    or explicitly_short({"snippet": {"title": item.get("title", "")}})):
                continue
            channel = item.get("channel_id") or item.get("channel") or identifier
            if counts.get(channel, 0) >= 3:
                continue
            seen.add(identifier)
            counts[channel] = counts.get(channel, 0) + 1
            items.append(item)
            if group.basis not in basis:
                basis.append(group.basis)
            if len(items) == 100:
                return items, basis
    return items, basis


class Recommendations:
    def __init__(self, db: Database, youtube: YouTube):
        self.db, self.youtube = db, youtube
        self.snapshots: OrderedDict[str, Snapshot] = OrderedDict()
        self.topics: OrderedDict[tuple[str, str], tuple[float, list[dict]]] = OrderedDict()
        self.builds: dict[tuple[str, str], Pending] = {}
        self.topic_builds: dict[tuple[str, str], Pending] = {}
        # Shared only while builds are active; a known 401 prevents sibling
        # requests for the same credential from publishing late results.
        self.accounts: dict[str, AccountLease] = {}
        self.build_slots = asyncio.Semaphore(2)

    async def close(self):
        tasks = [pending.task for pending in [*self.builds.values(), *self.topic_builds.values()]]
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        self.builds.clear()
        self.topic_builds.clear()
        self.snapshots.clear()
        self.topics.clear()
        self.accounts.clear()

    def prune(self):
        now = time.monotonic()
        for key in [key for key, value in self.snapshots.items() if value.expires <= now]:
            self.snapshots.pop(key, None)
        for key in [key for key, value in self.topics.items() if value[0] <= now]:
            self.topics.pop(key, None)

    def invalidate(self, account: str):
        for key in [key for key, value in self.snapshots.items() if value.account == account]:
            self.snapshots.pop(key, None)
        for key in [key for key in self.topics if key[0] == account]:
            self.topics.pop(key, None)

    def page(self, snapshot: Snapshot, offset: int, watched: set[str]) -> dict:
        end = offset + PAGE_SIZE
        return {
            "items": [dict(item) for item in snapshot.items[offset:end] if item["id"] not in watched],
            "next_page_token": f"{snapshot.identifier}:{end}" if end < len(snapshot.items) else None,
            "source": "hikatube_recommendations", "personalized": True,
            "basis": list(snapshot.basis), "partial": snapshot.partial,
            "notice": snapshot.notice, "empty_reason": snapshot.empty_reason,
        }

    async def feed(self, token: str = "", page_token: str | None = None) -> dict:
        if len(token) > 4096 or any(not 33 <= ord(char) <= 126 for char in token):
            raise HTTPException(400, "Invalid YouTube access token")
        account = hashlib.sha256(token.encode()).hexdigest()
        seeds, watched, activity = watch_activity(self.db)
        self.prune()
        if page_token is not None:
            match = CURSOR.fullmatch(page_token)
            if match is None:
                raise HTTPException(410, REFRESH)
            snapshot = self.snapshots.get(match[1])
            offset = int(match[2])
            if (snapshot is None or snapshot.account != account or not offset
                    or offset % PAGE_SIZE or offset >= len(snapshot.items)):
                raise HTTPException(410, REFRESH)
            self.snapshots.move_to_end(snapshot.identifier)
            return self.page(snapshot, offset, watched)
        for snapshot in reversed(self.snapshots.values()):
            if snapshot.account == account and snapshot.activity == activity:
                self.snapshots.move_to_end(snapshot.identifier)
                return self.page(snapshot, 0, watched)
        key = (account, activity)
        pending = self.builds.get(key)
        if pending is None:
            if len(self.builds) >= MAX_BUILDS:
                raise HTTPException(429, "Recommendations are busy. Try again shortly.")
            lease = self.accounts.setdefault(account, AccountLease())
            pending = Pending(asyncio.create_task(
                self._build(account, activity, seeds, watched, token, lease)))
            self.builds[key] = pending
        lease = self.accounts[account]
        try:
            snapshot = await shared(pending, self.builds, key)
            lease.require_valid()
        finally:
            if not any(key[0] == account for key in self.builds):
                self.accounts.pop(account, None)
        return self.page(snapshot, 0, watch_activity(self.db)[1])

    async def _topic(self, account: str, seed: str, token: str, lease: AccountLease) -> Group:
        lease.require_valid()
        key = (account, seed)
        self.prune()
        if key in self.topics:
            self.topics.move_to_end(key)
            return Group("watch_activity", self.topics[key][1], [])

        async def fetch():
            result = await self.youtube.suggestions(seed, token)
            lease.require_valid()
            items = result["items"][:15]
            self.topics[key] = (time.monotonic() + TOPIC_SECONDS, items)
            while len(self.topics) > MAX_TOPICS:
                self.topics.popitem(last=False)
            return items

        pending = self.topic_builds.get(key)
        if pending is None:
            if len(self.topic_builds) >= MAX_TOPICS:
                raise HTTPException(429, "Recommendations are busy. Try again shortly.")
            pending = Pending(asyncio.create_task(fetch()))
            self.topic_builds[key] = pending
        return Group("watch_activity", await shared(pending, self.topic_builds, key), [])

    async def _subscriptions(self, token: str) -> Group:
        errors: list[int] = []
        async with httpx.AsyncClient(timeout=10, trust_env=False, follow_redirects=False) as client:
            subscriptions = await self.youtube.request("subscriptions", {
                "part": "snippet", "mine": "true", "order": "unread", "maxResults": 25,
            }, token, account_required=True, client=client)
            channels = list(dict.fromkeys(
                identifier for item in subscriptions.get("items", [])[:25]
                if isinstance(identifier := item.get("snippet", {}).get("resourceId", {}).get("channelId"),
                              str) and CHANNEL_ID.fullmatch(identifier)))
            if not channels:
                return Group("subscriptions", [], [])
            details = await self.youtube.request("channels", {
                "part": "contentDetails", "id": ",".join(channels), "maxResults": 25,
            }, token, client=client)
            playlists = {item["id"]: item.get("contentDetails", {}).get("relatedPlaylists", {}).get("uploads")
                         for item in details.get("items", []) if item.get("id") in channels}
            slots = asyncio.Semaphore(4)

            async def uploads(channel: str, playlist: str) -> list[tuple[str, str]]:
                async with slots:
                    try:
                        result = await self.youtube.request("playlistItems", {
                            "part": "contentDetails", "playlistId": playlist, "maxResults": 3,
                        }, token, client=client)
                    except HTTPException as exc:
                        if exc.status_code == 401:
                            raise
                        errors.append(exc.status_code)
                        return []
                return [(identifier, channel) for item in result.get("items", [])[:3]
                        if isinstance(identifier := item.get("contentDetails", {}).get("videoId"), str)
                        and VIDEO_ID.fullmatch(identifier)]

            groups = await together([asyncio.create_task(uploads(channel, playlist))
                                     for channel, playlist in playlists.items() if playlist])
            owners = dict(pair for group in groups for pair in group)
            identifiers = list(owners)
            items = []
            for start in range(0, len(identifiers), 50):
                subset = identifiers[start:start + 50]
                try:
                    hydrated = await self.youtube.request("videos", {
                        "part": "snippet,contentDetails,statistics", "id": ",".join(subset),
                    }, token, client=client)
                except HTTPException as exc:
                    if exc.status_code == 401:
                        raise
                    errors.append(exc.status_code)
                    continue
                items.extend(video_dto(item) for item in hydrated.get("items", [])
                             if item.get("id") in subset
                             and item.get("snippet", {}).get("channelId") == owners[item["id"]]
                             and not explicitly_short(item))
            items.sort(key=lambda item: item.get("published_at") or "", reverse=True)
            return Group("subscriptions", items, errors)

    async def _build(self, account: str, activity: str, seeds: list[str], watched: set[str], token: str,
                     lease: AccountLease):
        async def capture(basis: str, operation) -> Group:
            try:
                async with asyncio.timeout(SOURCE_SECONDS):
                    return await operation
            except HTTPException as exc:
                if exc.status_code == 401:
                    lease.valid = False
                    self.invalidate(account)
                    raise
                return Group(basis, [], [exc.status_code])
            except TimeoutError:
                return Group(basis, [], [502])

        try:
            async with asyncio.timeout(BUILD_SECONDS):
                async with self.build_slots:
                    lease.require_valid()
                    tasks = [asyncio.create_task(capture("watch_activity",
                                                        self._topic(account, seed, token, lease)))
                             for seed in seeds]
                    if token:
                        tasks.append(asyncio.create_task(capture(
                            "subscriptions", self._subscriptions(token))))
                    groups = await together(tasks)
                    lease.require_valid()
                    items, basis = interleave(groups, watched)
                    errors = [error for group in groups for error in group.errors]
                    if not items and errors:
                        status = next((code for code in (403, 429, 503, 502) if code in errors), 502)
                        raise HTTPException(status, "Recommendations couldn't load. "
                                                    "Try again or check sign-in.")
                    notice = "HikaTube recommendations, separate from YouTube Home."
                    if basis == ["watch_activity"]:
                        notice += " Based on recent playback in your HikaTube Mac library."
                    elif basis == ["subscriptions"]:
                        notice += " Based on your YouTube subscriptions."
                    elif basis:
                        notice += " Based on recent playback in your HikaTube Mac library and subscriptions."
                    if errors:
                        notice += " Some recommendations couldn't load."
                    empty_reason = None
                    if not items:
                        empty_reason = "no_unwatched_results" if watched else (
                            "start_watching" if token else "connect_or_watch")
                    snapshot = Snapshot(secrets.token_urlsafe(24), account, activity,
                        time.monotonic() + SNAPSHOT_SECONDS, items, basis, bool(errors), notice, empty_reason)
                    self.snapshots[snapshot.identifier] = snapshot
                    while len(self.snapshots) > MAX_SNAPSHOTS:
                        self.snapshots.popitem(last=False)
                    return snapshot
        except HTTPException as exc:
            if exc.status_code == 401:
                lease.valid = False
                self.invalidate(account)
            raise
        except TimeoutError as exc:
            raise HTTPException(502, "Recommendations are taking too long. Try again.") from exc
