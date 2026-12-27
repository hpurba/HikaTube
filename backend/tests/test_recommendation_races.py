from __future__ import annotations

import asyncio

import pytest
from fastapi import HTTPException

from app import recommendations
from app.recommendations import Group, Recommendations


class Activity:
    def __init__(self, *ids):
        self.rows = [self.row(identifier, index) for index, identifier in enumerate(ids)]

    @staticmethod
    def row(identifier, index=0):
        return {"video_id": identifier, "title": "Ocean waves",
                "first_started_at": f"2026-11-07T01:00:{index:02d}+00:00"}

    def activity(self):
        return self.rows


def video(index):
    return {"id": f"v{index:010d}", "title": f"Video {index}", "channel_id": f"channel-{index}"}


async def until(predicate):
    async with asyncio.timeout(1):
        while not predicate():
            await asyncio.sleep(0)


async def test_shared_build_survives_one_canceled_client_without_repeating_search():
    entered, release = asyncio.Event(), asyncio.Event()
    calls = []

    class YouTube:
        async def suggestions(self, seed, token):
            calls.append((seed, token))
            entered.set()
            await release.wait()
            return {"items": [video(1)]}

    service = Recommendations(Activity("aaaaaaaaaaa"), YouTube())
    first = asyncio.create_task(service.feed())
    second = None
    try:
        await asyncio.wait_for(entered.wait(), 1)
        second = asyncio.create_task(service.feed())
        await until(lambda: next(iter(service.builds.values())).waiters == 2)
        first.cancel()
        with pytest.raises(asyncio.CancelledError):
            await first
        assert not second.done()
        release.set()
        page = await asyncio.wait_for(second, 1)
        assert page["items"] == [video(1)]
        assert calls == [("aaaaaaaaaaa", "")]
        assert not service.builds and not service.topic_builds
        assert not service.accounts
    finally:
        for task in (first, second):
            if task is not None and not task.done():
                task.cancel()
        await service.close()


async def test_last_canceled_client_cancels_all_nested_topic_requests():
    entered, stopped = set(), set()

    class YouTube:
        async def suggestions(self, seed, token):
            entered.add(seed)
            try:
                await asyncio.Event().wait()
            finally:
                stopped.add(seed)

    service = Recommendations(Activity("aaaaaaaaaaa", "bbbbbbbbbbb"), YouTube())
    request = asyncio.create_task(service.feed())
    try:
        await until(lambda: len(entered) == 2)
        request.cancel()
        with pytest.raises(asyncio.CancelledError):
            await request
        assert stopped == entered
        assert not service.builds and not service.topic_builds
        assert not service.snapshots and not service.topics
        assert not service.accounts
    finally:
        if not request.done():
            request.cancel()
        await service.close()


async def test_expired_account_is_fatal_and_cancels_topic_siblings(monkeypatch):
    entered, stopped = set(), set()

    class YouTube:
        async def suggestions(self, seed, token):
            entered.add(seed)
            try:
                await asyncio.Event().wait()
            finally:
                stopped.add(seed)

    service = Recommendations(Activity("aaaaaaaaaaa", "bbbbbbbbbbb"), YouTube())

    async def expired(_token):
        await until(lambda: len(entered) == 2)
        raise HTTPException(401, "Sign in again")

    monkeypatch.setattr(service, "_subscriptions", expired)
    try:
        with pytest.raises(HTTPException) as result:
            await asyncio.wait_for(service.feed("expired-account-token"), 1)
        assert result.value.status_code == 401
        assert stopped == entered
        assert not service.builds and not service.topic_builds
        assert not service.snapshots and not service.topics
        assert not service.accounts
    finally:
        await service.close()


async def test_cursor_requires_original_token_and_never_calls_provider_for_more_pages(monkeypatch):
    service = Recommendations(Activity(), object())
    calls = []

    async def subscriptions(token):
        calls.append(token)
        return Group("subscriptions", [video(index) for index in range(25)], [])

    monkeypatch.setattr(service, "_subscriptions", subscriptions)
    try:
        first = await service.feed("account-one-token")
        cursor = first["next_page_token"]
        assert cursor and len(first["items"]) == 20
        for other in ("account-two-token", "refreshed-account-one-token", ""):
            with pytest.raises(HTTPException) as result:
                await service.feed(other, cursor)
            assert result.value.status_code == 410
        second = await service.feed("account-one-token", cursor)
        assert second["items"] == [video(index) for index in range(20, 25)]
        assert second["next_page_token"] is None
        assert calls == ["account-one-token"]
    finally:
        await service.close()


async def test_account_401_prevents_concurrent_new_activity_build_from_repopulating_cache(monkeypatch):
    first_started, reject_first, topic_started, finish_topic = (asyncio.Event() for _ in range(4))
    activity = Activity()
    subscription_calls = 0

    class YouTube:
        async def suggestions(self, seed, token):
            topic_started.set()
            await finish_topic.wait()
            return {"items": [video(50)]}

    service = Recommendations(activity, YouTube())

    async def subscriptions(_token):
        nonlocal subscription_calls
        subscription_calls += 1
        if subscription_calls == 1:
            first_started.set()
            await reject_first.wait()
            raise HTTPException(401, "Sign in again")
        return Group("subscriptions", [video(1)], [])

    monkeypatch.setattr(service, "_subscriptions", subscriptions)
    first = asyncio.create_task(service.feed("same-account-token"))
    second = None
    try:
        await asyncio.wait_for(first_started.wait(), 1)
        activity.rows = [Activity.row("aaaaaaaaaaa")]
        second = asyncio.create_task(service.feed("same-account-token"))
        await asyncio.wait_for(topic_started.wait(), 1)
        reject_first.set()
        with pytest.raises(HTTPException) as result:
            await asyncio.wait_for(first, 1)
        assert result.value.status_code == 401
        finish_topic.set()
        with pytest.raises(HTTPException) as result:
            await asyncio.wait_for(second, 1)
        assert result.value.status_code == 401
        assert not service.snapshots and not service.topics
    finally:
        for task in (first, second):
            if task is not None and not task.done():
                task.cancel()
        await service.close()


async def test_account_401_blocks_completed_snapshot_waiting_to_return(monkeypatch):
    snapshot_ready, publish_first = asyncio.Event(), asyncio.Event()
    activity = Activity()
    subscription_calls = 0
    held = False

    class YouTube:
        async def suggestions(self, seed, token):
            return {"items": [video(50)]}

    service = Recommendations(activity, YouTube())
    original_shared = recommendations.shared

    async def hold_completed_response(pending, collection, key):
        nonlocal held
        result = await original_shared(pending, collection, key)
        if collection is service.builds and not held:
            held = True
            snapshot_ready.set()
            await publish_first.wait()
        return result

    async def subscriptions(_token):
        nonlocal subscription_calls
        subscription_calls += 1
        if subscription_calls > 1:
            raise HTTPException(401, "Sign in again")
        return Group("subscriptions", [video(1)], [])

    monkeypatch.setattr(recommendations, "shared", hold_completed_response)
    monkeypatch.setattr(service, "_subscriptions", subscriptions)
    first = asyncio.create_task(service.feed("same-account-token"))
    try:
        await asyncio.wait_for(snapshot_ready.wait(), 1)
        assert len(service.snapshots) == 1
        activity.rows = [Activity.row("aaaaaaaaaaa")]
        with pytest.raises(HTTPException) as result:
            await asyncio.wait_for(service.feed("same-account-token"), 1)
        assert result.value.status_code == 401
        publish_first.set()
        with pytest.raises(HTTPException) as result:
            await asyncio.wait_for(first, 1)
        assert result.value.status_code == 401
        assert not service.snapshots and not service.topics and not service.accounts
    finally:
        if not first.done():
            first.cancel()
        await service.close()
