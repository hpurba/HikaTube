from __future__ import annotations

from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from fastapi import HTTPException

from app.youtube import MAX_SUGGESTION_PAGE_TOKEN, YouTube, suggestion_query

CURRENT = "abcdefghijk"
RELATED = "bcdefghijkl"
SECOND = "cdefghijklm"
SHORT = "defghijklmn"


def seed(video_id=CURRENT):
    return {"id": video_id, "snippet": {
        "title": "The Physics of Ocean Waves | Official Video 4K", "channelTitle": "Science Channel",
    }, "contentDetails": {"duration": "PT15M"}}


def stub_suggestions(monkeypatch, youtube):
    calls = []

    async def request(resource, params, token="", **kwargs):
        calls.append((resource, params.copy(), token, kwargs.get("client")))
        if resource == "search":
            return {"items": [{"id": {"videoId": ident}} for ident in [
                CURRENT, RELATED, RELATED, SHORT, SECOND, "invalid",
            ]] + [{"id": {"channelId": "channel"}}], "nextPageToken": "page+two=="}
        if params["id"] == CURRENT:
            return {"items": [seed()]}
        return {"items": [
            {"id": SECOND, "snippet": {"title": "Ocean waves explained"}},
            {"id": SHORT, "snippet": {"title": "Quick wave", "tags": ["Shorts"]}},
            {"id": RELATED, "snippet": {"title": "Wave physics"}, "contentDetails": {"duration": "PT10M"}},
        ]}

    monkeypatch.setattr(youtube, "request", request)
    return calls


async def test_suggestions_use_topic_search_exclude_current_and_shorts_and_keep_rank(settings, monkeypatch):
    youtube = YouTube(settings)
    calls = stub_suggestions(monkeypatch, youtube)
    result = await youtube.suggestions(CURRENT, "short-lived")
    assert [item["id"] for item in result["items"]] == [SECOND, RELATED]
    assert result["next_page_token"].startswith("r2.")
    assert result["next_page_token"].endswith(".page+two==")
    assert result["source"] == "related_search" and result["personalized"] is False
    assert [call[0] for call in calls] == ["videos", "search", "videos"]
    assert calls[1][1]["q"] == "Physics Ocean Waves"
    assert calls[1][1]["type"] == "video" and calls[1][1]["maxResults"] == 15
    assert "relatedToVideoId" not in calls[1][1] and "forMine" not in calls[1][1]
    assert all(call[2] == "short-lived" for call in calls)
    assert calls[0][3] is calls[1][3] is calls[2][3]
    assert calls[0][3].is_closed


async def test_suggestions_cache_is_credential_scoped_and_pagination_is_opaque(settings, monkeypatch):
    youtube = YouTube(settings)
    calls = stub_suggestions(monkeypatch, youtube)
    first = await youtube.suggestions(CURRENT, "first-account")
    assert await youtube.suggestions(CURRENT, "first-account") == first
    assert len(calls) == 3
    await youtube.suggestions(CURRENT, "second-account")
    assert len(calls) == 6
    second = await youtube.suggestions(CURRENT, "first-account", first["next_page_token"])
    assert calls[7][1]["pageToken"] == "page+two=="
    assert second["next_page_token"] is None, "A repeated provider token cannot loop indefinitely."
    assert "first-account" not in repr(youtube._suggestion_pages)
    assert "second-account" not in repr(youtube._suggestion_pages)


async def test_suggestions_cache_is_bounded_and_expires(settings, monkeypatch):
    youtube = YouTube(settings)
    calls = stub_suggestions(monkeypatch, youtube)
    clock = [100.0]
    monkeypatch.setattr("app.youtube.time", SimpleNamespace(monotonic=lambda: clock[0]))
    monkeypatch.setattr("app.youtube.SUGGESTION_CACHE_PAGES", 2)
    await youtube.suggestions(CURRENT, "account-a")
    await youtube.suggestions(CURRENT, "account-b")
    await youtube.suggestions(CURRENT, "account-c")
    assert len(youtube._suggestion_pages) == 2
    assert len(calls) == 9
    await youtube.suggestions(CURRENT, "account-a")
    assert len(calls) == 12
    clock[0] += 301
    await youtube.suggestions(CURRENT, "account-a")
    assert len(calls) == 15 and len(youtube._suggestion_pages) == 1


@pytest.mark.parametrize("status", [401, 403, 429, 502])
async def test_suggestion_failures_keep_provider_error_and_are_not_cached(settings, monkeypatch, status):
    youtube = YouTube(settings)
    request = AsyncMock(side_effect=HTTPException(status, "Retry or reconnect"))
    monkeypatch.setattr(youtube, "request", request)
    for _ in range(2):
        with pytest.raises(HTTPException) as error:
            await youtube.suggestions(CURRENT, "short-lived")
        assert error.value.status_code == status
    assert request.await_count == 2 and not youtube._suggestion_pages


async def test_suggestions_unavailable_seed_never_spends_search_quota(settings, monkeypatch):
    youtube = YouTube(settings)
    request = AsyncMock(return_value={"items": []})
    monkeypatch.setattr(youtube, "request", request)
    with pytest.raises(HTTPException) as error:
        await youtube.suggestions(CURRENT, "token")
    assert error.value.status_code == 404 and request.await_count == 1


async def test_suggestions_timeout_is_recoverable_and_not_cached(settings, monkeypatch):
    youtube = YouTube(settings)
    monkeypatch.setattr(youtube, "request", AsyncMock(side_effect=TimeoutError()))
    with pytest.raises(HTTPException) as error:
        await youtube.suggestions(CURRENT, "token")
    assert error.value.status_code == 502 and not youtube._suggestion_pages


@pytest.mark.parametrize("page_token", ["", "x" * (MAX_SUGGESTION_PAGE_TOKEN + 1), "token\nvalue"])
async def test_suggestions_reject_invalid_page_tokens_before_network(settings, monkeypatch, page_token):
    youtube = YouTube(settings)
    request = AsyncMock()
    monkeypatch.setattr(youtube, "request", request)
    with pytest.raises(HTTPException) as error:
        await youtube.suggestions(CURRENT, "token", page_token)
    assert error.value.status_code == 422 and request.await_count == 0


def test_topic_queries_use_unicode_and_remove_search_operators():
    assert suggestion_query("Ocean | -waves #physics", "Channel") == "Ocean waves physics"
    assert suggestion_query("人生のメリーゴーランド - 久石譲", "音楽") == "人生のメリーゴーランド 久石譲"
    assert suggestion_query("Official Video 4K", "Science Channel") == ""
    assert len(suggestion_query("x" * 400, "")) <= 180


@pytest.mark.parametrize("mutation", ["account", "video", "title"])
async def test_suggestion_cursor_cannot_mix_accounts_videos_or_changed_topics(
    settings, monkeypatch, mutation,
):
    youtube = YouTube(settings)
    calls = stub_suggestions(monkeypatch, youtube)
    first = await youtube.suggestions(CURRENT, "viewer")
    cursor = first["next_page_token"]
    original = youtube.request

    async def changed_seed(resource, params, token="", **kwargs):
        if mutation == "title" and resource == "videos" and params["id"] == CURRENT:
            modified = seed()
            modified["snippet"]["title"] = "Completely different robot cooking topic"
            return {"items": [modified]}
        if mutation == "video" and resource == "videos" and params["id"] == RELATED:
            return {"items": [seed(RELATED)]}
        return await original(resource, params, token, **kwargs)

    monkeypatch.setattr(youtube, "request", changed_seed)
    with pytest.raises(HTTPException) as error:
        await youtube.suggestions(RELATED if mutation == "video" else CURRENT,
                                  "another-viewer" if mutation == "account" else "viewer", cursor)
    assert error.value.status_code == 410
    assert sum(call[0] == "search" for call in calls) == 1


async def test_legacy_suggestion_cursor_fails_explicitly_without_search(settings, monkeypatch):
    youtube = YouTube(settings)
    request = AsyncMock()
    monkeypatch.setattr(youtube, "request", request)
    with pytest.raises(HTTPException) as error:
        await youtube.suggestions(CURRENT, "viewer", "old-unbound-provider-token")
    assert error.value.status_code == 410 and "Reopen" in error.value.detail
    request.assert_not_awaited()


def test_suggestions_route_requires_backend_auth_and_is_read_only(client, monkeypatch):
    calls = stub_suggestions(monkeypatch, client.app.state.youtube)
    before = client.app.state.db.list()
    result = client.get(f"/api/v1/videos/{CURRENT}/suggestions", headers={"X-YouTube-Access-Token": "viewer"})
    assert result.status_code == 200 and result.json()["personalized"] is False
    assert result.headers["cache-control"] == "no-store"
    assert client.app.state.db.list() == before
    assert len(calls) == 3
    assert client.get("/api/v1/videos/invalid/suggestions").status_code == 422
    client.headers.pop("Authorization")
    assert client.get(f"/api/v1/videos/{CURRENT}/suggestions").status_code == 401


@pytest.mark.parametrize("order", ["relevance", "time"])
async def test_comment_sorting_uses_official_order_with_same_continuation(settings, monkeypatch, order):
    youtube = YouTube(settings)
    request = AsyncMock(return_value={"items": [], "nextPageToken": "next-comments"})
    monkeypatch.setattr(youtube, "request", request)
    result = await youtube.comments(CURRENT, "viewer", "opaque+comments==", order=order)
    params = request.call_args.args[1]
    assert params["order"] == order and params["pageToken"] == "opaque+comments=="
    assert params["textFormat"] == "plainText" and result["next_page_token"] == "next-comments"


def test_comments_route_defaults_to_top_and_validates_sort_order(client, monkeypatch):
    client.headers["X-YouTube-Access-Token"] = "viewer"
    request = AsyncMock(return_value={"items": []})
    monkeypatch.setattr(client.app.state.youtube, "request", request)
    assert client.get(f"/api/v1/videos/{CURRENT}/comments").status_code == 200
    assert request.call_args.args[1]["order"] == "relevance"
    assert client.get(f"/api/v1/videos/{CURRENT}/comments?order=time").status_code == 200
    assert request.call_args.args[1]["order"] == "time"
    assert client.get(f"/api/v1/videos/{CURRENT}/comments?order=invalid").status_code == 422
