from __future__ import annotations

from dataclasses import replace
from unittest.mock import AsyncMock

import httpx
import pytest
from fastapi import HTTPException

from app.youtube import MAX_COMMENT_PAGE_TOKEN, YouTube

VIDEO = "abcdefghijk"


def thread(identifier="comment-1", *, thread_id="thread-1", text="A real comment"):
    return {"id": thread_id, "snippet": {"topLevelComment": {
        "id": identifier, "snippet": {
            "authorDisplayName": "Author", "textDisplay": text, "publishedAt": "2026-11-07T01:00:00Z",
            "likeCount": 12, "authorProfileImageUrl": "https://example.org/avatar.jpg",
        },
    }}}


@pytest.mark.parametrize("order", ["relevance", "time"])
def test_comments_route_preserves_realistic_long_opaque_continuation(client, monkeypatch, order):
    # Real Top comment continuations observed in production are 724–728 bytes;
    # the previous shared 512-byte query limit rejected page two before Google.
    cursor = "C" * 724 + "+/=="
    request = AsyncMock(side_effect=[
        {"items": [thread()], "nextPageToken": cursor},
        {"items": [thread("comment-2")], "nextPageToken": "next-page"},
    ])
    monkeypatch.setattr(client.app.state.youtube, "request", request)
    client.headers["X-YouTube-Access-Token"] = "viewer"
    first = client.get(f"/api/v1/videos/{VIDEO}/comments", params={"order": order})
    assert first.status_code == 200 and first.json()["next_page_token"] == cursor
    second = client.get(f"/api/v1/videos/{VIDEO}/comments",
                        params={"order": order, "page_token": first.json()["next_page_token"]})
    assert second.status_code == 200 and second.json()["items"][0]["id"] == "comment-2"
    assert request.call_args.args[1]["pageToken"] == cursor
    assert request.call_args.args[1]["order"] == order
    assert second.headers["Cache-Control"] == "no-store"
    excessive = client.get(f"/api/v1/videos/{VIDEO}/comments",
                           params={"page_token": "secret" * (MAX_COMMENT_PAGE_TOKEN // 6 + 1)})
    assert excessive.status_code == 422 and "secret" not in excessive.text
    assert request.await_count == 2


async def test_public_comments_do_not_send_optional_invalid_google_credential(settings, monkeypatch):
    youtube = YouTube(replace(settings, youtube_api_key="configured-public-key"))
    requests = []

    def handler(request):
        requests.append(request)
        assert request.url.path.endswith("/commentThreads")
        assert request.url.params["key"] == "configured-public-key"
        assert request.url.params["textFormat"] == "plainText"
        assert "authorization" not in request.headers
        return httpx.Response(200, json={"items": [thread()]})

    original = httpx.AsyncClient
    monkeypatch.setattr(httpx, "AsyncClient", lambda **kwargs: original(
        transport=httpx.MockTransport(handler), **kwargs))
    first = await youtube.comments(VIDEO, "", None)
    second = await youtube.comments(VIDEO, "expired-optional-google-token", None)
    assert first == second and len(first["items"]) == 1 and len(requests) == 2


async def test_keyless_comments_explicitly_request_existing_signin_then_accept_oauth(settings, monkeypatch):
    youtube = YouTube(settings)
    request = AsyncMock(return_value={"items": [thread()]})
    monkeypatch.setattr(youtube, "request", request)
    with pytest.raises(HTTPException) as error:
        await youtube.comments(VIDEO, "", None)
    assert error.value.status_code == 503
    assert error.value.detail == {
        "code": "youtube_public_key_unavailable", "message": "Sign in to load comments.",
    }
    request.assert_not_awaited()
    page = await youtube.comments(VIDEO, "current-account-token", None)
    assert page["items"] and request.call_args.args[2] == "current-account-token"


def test_missing_public_key_contract_is_precise_and_still_requires_backend_auth(client):
    result = client.get(f"/api/v1/videos/{VIDEO}/comments")
    assert result.status_code == 503
    assert result.json()["detail"]["code"] == "youtube_public_key_unavailable"
    unauthorized = client.get(f"/api/v1/videos/{VIDEO}/comments", headers={"Authorization": "invalid"})
    assert unauthorized.status_code == 401


async def test_comment_rows_preserve_plaintext_and_skip_malformed_or_duplicate_rows(settings, monkeypatch):
    youtube = YouTube(settings)
    valid = thread(text='Plain <text> & "quotes"\nSecond line')
    valid.pop("id")  # Top-level comment ID alone is sufficient; default must not eagerly subscript thread ID.
    fallback = thread(identifier="", thread_id="fallback-thread")
    fallback["snippet"]["topLevelComment"]["snippet"].update(
        authorDisplayName=None, likeCount=None, publishedAt=None, authorProfileImageUrl=None)
    request = AsyncMock(return_value={"items": [
        None, {"snippet": None}, {"snippet": {"topLevelComment": None}},
        {"snippet": {"topLevelComment": {"snippet": None}}},
        thread(text=""), valid, thread(), fallback,
    ]})
    monkeypatch.setattr(youtube, "request", request)
    result = await youtube.comments(VIDEO, "viewer", None)
    assert [item["id"] for item in result["items"]] == ["comment-1", "fallback-thread"]
    assert result["items"][0]["text"] == 'Plain <text> & "quotes"\nSecond line'
    assert result["items"][0]["author_thumbnail_url"] == "https://example.org/avatar.jpg"
    assert result["items"][1] == {
        "id": "fallback-thread", "author": "", "text": "A real comment",
        "like_count": 0, "published_at": None, "author_thumbnail_url": None,
    }


@pytest.mark.parametrize("next_token,expected", [
    ("same-page", None), ("", None), ("bad\ntoken", None), (123, None),
    ("x" * (MAX_COMMENT_PAGE_TOKEN + 1), None), ("C" * 728, "C" * 728),
])
async def test_comment_continuations_are_bounded_and_do_not_repeat(
    settings, monkeypatch, next_token, expected,
):
    youtube = YouTube(settings)
    request = AsyncMock(return_value={"items": [], "nextPageToken": next_token})
    monkeypatch.setattr(youtube, "request", request)
    result = await youtube.comments(VIDEO, "viewer", "same-page")
    assert result == {"items": [], "next_page_token": expected}


@pytest.mark.parametrize("video,order,cursor", [
    ("invalid", "relevance", None), (VIDEO, "unknown", None),
    (VIDEO, "relevance", ""), (VIDEO, "time", "bad token"),
    (VIDEO, "relevance", "x" * (MAX_COMMENT_PAGE_TOKEN + 1)),
])
async def test_invalid_comment_inputs_fail_before_provider(settings, monkeypatch, video, order, cursor):
    youtube = YouTube(settings)
    request = AsyncMock()
    monkeypatch.setattr(youtube, "request", request)
    with pytest.raises(HTTPException) as error:
        await youtube.comments(video, "viewer", cursor, order)
    assert error.value.status_code == 422
    request.assert_not_awaited()


@pytest.mark.parametrize("status", [401, 403, 429, 502])
async def test_provider_failures_stay_distinct_and_do_not_become_empty_comments(
    settings, monkeypatch, status,
):
    youtube = YouTube(settings)
    request = AsyncMock(side_effect=HTTPException(status, "Safe provider message"))
    monkeypatch.setattr(youtube, "request", request)
    with pytest.raises(HTTPException) as error:
        await youtube.comments(VIDEO, "viewer", None)
    assert error.value.status_code == status and request.await_count == 1


async def test_comments_timeout_and_invalid_provider_shape_are_recoverable(settings, monkeypatch):
    youtube = YouTube(settings)
    request = AsyncMock(side_effect=[TimeoutError(), {"items": None}])
    monkeypatch.setattr(youtube, "request", request)
    for _ in range(2):
        with pytest.raises(HTTPException) as error:
            await youtube.comments(VIDEO, "viewer", None)
        assert error.value.status_code == 502
