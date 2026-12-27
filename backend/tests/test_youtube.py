from __future__ import annotations

from dataclasses import replace

import httpx
import pytest
from fastapi import HTTPException

from app.youtube import YouTube, duration_seconds


async def test_public_browse_and_ephemeral_account_token(settings, monkeypatch):
    configured = replace(settings, youtube_api_key="configured-test-key")
    requests = []

    def handler(request):
        requests.append(request)
        return httpx.Response(
            200,
            json={
                "items": [
                    {
                        "id": "abcdefghijk",
                        "snippet": {
                            "title": "Test",
                            "channelTitle": "Channel",
                            "publishedAt": "2026-01-01T00:00:00Z",
                        },
                        "contentDetails": {"duration": "PT1H2M3S"},
                        "statistics": {"viewCount": "1234"},
                    }
                ]
            },
        )

    original_client = httpx.AsyncClient
    monkeypatch.setattr(
        httpx,
        "AsyncClient",
        lambda **kwargs: original_client(
            transport=httpx.MockTransport(handler),
            **kwargs,
        ),
    )
    youtube = YouTube(configured)
    public = await youtube.feed("popular", "", None)
    assert public["items"][0]["duration_seconds"] == 3723
    assert requests[0].url.params["key"] == "configured-test-key"
    assert "authorization" not in requests[0].headers
    await youtube.videos(["abcdefghijk"], "ephemeral-user-token")
    assert requests[1].headers["authorization"] == "Bearer ephemeral-user-token"
    assert "key" not in requests[1].url.params


async def test_youtube_quota_and_comment_restrictions_are_sanitized(settings, monkeypatch):
    configured = replace(settings, youtube_api_key="test-key")
    original_client = httpx.AsyncClient
    reason = "quotaExceeded"

    def handler(_request):
        return httpx.Response(403, json={"error": {"message": "sensitive", "errors": [{"reason": reason}]}})

    monkeypatch.setattr(
        httpx,
        "AsyncClient",
        lambda **kwargs: original_client(
            transport=httpx.MockTransport(handler),
            **kwargs,
        ),
    )
    with pytest.raises(HTTPException) as exc:
        await YouTube(configured).feed("popular", "", None)
    assert exc.value.status_code == 429 and "sensitive" not in exc.value.detail
    reason = "commentsDisabled"
    with pytest.raises(HTTPException) as exc:
        await YouTube(configured).comments("abcdefghijk", "", None)
    assert exc.value.status_code == 403 and "disabled" in exc.value.detail


@pytest.mark.parametrize(
    "value,expected", [("PT30S", 30), ("PT5M", 300), ("P1DT1H", 90000), ("invalid", None), (None, None)]
)
def test_youtube_duration(value, expected):
    assert duration_seconds(value) == expected


async def test_videos_fetches_ids_in_api_sized_chunks(settings, monkeypatch):
    requested = []
    youtube = YouTube(settings)

    async def request(resource, params, token="", **kwargs):
        requested.append(params["id"].split(","))
        return {
            "items": [
                {"id": value, "snippet": {"publishedAt": "2026-01-01T00:00:00Z"}}
                for value in params["id"].split(",")
            ]
        }

    monkeypatch.setattr(youtube, "request", request)
    ids = [f"v{i}" for i in range(117)]
    result = await youtube.videos(ids, "token")
    assert [len(chunk) for chunk in requested] == [50, 50, 17]
    assert [item["id"] for item in result] == ids


async def test_subscriptions_collects_bounded_recent_uploads_and_sorts_globally(settings, monkeypatch):
    youtube = YouTube(settings)
    calls = []

    async def request(resource, params, token="", **kwargs):
        calls.append((resource, params.copy()))
        if resource == "subscriptions":
            if params.get("pageToken") == "subs-next":
                return {"items": [{"snippet": {"resourceId": {"channelId": "c13"}}}]}
            return {
                "items": [{"snippet": {"resourceId": {"channelId": f"c{i}"}}} for i in range(12)],
                "nextPageToken": "subs-next",
            }
        if resource == "channels":
            return {
                "items": [{"contentDetails": {"relatedPlaylists": {"uploads": f"p{i}"}}} for i in range(12)]
            }
        if resource == "playlistItems":
            channel = int(params["playlistId"][1:])
            return {"items": [{"contentDetails": {"videoId": f"v{channel}-{i}"}} for i in range(5)]}
        if resource == "videos":
            ids = params["id"].split(",")
            return {
                "items": [
                    {
                        "id": ident,
                        "snippet": {"publishedAt": f"2026-01-{int(ident.split('-')[1]) + 1:02}T00:00:00Z"},
                    }
                    for ident in ids
                ]
            }
        raise AssertionError(resource)

    monkeypatch.setattr(youtube, "request", request)
    first = await youtube.feed("subscriptions", "token", None)
    assert calls[0][1]["order"] == "unread" and calls[0][1]["maxResults"] == 20
    assert calls[1][1]["maxResults"] == 50
    assert len(first["items"]) == 60
    assert first["next_page_token"] == "subs-next"
    assert first["items"] == sorted(first["items"], key=lambda item: item["published_at"], reverse=True)
    second = await youtube.feed("subscriptions", "token", "subs-next")
    assert any(item["channel"] == "" for item in second["items"])


@pytest.mark.parametrize("unavailable_status", [403, 404])
async def test_one_inaccessible_uploads_playlist_does_not_break_other_subscriptions(
    settings, monkeypatch, unavailable_status,
):
    youtube = YouTube(settings)

    async def request(resource, params, token="", **kwargs):
        if resource == "subscriptions":
            return {"items": [{"snippet": {"resourceId": {"channelId": "followed"}}}],
                    "nextPageToken": "more-channels"}
        if resource == "channels":
            return {"items": [
                {"contentDetails": {"relatedPlaylists": {"uploads": name}}}
                for name in ["removed", "available"]
            ]}
        if resource == "playlistItems":
            if params["playlistId"] == "removed":
                raise HTTPException(unavailable_status, "This playlist is unavailable")
            return {"items": [{"contentDetails": {"videoId": "abcdefghijk"}}, {}]}
        if resource == "videos":
            return {"items": [{"id": "abcdefghijk", "snippet": {"title": "Available"}}]}
        raise AssertionError(resource)

    monkeypatch.setattr(youtube, "request", request)
    result = await youtube.feed("subscriptions", "token", None)
    assert [item["title"] for item in result["items"]] == ["Available"]
    assert result["next_page_token"] == "more-channels"


@pytest.mark.parametrize("failure_status", [401, 403, 429, 502])
async def test_subscription_account_quota_and_complete_denial_errors_are_not_hidden(
    settings, monkeypatch, failure_status,
):
    youtube = YouTube(settings)

    async def request(resource, params, token="", **kwargs):
        if resource == "subscriptions":
            return {"items": [{"snippet": {"resourceId": {"channelId": "followed"}}}]}
        if resource == "channels":
            return {"items": [{"contentDetails": {"relatedPlaylists": {"uploads": "uploads"}}}]}
        raise HTTPException(failure_status, "Retry or reconnect")

    monkeypatch.setattr(youtube, "request", request)
    with pytest.raises(HTTPException) as error:
        await youtube.feed("subscriptions", "token", None)
    assert error.value.status_code == failure_status


async def test_empty_subscription_page_preserves_continuation(settings, monkeypatch):
    youtube = YouTube(settings)

    async def request(resource, params, token="", **kwargs):
        assert resource == "subscriptions"
        return {"items": [{"snippet": {}}], "nextPageToken": "more-channels"}

    monkeypatch.setattr(youtube, "request", request)
    result = await youtube.feed("subscriptions", "token", None)
    assert result["items"] == [] and result["next_page_token"] == "more-channels"


async def test_subscription_fanout_shares_one_ephemeral_http_pool(settings, monkeypatch):
    real_client = httpx.AsyncClient
    pools = []
    requests = []

    def handler(request):
        requests.append(request)
        assert request.headers["Authorization"] == "Bearer short-lived"
        if request.url.path.endswith("/subscriptions"):
            return httpx.Response(200, json={
                "items": [{"snippet": {"resourceId": {"channelId": "followed"}}}],
            })
        if request.url.path.endswith("/channels"):
            return httpx.Response(200, json={"items": [
                {"contentDetails": {"relatedPlaylists": {"uploads": f"uploads{i}"}}} for i in range(4)
            ]})
        if request.url.path.endswith("/playlistItems"):
            return httpx.Response(200, json={"items": [{"contentDetails": {"videoId": "abcdefghijk"}}]})
        return httpx.Response(200, json={"items": [{"id": "abcdefghijk"}]})

    def factory(**kwargs):
        assert kwargs["trust_env"] is False and kwargs["follow_redirects"] is False
        pools.append(real_client(transport=httpx.MockTransport(handler), **kwargs))
        return pools[-1]

    monkeypatch.setattr(httpx, "AsyncClient", factory)
    result = await YouTube(settings).feed("subscriptions", "short-lived", None)
    assert len(pools) == 1 and pools[0].is_closed
    assert len(requests) == 7 and len(result["items"]) == 1
