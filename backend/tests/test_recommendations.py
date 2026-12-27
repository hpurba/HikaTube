from __future__ import annotations

import asyncio
from datetime import UTC, datetime
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from fastapi import HTTPException

from app.db import Database
from app.recommendations import Group, Recommendations, watch_activity
from app.youtube import YouTube


def video(index, *, channel=None, title=None):
    return {"id": f"v{index:010d}", "title": title or f"Video {index}",
            "channel": f"Channel {channel if channel is not None else index}",
            "channel_id": f"UC{channel if channel is not None else index:022d}",
            "published_at": "2026-11-07T00:00:00Z"}


def playback(db, index, *, started=True):
    item = db.add(f"https://www.youtube.com/watch?v=v{index:010d}", f"v{index:010d}",
                  f"Ocean waves {index}", 200, initial_status="ready")
    if started:
        db.record_playback(item["id"], "started", datetime.now(UTC))
    return item


@pytest.fixture
def recommendations(settings):
    return Recommendations(Database(settings.data_dir), YouTube(settings))


def test_activity_uses_only_actual_starts_not_queue_order_or_metadata_changes(recommendations):
    service = recommendations
    oldest = playback(service.db, 1)
    playback(service.db, 2)
    playback(service.db, 3)
    playback(service.db, 4, started=False)
    imported = service.db.add("import:fixture", "import:fixture", "Local media", 200, initial_status="ready")
    service.db.record_playback(imported["id"], "started", datetime.now(UTC))
    service.db.update(oldest["id"], title="Changed after newer playback")
    service.db.reorder(list(reversed([row["id"] for row in service.db.list()])))
    seeds, watched, fingerprint = watch_activity(service.db)
    assert seeds == [video(3)["id"], video(2)["id"]]
    assert watched == {video(index)["id"] for index in (1, 2, 3)}
    service.db.update(oldest["id"], title="Another harmless change")
    assert watch_activity(service.db)[2] == fingerprint


async def test_generic_recent_titles_leave_two_older_topics_without_unwatching_anything(
    recommendations, monkeypatch,
):
    service = recommendations
    for index in (1, 2, 3):
        playback(service.db, index)
    for index, title in ((4, "Official video 4K"), (5, "Not EVERYTHING Is Ridiculously Expensive")):
        item = playback(service.db, index)
        service.db.update(item["id"], title=title)
    before = service.db.list()
    seeds, watched, _ = watch_activity(service.db)
    assert seeds == [video(3)["id"], video(2)["id"]]
    assert watched == {video(index)["id"] for index in range(1, 6)}
    provider = AsyncMock(return_value={"items": [video(4), video(5), video(10)]})
    monkeypatch.setattr(service.youtube, "suggestions", provider)
    page = await service.feed()
    assert page["items"] == [video(10)]
    assert {call.args[0] for call in provider.call_args_list} == set(seeds)
    assert provider.await_count == 2 and service.db.list() == before


def test_title_correction_that_changes_selected_seed_invalidates_activity_fingerprint(recommendations):
    service = recommendations
    playback(service.db, 1)
    latest = playback(service.db, 2)
    service.db.update(latest["id"], title="Not EVERYTHING Is Ridiculously Expensive")
    before_seeds, watched, before = watch_activity(service.db)
    service.db.update(latest["id"], title="Toyota Corolla hybrid engineering")
    after_seeds, after_watched, after = watch_activity(service.db)
    assert before_seeds == [video(1)["id"]]
    assert after_seeds == [video(2)["id"], video(1)["id"]]
    assert before != after and watched == after_watched


async def test_all_generic_stored_titles_skip_provider_reads_and_keep_truthful_empty_reason(
    recommendations, monkeypatch,
):
    service = recommendations
    item = playback(service.db, 1)
    service.db.update(item["id"], title="Not EVERYTHING Is Ridiculously Expensive")
    network = AsyncMock(side_effect=AssertionError("Generic activity needs no provider lookup"))
    monkeypatch.setattr(service.youtube, "request", network)
    monkeypatch.setattr(service.youtube, "suggestions", network)
    before = service.db.list()
    page = await service.feed()
    assert page["items"] == [] and page["empty_reason"] == "no_unwatched_results"
    assert page["basis"] == [] and not page["partial"]
    assert service.db.list() == before
    network.assert_not_awaited()


async def test_anonymous_starter_empty_never_calls_google_or_mutates_library(recommendations, monkeypatch):
    service = recommendations
    playback(service.db, 1, started=False)
    before = service.db.list()
    network = AsyncMock(side_effect=AssertionError("No source should run"))
    monkeypatch.setattr(service.youtube, "request", network)
    monkeypatch.setattr(service.youtube, "suggestions", network)
    page = await service.feed()
    assert page["items"] == [] and page["next_page_token"] is None
    assert page["empty_reason"] == "connect_or_watch" and page["basis"] == []
    assert page["source"] == "hikatube_recommendations" and not page["partial"]
    assert await service.feed() == page
    assert service.db.list() == before
    network.assert_not_awaited()


async def test_watch_topics_use_two_recent_seeds_and_diversify_exclude_watched_and_shorts(
    recommendations, monkeypatch,
):
    service = recommendations
    for index in (1, 2, 3):
        playback(service.db, index)
    before = service.db.list()

    async def suggestions(identifier, token):
        assert token == ""
        if identifier == video(3)["id"]:
            return {"items": [video(1), video(10, channel=50), video(11, channel=50),
                              video(12, channel=50), video(13, channel=50),
                              video(14, title="A #Shorts clip")]}
        assert identifier == video(2)["id"]
        return {"items": [video(20), video(10, channel=50), video(21)]}

    provider = AsyncMock(side_effect=suggestions)
    monkeypatch.setattr(service.youtube, "suggestions", provider)
    page = await service.feed()
    assert [item["id"] for item in page["items"]] == [video(i)["id"] for i in (20, 10, 11, 21, 12)]
    assert page["basis"] == ["watch_activity"] and page["empty_reason"] is None
    assert "HikaTube Mac library" in page["notice"] and "separate from YouTube Home" in page["notice"]
    assert provider.await_count == 2 and service.db.list() == before


async def test_subscriptions_bound_channels_uploads_hydration_and_filter_all_shorts(
    recommendations, monkeypatch,
):
    service = recommendations
    calls, active, peak = [], 0, 0

    async def request(resource, params, token, **kwargs):
        nonlocal active, peak
        calls.append((resource, params, kwargs))
        assert token == "account-current" and kwargs.get("method", "GET") == "GET"
        if resource == "subscriptions":
            assert params == {"part": "snippet", "mine": "true", "order": "unread", "maxResults": 25}
            assert kwargs["account_required"] is True
            return {"items": [{"snippet": {"resourceId": {"channelId": f"UC{i:022d}"}}}
                              for i in range(40)], "nextPageToken": "must-not-follow"}
        if resource == "channels":
            channels = params["id"].split(",")
            assert len(channels) == 25
            return {"items": [{"id": channel, "contentDetails": {"relatedPlaylists": {"uploads": channel}}}
                              for channel in channels]}
        if resource == "playlistItems":
            active += 1
            peak = max(peak, active)
            await asyncio.sleep(0)
            active -= 1
            number = int(params["playlistId"][2:])
            assert params["maxResults"] == 3
            return {"items": [{"contentDetails": {"videoId": video(number * 10 + i)["id"]}}
                              for i in range(5)]}
        assert resource == "videos" and len(params["id"].split(",")) <= 50
        items = []
        for identifier in params["id"].split(","):
            number = int(identifier[1:])
            # First of each channel's uploads is explicitly a Short; second is
            # an injected different-channel result. Only the third survives.
            items.append({"id": identifier, "snippet": {
                "title": "Upload", "tags": ["Shorts"] if number % 10 == 0 else [],
                "channelId": f"UC{999 if number % 10 == 1 else number // 10:022d}",
                "publishedAt": "2026-11-07T00:00:00Z",
            }})
        return {"items": items}

    monkeypatch.setattr(service.youtube, "request", request)
    page = await service.feed("account-current")
    assert len(page["items"]) == 20 and page["basis"] == ["subscriptions"]
    second = await service.feed("account-current", page["next_page_token"])
    assert len(second["items"]) == 5 and second["next_page_token"] is None
    assert len(calls) == 29 and peak == 4
    assert all(int(item["id"][1:]) % 10 == 2 for item in page["items"] + second["items"])
    assert "search" not in [call[0] for call in calls]


async def test_partial_failure_keeps_valid_personal_candidates_with_clear_notice(
    recommendations, monkeypatch,
):
    service = recommendations
    playback(service.db, 1)
    monkeypatch.setattr(service.youtube, "suggestions", AsyncMock(return_value={"items": [video(10)]}))
    monkeypatch.setattr(service.youtube, "request", AsyncMock(side_effect=HTTPException(429, "private")))
    page = await service.feed("account")
    assert page["items"] == [video(10)] and page["partial"]
    assert page["basis"] == ["watch_activity"] and "couldn't load" in page["notice"]
    assert "private" not in str(page)


@pytest.mark.parametrize("status", [403, 429, 502, 503])
async def test_no_candidates_does_not_hide_provider_failure_as_starter_empty(
    recommendations, monkeypatch, status,
):
    monkeypatch.setattr(recommendations.youtube, "request", AsyncMock(
        side_effect=HTTPException(status, "Sensitive provider response")))
    with pytest.raises(HTTPException) as error:
        await recommendations.feed("account")
    assert error.value.status_code == status
    assert "Sensitive" not in error.value.detail and not recommendations.snapshots


async def test_no_subscription_or_activity_returns_start_watching(recommendations, monkeypatch):
    request = AsyncMock(return_value={"items": []})
    monkeypatch.setattr(recommendations.youtube, "request", request)
    page = await recommendations.feed("account")
    assert not page["items"] and page["empty_reason"] == "start_watching"
    assert request.await_count == 1


async def test_topic_cache_survives_feed_refresh_but_expires_at_one_hour(recommendations, monkeypatch):
    service = recommendations
    clock = [100.0]
    monkeypatch.setattr("app.recommendations.time", SimpleNamespace(monotonic=lambda: clock[0]))
    playback(service.db, 1)
    provider = AsyncMock(return_value={"items": [video(10)]})
    monkeypatch.setattr(service.youtube, "suggestions", provider)
    await service.feed()
    for advance in (601, 601, 601):
        clock[0] += advance
        await service.feed()
    assert provider.await_count == 1
    clock[0] += 1800
    await service.feed()
    assert provider.await_count == 2
    assert "account-token" not in repr(service.topics)


async def test_snapshot_and_topic_caches_are_bounded_and_credentials_are_hashed(recommendations, monkeypatch):
    service = recommendations
    monkeypatch.setattr("app.recommendations.MAX_SNAPSHOTS", 2)
    monkeypatch.setattr("app.recommendations.MAX_TOPICS", 2)
    playback(service.db, 1)
    monkeypatch.setattr(service.youtube, "suggestions", AsyncMock(return_value={"items": [video(10)]}))
    monkeypatch.setattr(service, "_subscriptions", AsyncMock(return_value=Group("subscriptions", [], [])))
    for account in ("secret-account-a", "secret-account-b", "secret-account-c"):
        await service.feed(account)
    assert len(service.snapshots) == len(service.topics) == 2
    assert "secret-account" not in repr(service.snapshots) + repr(service.topics)
    assert not service.builds and not service.topic_builds
    await service.close()
    assert not service.snapshots and not service.topics


async def test_upload_failure_preserves_other_subscribed_channels(recommendations, monkeypatch):
    service = recommendations
    first, second = video(1)["channel_id"], video(2)["channel_id"]

    async def request(resource, params, token, **kwargs):
        if resource == "subscriptions":
            return {"items": [{"snippet": {"resourceId": {"channelId": channel}}}
                              for channel in (first, second)]}
        if resource == "channels":
            return {"items": [{"id": channel, "contentDetails": {"relatedPlaylists": {"uploads": channel}}}
                              for channel in (first, second)]}
        if resource == "playlistItems":
            if params["playlistId"] == first:
                raise HTTPException(404, "Unavailable uploads")
            return {"items": [{"contentDetails": {"videoId": video(20)["id"]}}]}
        return {"items": [{"id": video(20)["id"], "snippet": {"title": "Result", "channelId": second}}]}

    monkeypatch.setattr(service.youtube, "request", request)
    page = await service.feed("account")
    assert [item["id"] for item in page["items"]] == [video(20)["id"]]
    assert page["partial"] and page["basis"] == ["subscriptions"]


async def test_paging_expires_and_excludes_newly_watched_without_refetching(recommendations, monkeypatch):
    service = recommendations
    clock = [100.0]
    monkeypatch.setattr("app.recommendations.time", SimpleNamespace(monotonic=lambda: clock[0]))
    provider = AsyncMock(return_value=Group("subscriptions", [video(i) for i in range(45)], []))
    monkeypatch.setattr(service, "_subscriptions", provider)
    first = await service.feed("account")
    playback(service.db, 20)
    second = await service.feed("account", first["next_page_token"])
    assert [item["id"] for item in second["items"]] == [video(i)["id"] for i in range(21, 40)]
    third = await service.feed("account", second["next_page_token"])
    assert [item["id"] for item in third["items"]] == [video(i)["id"] for i in range(40, 45)]
    assert third["next_page_token"] is None and provider.await_count == 1
    clock[0] += 600
    with pytest.raises(HTTPException) as error:
        await service.feed("account", first["next_page_token"])
    assert error.value.status_code == 410 and provider.await_count == 1


async def test_source_deadline_preserves_completed_source_and_cancels_slow_topic(
    recommendations, monkeypatch,
):
    service = recommendations
    playback(service.db, 1)
    monkeypatch.setattr("app.recommendations.SOURCE_SECONDS", 0.01)
    canceled = asyncio.Event()

    async def slow(*_args):
        try:
            await asyncio.Event().wait()
        finally:
            canceled.set()

    monkeypatch.setattr(service.youtube, "suggestions", slow)
    monkeypatch.setattr(service, "_subscriptions", AsyncMock(
        return_value=Group("subscriptions", [video(10)], [])))
    page = await service.feed("account")
    assert page["items"] == [video(10)] and page["partial"]
    assert page["basis"] == ["subscriptions"] and canceled.is_set()
    assert not service.topic_builds and not service.accounts and not service.builds


@pytest.mark.parametrize("token,cursor,status", [
    ("bad token", None, 400), ("x" * 4097, None, 400), ("account", "malformed", 410),
    ("account", "A" * 32 + ":0", 410), ("account", "A" * 32 + ":21", 410),
])
async def test_invalid_credentials_or_cursor_never_call_provider(recommendations, monkeypatch,
                                                               token, cursor, status):
    provider = AsyncMock(side_effect=AssertionError("Must validate before provider calls"))
    monkeypatch.setattr(recommendations.youtube, "request", provider)
    with pytest.raises(HTTPException) as error:
        await recommendations.feed(token, cursor)
    assert error.value.status_code == status
    provider.assert_not_awaited()


def test_recommendation_endpoint_requires_backend_auth_and_exposes_capability(client, monkeypatch):
    service = client.app.state.recommendations
    endpoint = AsyncMock(return_value={"items": [], "source": "hikatube_recommendations"})
    monkeypatch.setattr(service, "feed", endpoint)
    result = client.post("/api/v1/recommendations", json={}, headers={"X-YouTube-Access-Token": "token"})
    assert result.status_code == 200 and result.headers["Cache-Control"] == "no-store"
    endpoint.assert_awaited_once_with("token", None)
    config = client.get("/api/v1/config", headers={"X-YouTube-Access-Token": "token"}).json()
    assert config["capabilities"]["hikatube_recommendations"] is True
    assert config["capabilities"]["personalized_home_feed"] is False
    unauthorized = client.post("/api/v1/recommendations", json={}, headers={"Authorization": "invalid"})
    assert unauthorized.status_code == 401
    for body in ({"page_token": "x" * 129}, {"page_token": ""}, {"seed": "must-not-accept"}):
        assert client.post("/api/v1/recommendations", json=body).status_code == 422
    assert endpoint.await_count == 1
