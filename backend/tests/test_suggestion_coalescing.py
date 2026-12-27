from __future__ import annotations

import asyncio

import pytest
from fastapi import HTTPException

from app.youtube import YouTube

VIDEO = "abcdefghijk"
RELATED = "bcdefghijkl"


def gated_provider(youtube, monkeypatch):
    entered, release = asyncio.Event(), asyncio.Event()
    calls = []

    async def request(resource, params, token="", **kwargs):
        calls.append((resource, params.copy(), token, kwargs.get("client")))
        if resource == "videos" and params["id"] == VIDEO:
            entered.set()
            await release.wait()
            return {"items": [{"id": VIDEO, "snippet": {"title": "Ocean waves physics"}}]}
        if resource == "search":
            return {"items": [{"id": {"videoId": RELATED}}], "nextPageToken": "next-page"}
        return {"items": [{"id": RELATED, "snippet": {"title": "Ocean waves explained"}}]}

    monkeypatch.setattr(youtube, "request", request)
    return entered, release, calls


async def test_duplicate_cold_suggestions_share_one_search_and_hydration(settings, monkeypatch):
    youtube = YouTube(settings)
    entered, release, calls = gated_provider(youtube, monkeypatch)
    first = asyncio.create_task(youtube.suggestions(VIDEO, "viewer"))
    second = asyncio.create_task(youtube.suggestions(VIDEO, "viewer"))
    try:
        await entered.wait()
        await asyncio.sleep(0)
        release.set()
        results = await asyncio.gather(first, second)
        assert results[0] == results[1] and results[0]["items"][0]["id"] == RELATED
        assert [call[0] for call in calls] == ["videos", "search", "videos"]
        assert all(call[3].is_closed for call in calls)
    finally:
        release.set()
        await asyncio.gather(first, second, return_exceptions=True)


async def test_canceling_one_suggestion_waiter_preserves_other_callers(settings, monkeypatch):
    youtube = YouTube(settings)
    entered, release, calls = gated_provider(youtube, monkeypatch)
    first = asyncio.create_task(youtube.suggestions(VIDEO, "viewer"))
    second = asyncio.create_task(youtube.suggestions(VIDEO, "viewer"))
    try:
        await entered.wait()
        first.cancel()
        with pytest.raises(asyncio.CancelledError):
            await first
        assert not second.done() and len(youtube._suggestion_requests) == 1
        release.set()
        result = await second
        assert result["items"][0]["id"] == RELATED
        assert [call[0] for call in calls] == ["videos", "search", "videos"]
        assert not youtube._suggestion_requests
    finally:
        release.set()
        await asyncio.gather(first, second, return_exceptions=True)


async def test_last_suggestion_waiter_cancels_provider_and_allows_clean_retry(settings, monkeypatch):
    youtube = YouTube(settings)
    entered, release, calls = gated_provider(youtube, monkeypatch)
    first = asyncio.create_task(youtube.suggestions(VIDEO, "viewer"))
    await entered.wait()
    first.cancel()
    with pytest.raises(asyncio.CancelledError):
        await first
    assert calls[0][3].is_closed
    assert not youtube._suggestion_requests and not youtube._suggestion_pages
    release.set()
    result = await youtube.suggestions(VIDEO, "viewer")
    assert result["items"][0]["id"] == RELATED
    assert [call[0] for call in calls] == ["videos", "videos", "search", "videos"]


@pytest.mark.parametrize("status", [401, 403, 429, 502])
async def test_shared_suggestion_failure_propagates_without_caching_and_can_retry(
    settings, monkeypatch, status,
):
    youtube = YouTube(settings)
    entered, release, calls = gated_provider(youtube, monkeypatch)
    provider = youtube.request

    async def failing(*args, **kwargs):
        await provider(*args, **kwargs)
        raise HTTPException(status, "Provider failure")

    monkeypatch.setattr(youtube, "request", failing)
    first = asyncio.create_task(youtube.suggestions(VIDEO, "viewer"))
    second = asyncio.create_task(youtube.suggestions(VIDEO, "viewer"))
    await entered.wait()
    release.set()
    errors = await asyncio.gather(first, second, return_exceptions=True)
    assert all(isinstance(error, HTTPException) and error.status_code == status for error in errors)
    assert len(calls) == 1 and calls[0][3].is_closed
    assert not youtube._suggestion_requests and not youtube._suggestion_pages
    monkeypatch.setattr(youtube, "request", provider)
    assert (await youtube.suggestions(VIDEO, "viewer"))["items"]
    assert len(calls) == 4


async def test_pending_suggestions_are_account_and_page_scoped(settings, monkeypatch):
    youtube = YouTube(settings)
    entered, release, calls = gated_provider(youtube, monkeypatch)
    release.set()
    cursor = (await youtube.suggestions(VIDEO, "first-viewer"))["next_page_token"]
    youtube._suggestion_pages.clear()
    entered.clear()
    release.clear()
    calls.clear()
    tasks = [asyncio.create_task(youtube.suggestions(VIDEO, token, page)) for token, page in [
        ("first-viewer", None), ("second-viewer", None), ("first-viewer", cursor),
    ]]
    try:
        await entered.wait()
        await asyncio.sleep(0)
        assert len(youtube._suggestion_requests) == 3
        assert "first-viewer" not in repr(youtube._suggestion_requests)
        assert "second-viewer" not in repr(youtube._suggestion_requests)
        release.set()
        await asyncio.gather(*tasks)
        searches = [call for call in calls if call[0] == "search"]
        assert [(call[2], call[1]["pageToken"]) for call in searches] == [
            ("first-viewer", None), ("second-viewer", None), ("first-viewer", "next-page"),
        ]
        assert not youtube._suggestion_requests
    finally:
        release.set()
        await asyncio.gather(*tasks, return_exceptions=True)


async def test_suggestion_pending_bound_allows_existing_waiters_and_close_drains_clients(
    settings, monkeypatch,
):
    youtube = YouTube(settings)
    entered, _, calls = gated_provider(youtube, monkeypatch)
    monkeypatch.setattr("app.youtube.MAX_SUGGESTION_REQUESTS", 1)
    first = asyncio.create_task(youtube.suggestions(VIDEO, "first-viewer"))
    await entered.wait()
    with pytest.raises(HTTPException) as error:
        await youtube.suggestions(VIDEO, "second-viewer")
    assert error.value.status_code == 503 and len(calls) == 1
    second = asyncio.create_task(youtube.suggestions(VIDEO, "first-viewer"))
    await asyncio.sleep(0)
    await youtube.close()
    results = await asyncio.gather(first, second, return_exceptions=True)
    assert all(isinstance(result, asyncio.CancelledError) for result in results)
    assert not youtube._suggestion_requests and not youtube._suggestion_pages
    assert len(calls) == 1 and calls[0][3].is_closed
    with pytest.raises(HTTPException) as error:
        await youtube.suggestions(VIDEO, "first-viewer")
    assert error.value.status_code == 503 and len(calls) == 1
