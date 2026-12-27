from __future__ import annotations

from dataclasses import replace
from unittest.mock import AsyncMock

import httpx
import pytest
from fastapi import HTTPException

from app.youtube import CHANNEL_DATE_TOKEN_PREFIX, YouTube, video_dto

CHANNEL = "UC" + "a" * 22
OTHER_CHANNEL = "UC" + "b" * 22
VIDEO = "abcdefghijk"
SECOND = "bcdefghijkl"
SHORT = "cdefghijklm"
AVATAR = "https://yt3.ggpht.com/channel-avatar"


def channel_item(*, hidden=False):
    return {"id": CHANNEL, "snippet": {"title": "Science", "description": "Experiments",
            "customUrl": "@science", "thumbnails": {"high": {"url": AVATAR}}},
            "statistics": {"subscriberCount": "123000", "videoCount": "50", "hiddenSubscriberCount": hidden},
            "contentDetails": {"relatedPlaylists": {"uploads": "UU" + "a" * 22}},
            "brandingSettings": {"image": {"bannerExternalUrl": "https://yt3.ggpht.com/banner"}}}


def video_item(identifier=VIDEO, *, channel=CHANNEL, short=False):
    return {"id": identifier, "snippet": {"channelId": channel, "channelTitle": "Science",
            "title": "Experiment #shorts" if short else "Experiment", "publishedAt": "2026-11-01T12:00:00Z"},
            "contentDetails": {"duration": "PT30S"}, "statistics": {"viewCount": "321"}}


def subscription_item(identifier="subscription-for-caller"):
    return {"id": identifier, "snippet": {"resourceId": {"channelId": CHANNEL}}}


@pytest.mark.parametrize("hidden,expected", [(False, 123000), (True, None)])
async def test_channel_metadata_respects_hidden_counts_and_does_not_read_or_write_subscriptions(
    settings, monkeypatch, hidden, expected,
):
    youtube = YouTube(settings)
    request = AsyncMock(return_value={"items": [channel_item(hidden=hidden)]})
    monkeypatch.setattr(youtube, "request", request)
    result = await youtube.channel(CHANNEL, "viewer")
    assert result["subscriber_count"] == expected
    assert result["thumbnail_url"] == AVATAR and result["custom_url"] == "@science"
    assert result["video_count"] == 50
    assert request.await_count == 1 and request.call_args.args[0] == "channels"
    assert request.call_args.kwargs.get("method", "GET") == "GET"


@pytest.mark.parametrize("order,resource", [("recent", "playlistItems"), ("popular", "search")])
async def test_channel_videos_keep_provider_rank_dedupe_filter_shorts_and_preserve_pagination(
    settings, monkeypatch, order, resource,
):
    youtube = YouTube(settings)
    calls = []

    async def request(name, params, token="", **kwargs):
        calls.append((name, params.copy(), token, kwargs))
        if name == "channels":
            return {"items": [channel_item()]}
        if name == resource:
            identifiers = [SECOND, VIDEO, VIDEO, SHORT, "defghijklmn", "invalid"]
            entries = [{"contentDetails": {"videoId": item}} if order == "recent"
                       else {"id": {"videoId": item}} for item in identifiers]
            return {"items": entries, "nextPageToken": "next+page=="}
        assert name == "videos"
        return {"items": [video_item(VIDEO), video_item(SHORT, short=True), video_item(SECOND),
                          video_item("defghijklmn", channel=OTHER_CHANNEL)]}

    monkeypatch.setattr(youtube, "request", request)
    result = await youtube.channel_videos(CHANNEL, "caller", "prior+page==", order)
    assert [item["id"] for item in result["items"]] == [SECOND, VIDEO]
    assert all(item["channel_id"] == CHANNEL and item["channel_thumbnail_url"] == AVATAR
               for item in result["items"])
    # A short duration alone never proves a video is a Short.
    assert result["items"][0]["duration_seconds"] == 30
    assert result["next_page_token"] == "next+page=="
    assert len(calls) == 3 and calls[1][1]["pageToken"] == "prior+page=="
    assert calls[1][1]["maxResults"] == 25
    assert all(call[2] == "caller" and call[3].get("method", "GET") == "GET" for call in calls)
    assert len({id(call[3]["client"]) for call in calls}) == 1
    if order == "popular":
        assert calls[1][1]["order"] == "viewCount" and calls[1][1]["channelId"] == CHANNEL
    else:
        assert calls[1][1]["playlistId"].startswith("UU")


@pytest.mark.parametrize("next_token,expected", [("next", "next"), ("same", None), ("bad token", None)])
async def test_filtered_empty_channel_pages_keep_valid_continuations(
    settings, monkeypatch, next_token, expected,
):
    youtube = YouTube(settings)
    request = AsyncMock(side_effect=[{"items": [channel_item()]}, {"items": [], "nextPageToken": next_token}])
    monkeypatch.setattr(youtube, "request", request)
    result = await youtube.channel_videos(CHANNEL, "caller", "same")
    assert result == {"items": [], "next_page_token": expected}
    assert request.await_count == 2


async def test_channel_not_found_and_malformed_input_do_not_become_empty_success(settings, monkeypatch):
    youtube = YouTube(settings)
    request = AsyncMock(return_value={"items": []})
    monkeypatch.setattr(youtube, "request", request)
    with pytest.raises(HTTPException) as exc:
        await youtube.channel(CHANNEL, "caller")
    assert exc.value.status_code == 404
    for channel, order, token in [("@name", "recent", None), (CHANNEL, "invalid", None),
                                  (CHANNEL, "recent", "bad token")]:
        with pytest.raises(HTTPException) as exc:
            await youtube.channel_videos(channel, "caller", token, order)
        assert exc.value.status_code == 422
    assert request.await_count == 1


async def test_recent_unavailable_uploads_falls_back_to_date_search_and_keeps_its_own_pagination(
    settings, monkeypatch,
):
    youtube = YouTube(settings)
    calls = []

    async def request(resource, params, token="", **kwargs):
        calls.append((resource, params))
        if resource == "channels":
            return {"items": [channel_item()]}
        if resource == "playlistItems":
            raise HTTPException(404, "Unavailable uploads")
        if resource == "search":
            assert params["channelId"] == CHANNEL and params["order"] == "date"
            return {"items": [{"id": {"videoId": VIDEO}}], "nextPageToken": "search-page-2"}
        return {"items": [video_item()]}

    monkeypatch.setattr(youtube, "request", request)
    first = await youtube.channel_videos(CHANNEL, "caller", None)
    tagged = f"{CHANNEL_DATE_TOKEN_PREFIX}{CHANNEL}:search-page-2"
    assert first["next_page_token"] == tagged and first["items"][0]["channel_id"] == CHANNEL
    assert [call[0] for call in calls] == ["channels", "playlistItems", "search", "videos"]
    calls.clear()
    second = await youtube.channel_videos(CHANNEL, "caller", tagged)
    assert [call[0] for call in calls] == ["channels", "search", "videos"]
    assert calls[1][1]["pageToken"] == "search-page-2" and second["next_page_token"] is None


@pytest.mark.parametrize("status,page", [(401, None), (403, None), (429, None), (502, None),
                                       (404, "uploads-page-2")])
async def test_recent_fallback_does_not_hide_auth_quota_or_replay_upload_tokens(
    settings, monkeypatch, status, page,
):
    youtube = YouTube(settings)
    request = AsyncMock(side_effect=[{"items": [channel_item()]}, HTTPException(status, "provider error")])
    monkeypatch.setattr(youtube, "request", request)
    with pytest.raises(HTTPException) as exc:
        await youtube.channel_videos(CHANNEL, "caller", page)
    assert exc.value.status_code == status and request.await_count == 2


@pytest.mark.parametrize("channel,order", [(OTHER_CHANNEL, "recent"), (CHANNEL, "popular")])
async def test_date_search_tokens_cannot_cross_channel_or_sort(settings, monkeypatch, channel, order):
    youtube = YouTube(settings)
    request = AsyncMock()
    monkeypatch.setattr(youtube, "request", request)
    with pytest.raises(HTTPException) as exc:
        await youtube.channel_videos(channel, "caller", f"{CHANNEL_DATE_TOKEN_PREFIX}{CHANNEL}:next", order)
    assert exc.value.status_code == 422
    request.assert_not_awaited()


def test_channel_route_accepts_tagged_maximum_provider_page_token(client, monkeypatch):
    youtube = client.app.state.youtube
    request = AsyncMock(side_effect=[{"items": [channel_item()]}, {"items": []}])
    monkeypatch.setattr(youtube, "request", request)
    provider_token = "a" * 512
    tagged = f"{CHANNEL_DATE_TOKEN_PREFIX}{CHANNEL}:{provider_token}"
    response = client.get(f"/api/v1/channels/{CHANNEL}/videos", params={"page_token": tagged})
    assert response.status_code == 200 and request.call_args.args[0] == "search"
    assert request.call_args.args[1]["pageToken"] == provider_token


@pytest.mark.parametrize("subscribed", [None, True, False])
async def test_subscription_operations_require_oauth_even_with_public_api_key(
    settings, monkeypatch, subscribed,
):
    youtube = YouTube(replace(settings, youtube_api_key="public-key"))
    request = AsyncMock()
    monkeypatch.setattr(youtube, "request", request)
    with pytest.raises(HTTPException) as exc:
        await youtube.channel_subscription(CHANNEL, "", subscribed)
    assert exc.value.status_code == 401
    request.assert_not_awaited()


@pytest.mark.parametrize("desired,existing,writes", [(None, True, []), (None, False, []),
    (True, True, []), (False, False, []), (True, False, ["POST"]), (False, True, ["DELETE"])])
async def test_subscription_changes_use_current_callers_resource_and_browse_never_writes(
    settings, monkeypatch, desired, existing, writes,
):
    youtube = YouTube(settings)
    calls = []

    async def request(resource, params, token="", **kwargs):
        calls.append((params, token, kwargs))
        assert resource == "subscriptions" and token == "current-caller"
        assert kwargs["account_required"] is True
        method = kwargs.get("method", "GET")
        if method == "GET":
            assert params["mine"] == "true" and params["forChannelId"] == CHANNEL
            return {"items": [subscription_item()] if existing else []}
        if method == "POST":
            assert kwargs["body"]["snippet"]["resourceId"] == {
                "kind": "youtube#channel", "channelId": CHANNEL}
            return subscription_item("created")
        assert method == "DELETE" and params == {"id": "subscription-for-caller"}
        return {}

    monkeypatch.setattr(youtube, "request", request)
    result = await youtube.channel_subscription(CHANNEL, "current-caller", desired)
    assert result == {"channel_id": CHANNEL, "subscribed": existing if desired is None else desired}
    assert [call[2]["method"] for call in calls if "method" in call[2]] == writes


@pytest.mark.parametrize("desired,status", [(True, 403), (False, 401), (True, 429)])
async def test_subscription_mutation_failures_are_never_reported_as_success(
    settings, monkeypatch, desired, status,
):
    youtube = YouTube(settings)
    request = AsyncMock(side_effect=[{"items": [] if desired else [subscription_item()]},
                                    HTTPException(status, "denied")])
    monkeypatch.setattr(youtube, "request", request)
    with pytest.raises(HTTPException) as exc:
        await youtube.channel_subscription(CHANNEL, "caller", desired)
    assert exc.value.status_code == status


async def test_concurrent_subscribe_is_confirmed_after_duplicate_response(settings, monkeypatch):
    youtube = YouTube(settings)
    request = AsyncMock(side_effect=[{"items": []}, HTTPException(409, "duplicate"),
                                    {"items": [subscription_item()]}])
    monkeypatch.setattr(youtube, "request", request)
    assert (await youtube.channel_subscription(CHANNEL, "caller", True))["subscribed"] is True
    assert request.await_count == 3


async def test_wrong_channel_subscription_response_cannot_delete_anything(settings, monkeypatch):
    youtube = YouTube(settings)
    item = subscription_item()
    item["snippet"]["resourceId"]["channelId"] = OTHER_CHANNEL
    request = AsyncMock(return_value={"items": [item]})
    monkeypatch.setattr(youtube, "request", request)
    with pytest.raises(HTTPException) as exc:
        await youtube.channel_subscription(CHANNEL, "caller", False)
    assert exc.value.status_code == 502 and request.await_count == 1


async def test_provider_insert_201_and_delete_204_are_successful(settings):
    methods = []

    def handler(request):
        methods.append(request.method)
        assert request.headers["authorization"] == "Bearer caller"
        if request.method == "POST":
            return httpx.Response(201, json={"id": "created"})
        return httpx.Response(204)

    async with httpx.AsyncClient(transport=httpx.MockTransport(handler)) as client:
        youtube = YouTube(settings)
        created = await youtube.request("subscriptions", {}, "caller", method="POST", client=client)
        assert created == {"id": "created"}
        assert await youtube.request("subscriptions", {}, "caller", method="DELETE", client=client) == {}
    assert methods == ["POST", "DELETE"]


def test_channel_routes_validate_and_keep_browse_separate_from_writes(client, monkeypatch):
    youtube = client.app.state.youtube
    request = AsyncMock(return_value={"items": [channel_item()]})
    monkeypatch.setattr(youtube, "request", request)
    response = client.get(f"/api/v1/channels/{CHANNEL}")
    assert response.status_code == 200 and response.json()["id"] == CHANNEL
    assert response.headers["cache-control"] == "no-store"
    assert client.get(f"/api/v1/channels/{CHANNEL}/videos?order=invalid").status_code == 422
    assert client.get("/api/v1/channels/@handle").status_code == 422
    assert client.get(f"/api/v1/channels/{CHANNEL}/subscription").status_code == 401
    assert client.post(f"/api/v1/channels/{CHANNEL}/subscription").status_code == 401
    assert client.delete(f"/api/v1/channels/{CHANNEL}/subscription").status_code == 401
    assert request.await_count == 1
    client.headers.pop("Authorization")
    assert client.get(f"/api/v1/channels/{CHANNEL}").status_code == 401


def test_video_channel_fields_are_backward_compatible():
    assert video_dto(video_item())["channel_id"] == CHANNEL
    assert video_dto({"id": VIDEO})["channel_id"] is None
    assert video_dto(video_item())["channel_thumbnail_url"] is None
