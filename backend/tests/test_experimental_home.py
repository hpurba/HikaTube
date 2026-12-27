from __future__ import annotations

import copy
import json
from dataclasses import replace
from unittest.mock import ANY, AsyncMock

import httpx
import pytest
from fastapi import HTTPException
from fastapi.testclient import TestClient

from app import experimental_home as experimental
from app.main import create_app
from app.youtube import YouTube


def tv_page(*, continuation=False):
    tile = {
        "contentId": "abcdefghijk", "contentType": "TILE_CONTENT_TYPE_VIDEO",
        "onSelectCommand": {"watchEndpoint": {"videoId": "abcdefghijk"}},
        "metadata": {"tileMetadataRenderer": {
            "title": {"runs": [{"text": "Example TV video"}]},
            "lines": [{"lineRenderer": {"items": [{"lineItemRenderer": {
                "text": {"simpleText": "Example channel"},
                "navigationEndpoint": {"browseEndpoint": {"browseId": "UCexample"}},
            }}]}}],
        }},
        "header": {"tileHeaderRenderer": {
            "thumbnail": {"thumbnails": [
                {"url": "https://i.ytimg.com/vi/abcdefghijk/hqdefault.jpg"},
            ]},
            "thumbnailOverlays": [{"thumbnailOverlayTimeStatusRenderer": {
                "text": {"simpleText": "1:02:03"},
            }}],
        }},
    }
    section = {
        "contents": [{"shelfRenderer": {"content": {"horizontalListRenderer": {
            "items": [{"tileRenderer": tile}, {"tileRenderer": copy.deepcopy(tile)}],
            # A shelf continuation is not the Home page continuation.
            "continuations": [{"nextContinuationData": {"continuation": "wrong-shelf"}}],
        }}}}],
        "continuations": [{"nextContinuationData": {"continuation": "next-home-page=="}}],
    }
    result = {"responseContext": {"serviceTrackingParams": [
        {"service": "GFEEDBACK", "params": [{"key": "logged_in", "value": "1"}]},
    ]}}
    if continuation:
        result["continuationContents"] = {"sectionListContinuation": section}
    else:
        result["contents"] = {"tvBrowseRenderer": {"content": {"sectionListRenderer": section}}}
    return result


def adapter(settings):
    youtube = YouTube(settings)
    youtube.request = AsyncMock(return_value={"items": [{"id": "UCverified"}]})
    return youtube


def mock_transport(monkeypatch, handler):
    real_client = httpx.AsyncClient

    def factory(**kwargs):
        assert kwargs["trust_env"] is False
        assert kwargs["follow_redirects"] is False
        return real_client(transport=httpx.MockTransport(handler), **kwargs)

    monkeypatch.setattr(experimental.httpx, "AsyncClient", factory)


def test_tv_tiles_are_deduplicated_and_use_page_not_shelf_continuation():
    result = experimental.parse_home(tv_page())
    assert result["personalized"] is True and result["source"] == "experimental_tv"
    assert result["next_page_token"] == "next-home-page=="
    assert len(result["items"]) == 1
    item = result["items"][0]
    assert item["id"] == "abcdefghijk" and item["title"] == "Example TV video"
    assert item["channel"] == "Example channel" and item["duration_seconds"] == 3723
    assert item["thumbnail_url"] == "https://i.ytimg.com/vi/abcdefghijk/hqdefault.jpg"
    assert experimental.parse_home(tv_page(continuation=True))["items"] == result["items"]


def test_channel_identity_uses_only_canonical_linked_owner_not_name_or_unrelated_endpoint():
    channel_id = "UC" + "a" * 22
    data = tv_page()
    for node in experimental.walk(data):
        endpoint = node.get("browseEndpoint")
        if isinstance(endpoint, dict):
            endpoint["browseId"] = channel_id
    item = experimental.parse_home(data)["items"][0]
    assert item["channel_id"] == channel_id and item["channel_thumbnail_url"] is None
    card = {"videoId": "abcdefghijk", "title": "A video", "ownerText": {"simpleText": "Channel"},
            "navigationEndpoint": {"browseEndpoint": {"browseId": channel_id}}}
    assert experimental.video(card)["channel_id"] is None
    card["ownerText"] = {"runs": [{"text": "Channel", "navigationEndpoint": {
        "browseEndpoint": {"browseId": channel_id}}}]}
    card["channelThumbnailSupportedRenderers"] = {"channelThumbnailWithLinkRenderer": {
        "navigationEndpoint": {"browseEndpoint": {"browseId": channel_id}},
        "thumbnail": {"thumbnails": [{"url": "https://yt3.ggpht.com/avatar"}]},
    }}
    assert experimental.video(card)["channel_thumbnail_url"] == "https://yt3.ggpht.com/avatar"
    card["channelThumbnailSupportedRenderers"]["channelThumbnailWithLinkRenderer"][
        "navigationEndpoint"]["browseEndpoint"]["browseId"] = "UC" + "b" * 22
    assert experimental.video(card)["channel_thumbnail_url"] is None


def test_provider_publication_text_is_preserved_without_inventing_an_absolute_date():
    data = tv_page()
    for node in experimental.walk(data):
        if "tileRenderer" in node:
            node["tileRenderer"]["metadata"]["tileMetadataRenderer"]["publishedTimeText"] = {
                "runs": [{"text": " 3 hours"}, {"text": " ago\n"}],
            }
    item = experimental.parse_home(data)["items"][0]
    assert item["published_time_text"] == "3 hours ago"
    assert item["published_at"] is None


def test_publication_text_does_not_use_generic_metadata_and_is_bounded():
    card = {"videoId": "abcdefghijk", "title": "A video", "description": "2 hours ago"}
    assert experimental.video(card)["published_time_text"] is None
    card["publishedTimeText"] = {"simpleText": "x" * 100}
    assert experimental.video(card)["published_time_text"] == "x" * 80
    card["publishedTimeText"] = {"runs": [{"text": 42}]}
    assert experimental.video(card)["published_time_text"] is None
    card["publishedTimeText"] = {"simpleText": " \n\t\x00 "}
    assert experimental.video(card)["published_time_text"] is None


@pytest.mark.parametrize("context", [
    {}, {"mainAppWebResponseContext": {"loggedOut": True}},
    {"mainAppWebResponseContext": {"loggedOut": 0}},
    {"serviceTrackingParams": [{"params": [{"key": "logged_in", "value": "0"}]}]},
    {"mainAppWebResponseContext": {"loggedOut": True}, "serviceTrackingParams": [
        {"params": [{"key": "logged_in", "value": "1"}]},
    ]},
    {"mainAppWebResponseContext": {"loggedOut": False}, "serviceTrackingParams": [
        {"params": [{"key": "logged_in", "value": "0"}]},
    ]},
])
def test_video_items_alone_never_prove_account_home(context):
    data = tv_page()
    data["responseContext"] = context
    with pytest.raises(HTTPException, match="sign-in") as error:
        experimental.parse_home(data)
    assert error.value.status_code == 503


def test_explicit_web_auth_flag_and_untrusted_thumbnail_handling():
    data = tv_page()
    data["responseContext"] = {"mainAppWebResponseContext": {"loggedOut": False}}
    for node in experimental.walk(data):
        if "thumbnails" in node:
            node["thumbnails"] = [{"url": "https://private.example/secret"}]
    assert experimental.parse_home(data)["items"][0]["thumbnail_url"] is None


@pytest.mark.parametrize("mutation", ["malformed", "deep", "nodes", "token", "missing_container"])
def test_malformed_and_unbounded_provider_shapes_fail_closed(mutation):
    data = tv_page()
    if mutation == "malformed":
        data["contents"]["tvBrowseRenderer"]["content"]["sectionListRenderer"]["contents"] = "invalid"
    elif mutation == "deep":
        nested = {}
        data["ignored"] = nested
        for _ in range(experimental.MAX_DEPTH + 1):
            nested["child"] = {}
            nested = nested["child"]
    elif mutation == "nodes":
        data["ignored"] = [None] * experimental.MAX_NODES
    elif mutation == "token":
        section = data["contents"]["tvBrowseRenderer"]["content"]["sectionListRenderer"]
        section["continuations"][0]["nextContinuationData"]["continuation"] = "x" * 8193
    else:
        del data["contents"]
    with pytest.raises(HTTPException) as error:
        experimental.parse_home(data)
    assert error.value.status_code == 503


async def test_request_verifies_official_account_and_preserves_tv_client_on_pagination(settings, monkeypatch):
    youtube = adapter(settings)
    requests = []

    def handler(request):
        requests.append(request)
        assert str(request.url) == experimental.TV_URL
        assert request.method == "POST" and request.headers["Authorization"] == "Bearer short-lived"
        assert "cookie" not in request.headers and request.headers["x-youtube-client-name"] == "7"
        body = json.loads(request.content)
        assert body["context"]["client"]["clientName"] == "TVHTML5"
        assert body["context"]["client"]["clientVersion"] == experimental.TV_VERSION
        if len(requests) == 1:
            assert body["browseId"] == "default" and "continuation" not in body
        else:
            assert body["continuation"] == "next-home-page==" and "browseId" not in body
        return httpx.Response(200, json=tv_page(continuation=len(requests) > 1))

    mock_transport(monkeypatch, handler)
    first = await experimental.home(youtube, "short-lived")
    second = await experimental.home(youtube, "short-lived", first["next_page_token"])
    assert second["items"] == first["items"] and len(requests) == 2
    youtube.request.assert_awaited_with(
        "channels", {"part": "id", "mine": "true", "maxResults": 1}, "short-lived",
        account_required=True, client=ANY
    )


@pytest.mark.parametrize("status", [302, 400, 401, 403, 429, 500])
async def test_tv_rejections_are_sanitized_and_redirects_never_followed(settings, monkeypatch, status):
    calls = []

    def handler(request):
        calls.append(request)
        return httpx.Response(status, text="private-response-must-not-leak",
                              headers={"Location": "https://attacker.example/collect"})

    mock_transport(monkeypatch, handler)
    with pytest.raises(HTTPException) as error:
        await experimental.home(adapter(settings), "short-lived")
    assert error.value.status_code == (503 if status in (400, 401, 403) else 429 if status == 429 else 502)
    assert "private-response" not in error.value.detail and len(calls) == 1


@pytest.mark.parametrize("payload", [b"not-json-private-data", b"x" * (2 * 1024 * 1024 + 1)])
async def test_tv_response_byte_limit_and_invalid_json(settings, monkeypatch, payload):
    mock_transport(monkeypatch, lambda _request: httpx.Response(200, content=payload))
    with pytest.raises(HTTPException) as error:
        await experimental.home(adapter(settings), "short-lived")
    assert error.value.status_code == 503 and "private-data" not in error.value.detail


async def test_missing_or_rejected_official_oauth_never_reaches_tv(settings, monkeypatch):
    youtube = adapter(settings)
    calls = []
    mock_transport(monkeypatch, lambda request: calls.append(request))
    with pytest.raises(HTTPException) as missing:
        await experimental.home(youtube, "")
    assert missing.value.status_code == 401
    youtube.request.assert_not_awaited()
    youtube.request.side_effect = HTTPException(401, "Reconnect your account")
    with pytest.raises(HTTPException) as rejected:
        await experimental.home(youtube, "short-lived")
    assert rejected.value.status_code == 401 and not calls
    youtube.request.side_effect = None
    youtube.request.return_value = {"items": "invalid"}
    with pytest.raises(HTTPException) as no_account:
        await experimental.home(youtube, "short-lived")
    assert no_account.value.status_code == 503 and not calls


async def test_subscriptions_request_uses_authenticated_tv_client_and_fe_subscriptions(settings, monkeypatch):
    calls = []
    def handler(request):
        calls.append(json.loads(request.content))
        return httpx.Response(200, json=subscriptions_page())
    mock_transport(monkeypatch, handler)
    result = await experimental.subscriptions(adapter(settings), "short-lived")
    assert result["items"][0]["id"] == "abcdefghijk"
    assert calls[0]["browseId"] == "FEsubscriptions"
    assert calls[0]["context"]["client"]["clientName"] == "TVHTML5"


@pytest.mark.parametrize("authenticated", [True, False])
async def test_valid_viewer_without_owned_channel_still_requires_tv_auth(
    settings, monkeypatch, authenticated
):
    youtube = adapter(settings)
    youtube.request.return_value = {"items": []}
    page = tv_page()
    if not authenticated:
        page["responseContext"] = {}
    calls = []

    def handler(request):
        calls.append(request)
        return httpx.Response(200, json=page)

    mock_transport(monkeypatch, handler)
    if authenticated:
        assert (await experimental.home(youtube, "short-lived"))["personalized"] is True
    else:
        with pytest.raises(HTTPException) as error:
            await experimental.home(youtube, "short-lived")
        assert error.value.status_code == 503
    assert len(calls) == 1


def test_endpoint_is_private_flagged_and_does_not_echo_private_input(settings, monkeypatch):
    with TestClient(create_app(settings, start_workers=False)) as client:
        assert client.post("/api/v1/experimental/youtube/home", json={}).status_code == 401
        client.headers["Authorization"] = "Bearer " + settings.api_token
        assert client.post("/api/v1/experimental/youtube/home", json={}).status_code == 503
        assert client.get("/api/v1/config").json()["capabilities"]["experimental_home_feed"] is False
    configured = replace(settings, experimental_youtube_enabled=True)
    with TestClient(create_app(configured, start_workers=False)) as client:
        client.headers.update({"Authorization": "Bearer " + settings.api_token,
                               "X-YouTube-Access-Token": "short-lived"})
        fake = AsyncMock(return_value={"items": [], "source": "experimental_tv", "personalized": True})
        monkeypatch.setattr("app.main.experimental_home", fake)
        result = client.post("/api/v1/experimental/youtube/home", json={"page_token": "opaque=="})
        assert result.status_code == 200
        fake.assert_awaited_once_with(client.app.state.youtube, "short-lived", "opaque==")
        result = client.post("/api/v1/experimental/youtube/home", json={"page_token": "sensitive-" * 1000})
        assert result.status_code == 422 and "sensitive-" not in result.text
        caps = client.get("/api/v1/config").json()["capabilities"]
        assert caps["experimental_home_feed"] is True and caps["youtube_downloads"] is True
        assert caps["personalized_home_feed"] is False


def tv_subscription_tile(video_id):
    return {"tileRenderer": {
        "contentType": "TILE_CONTENT_TYPE_VIDEO",
        "contentId": video_id,
        "onSelectCommand": {"watchEndpoint": {"videoId": video_id}},
        "metadata": {"tileMetadataRenderer": {"title": {"simpleText": video_id}}},
    }}


def subscriptions_page(ids=("abcdefghijk",), continuation="opaque-sub-token==", *, continuation_page=False):
    grid = {"items": [tv_subscription_tile(video_id) for video_id in ids]}
    if continuation_page:
        result = {
            "continuationContents": {"tvSurfaceContentContinuation": {
                "content": {"gridRenderer": grid},
            }},
        }
    else:
        surface = {"content": {"gridRenderer": grid}}
        if continuation is not None:
            surface["continuation"] = {"reloadContinuationData": {"continuation": continuation}}
        result = {"contents": {"tvBrowseRenderer": {"content": {"tvSecondaryNavRenderer": {
            "sections": [{"tvSecondaryNavSectionRenderer": {"tabs": [
                {"tabRenderer": {"title": "Videos", "content": {"tvSurfaceContentRenderer": {
                    "content": {"gridRenderer": {"items": [tv_subscription_tile("wrongwrong1")]}}
                }}}},
                {"tabRenderer": {"title": "All", "content": {"tvSurfaceContentRenderer": surface}}},
            ]}}],
        }}}}}
    result["responseContext"] = {
        "mainAppWebResponseContext": {"loggedOut": False},
    }
    return result


def test_subscriptions_parser_uses_active_all_tab_and_keeps_provider_order():
    result = experimental.parse_subscriptions(subscriptions_page(("abcdefghijk", "bcdefghijkl")))
    assert [item["id"] for item in result["items"]] == ["abcdefghijk", "bcdefghijkl"]
    assert result["next_page_token"] == "opaque-sub-token=="
    assert result["source"] == "experimental_tv_subscriptions"


def test_subscriptions_parser_continuation_does_not_drop_or_dedupe_items():
    page = subscriptions_page(("abcdefghijk", "abcdefghijk"), continuation=None)
    result = experimental.parse_subscriptions(page)
    assert [item["id"] for item in result["items"]] == ["abcdefghijk", "abcdefghijk"]
    assert result["next_page_token"] is None


def test_subscriptions_parser_fails_closed_on_malformed_continuation_with_initial_contents():
    data = subscriptions_page()
    data["continuationContents"] = {"unexpected": {"truthy": True}}

    with pytest.raises(HTTPException) as error:
        experimental.parse_subscriptions(data)
    assert error.value.status_code == 503


def test_subscriptions_parser_rejects_non_list_continuations():
    data = subscriptions_page(continuation_page=True)
    data["continuationContents"]["tvSurfaceContentContinuation"]["continuations"] = {"unexpected": True}

    with pytest.raises(HTTPException) as error:
        experimental.parse_subscriptions(data)
    assert error.value.status_code == 503


def test_subscriptions_parser_reads_tv_surface_continuation_tiles():
    result = experimental.parse_subscriptions(subscriptions_page(
        ("abcdefghijk", "bcdefghijkl"), continuation_page=True,
    ))
    assert [item["id"] for item in result["items"]] == ["abcdefghijk", "bcdefghijkl"]
    assert result["next_page_token"] is None


@pytest.mark.parametrize("renderer,contents_key", [
    ("gridContinuation", "items"), ("sectionListContinuation", "contents"),
])
def test_subscriptions_current_direct_continuations_keep_page_tokens(renderer, contents_key):
    data = {
        "responseContext": {"mainAppWebResponseContext": {"loggedOut": False}},
        "continuationContents": {renderer: {
            contents_key: [tv_subscription_tile("abcdefghijk")],
            "continuations": [{"nextContinuationData": {"continuation": "next+page=="}}],
        }},
    }
    result = experimental.parse_subscriptions(data)
    assert [item["id"] for item in result["items"]] == ["abcdefghijk"]
    assert result["next_page_token"] == "next+page=="


@pytest.mark.parametrize("selected", [True, None])
def test_subscriptions_localized_active_tab_with_section_list(selected):
    data = subscriptions_page()
    tabs = data["contents"]["tvBrowseRenderer"]["content"]["tvSecondaryNavRenderer"][
        "sections"][0]["tvSecondaryNavSectionRenderer"]["tabs"]
    tab = tabs[1]["tabRenderer"]
    tab["title"] = "すべて"
    if selected is not None:
        tab["selected"] = selected
    # Other tabs often contain only a navigation endpoint until opened.
    tabs[0]["tabRenderer"].pop("content")
    surface = tab["content"]["tvSurfaceContentRenderer"]
    surface["content"] = {"sectionListRenderer": {
        "contents": [{"itemSectionRenderer": {"contents": [tv_subscription_tile("bcdefghijkl")]}}],
        "continuations": [{"nextContinuationData": {"continuation": "section-page"}}],
    }}
    result = experimental.parse_subscriptions(data)
    assert [item["id"] for item in result["items"]] == ["bcdefghijkl"]
    assert result["next_page_token"] == "section-page"


def test_home_accepts_normal_multi_shelf_pages_over_one_hundred_videos():
    data = tv_page()
    section = data["contents"]["tvBrowseRenderer"]["content"]["sectionListRenderer"]
    section["contents"] = [tv_subscription_tile(f"v{i:010}") for i in range(150)]
    result = experimental.parse_home(data)
    assert len(result["items"]) == 150
    assert result["next_page_token"] == "next-home-page=="


def test_home_never_reuses_initial_contents_after_malformed_continuation():
    data = tv_page()
    data["continuationContents"] = {"unknownContinuation": {"contents": []}}
    with pytest.raises(HTTPException) as error:
        experimental.parse_home(data)
    assert error.value.status_code == 503


async def test_subscriptions_continuation_page_extracts_token_and_requests_next_page(settings, monkeypatch):
    page_two_token = "opaque-page-two==/unchanged"
    page_three_token = "opaque-page-three==/unchanged"
    calls = []

    def handler(request):
        body = json.loads(request.content)
        calls.append(body)
        if len(calls) == 1:
            return httpx.Response(200, json=subscriptions_page(continuation=page_two_token))
        return httpx.Response(200, json={
            "responseContext": {"mainAppWebResponseContext": {"loggedOut": False}},
            "continuationContents": {"tvSurfaceContentContinuation": {
                "content": {"gridRenderer": {"items": [tv_subscription_tile("bcdefghijkl")]}},
                "continuations": [{"nextContinuationData": {"continuation": page_three_token}}],
            }},
        })

    mock_transport(monkeypatch, handler)
    youtube = adapter(settings)
    first = await experimental.subscriptions(youtube, "short-lived")
    second = await experimental.subscriptions(youtube, "short-lived", first["next_page_token"])

    assert first["next_page_token"] == page_two_token
    assert second["next_page_token"] == page_three_token
    assert [item["id"] for item in second["items"]] == ["bcdefghijkl"]
    assert calls[1]["continuation"] == page_two_token


@pytest.mark.parametrize("tabs", [[], [{"tabRenderer": {"title": "Videos"}}], [
    {"tabRenderer": {"title": "All"}}, {"tabRenderer": {"title": "All"}},
]])
def test_subscriptions_parser_fails_closed_without_exactly_one_all_tab(tabs):
    data = subscriptions_page()
    data["contents"]["tvBrowseRenderer"]["content"]["tvSecondaryNavRenderer"]["sections"][0][
        "tvSecondaryNavSectionRenderer"]["tabs"] = tabs
    with pytest.raises(HTTPException) as error:
        experimental.parse_subscriptions(data)
    assert error.value.status_code == 503


@pytest.mark.parametrize("data", [{}, {"error": {"code": 401}},
                                   {"responseContext": {"mainAppWebResponseContext": {"loggedOut": True}}}])
def test_subscriptions_invalid_or_unauthenticated_response_fails_closed(data):
    with pytest.raises(HTTPException) as error:
        experimental.parse_subscriptions(data)
    assert error.value.status_code == 503


@pytest.mark.parametrize("stage,status,reason", [
    ("official_probe", 401, "official_http_error"),
    ("official_probe", 403, "official_http_error"),
    ("tv_request", 401, "tv_http_rejected"),
    ("tv_request", 403, "tv_http_rejected"),
])
async def test_failure_diagnostics_identify_upstream_stage_without_private_data(
    settings, monkeypatch, caplog, stage, status, reason
):
    private_values = [
        "private-access-token", "private-continuation", "private-provider-message", "UCprivate-id",
    ]

    def handler(request):
        official = request.url.host == "www.googleapis.com"
        if official and stage != "official_probe":
            return httpx.Response(200, json={"items": [{"id": private_values[-1]}]})
        return httpx.Response(status, json={"error": {"message": private_values[2]}})

    mock_transport(monkeypatch, handler)
    with pytest.raises(HTTPException):
        await experimental.home(YouTube(settings), private_values[0], private_values[1])
    messages = [record.getMessage() for record in caplog.records if record.name == experimental.__name__]
    assert len(messages) == 1
    message = messages[0]
    assert f"stage={stage}" in message and f"reason={reason}" in message
    assert f"official_status={status if stage == 'official_probe' else 200}" in message
    assert f"tv_status={'unknown' if stage == 'official_probe' else status}" in message
    assert "auth=not_checked" in message
    assert all(value not in message for value in private_values)
    assert "https:" not in message and "Bearer" not in message


async def test_diagnostics_keep_raw_official_http_status_before_quota_mapping(settings, monkeypatch, caplog):
    mock_transport(monkeypatch, lambda _: httpx.Response(403, json={
        "error": {"errors": [{"reason": "quotaExceeded"}]},
    }))
    with pytest.raises(HTTPException) as error:
        await experimental.home(YouTube(settings), "private-access-token")
    assert error.value.status_code == 429
    assert "stage=official_probe" in caplog.text and "official_status=403" in caplog.text
    assert "private-access-token" not in caplog.text


@pytest.mark.parametrize("mutation,auth,reason", [
    ("logged_out", "logged_out", "auth_proof_missing"),
    ("missing_auth", "missing", "auth_proof_missing"),
    ("unsupported_container", "tracking", "home_container_missing"),
    ("invalid_json", "not_checked", "tv_json_invalid"),
])
async def test_parser_diagnostics_separate_auth_proof_and_known_shape(
    settings, monkeypatch, caplog, mutation, auth, reason
):
    data = tv_page()
    data["private-key-never-log"] = "private-content-never-log"
    if mutation == "logged_out":
        data["responseContext"] = {"mainAppWebResponseContext": {"loggedOut": True}}
    elif mutation == "missing_auth":
        data["responseContext"] = {}
    elif mutation == "unsupported_container":
        data["contents"] = {"unrecognized-private-renderer-name": {"videoId": "private-video-id"}}

    def handler(request):
        if request.url.host == "www.googleapis.com":
            return httpx.Response(200, json={"items": []})
        if mutation == "invalid_json":
            return httpx.Response(200, text="private-non-json-body")
        return httpx.Response(200, json=data)

    mock_transport(monkeypatch, handler)
    with pytest.raises(HTTPException) as error:
        await experimental.home(YouTube(settings), "private-access-token")
    assert error.value.status_code == 503
    assert error.value.headers[experimental.DIAGNOSTIC_HEADER] == reason
    message = next(record.getMessage() for record in caplog.records if record.name == experimental.__name__)
    assert "stage=tv_parse" in message and "official_status=200" in message and "tv_status=200" in message
    assert f"auth={auth}" in message and f"reason={reason}" in message
    shape = "not_checked" if mutation == "invalid_json" else (
        "contents_other" if mutation == "unsupported_container" else "tv_section_list"
    )
    assert f"shape={shape}" in message
    for private in ("private-key", "private-content", "private-video", "private-access", "private-non-json",
                    "unrecognized-private", "Example TV video", "Example channel", "next-home-page"):
        assert private not in message


async def test_transport_failure_diagnostic_omits_exception_text_and_url(settings, monkeypatch, caplog):
    def handler(request):
        if request.url.host == "www.googleapis.com":
            return httpx.Response(200, json={"items": []})
        raise httpx.ReadTimeout("private-provider-detail", request=request)

    mock_transport(monkeypatch, handler)
    with pytest.raises(HTTPException) as error:
        await experimental.home(YouTube(settings), "private-access-token")
    assert error.value.status_code == 502
    assert "stage=tv_request" in caplog.text and "reason=timeout" in caplog.text
    assert "private-provider-detail" not in caplog.text and "private-access-token" not in caplog.text


def test_diagnostic_header_does_not_accept_arbitrary_values():
    error = experimental.unsupported("private-content-never-log")
    assert error.headers[experimental.DIAGNOSTIC_HEADER] == "unsupported_shape"
    assert "private-content" not in str(error)
