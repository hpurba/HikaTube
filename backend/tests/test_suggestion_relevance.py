from __future__ import annotations

from datetime import UTC, datetime
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from fastapi import HTTPException

from app.db import Database
from app.recommendations import Group, Recommendations, interleave
from app.youtube import YouTube, suggestion_query, suggestion_score

CURRENT = "abcdefghijk"
FIRST = "bcdefghijkl"
SECOND = "cdefghijklm"


def video(identifier: str, title: str, **snippet) -> dict:
    return {"id": identifier, "snippet": {"title": title, **snippet}}


@pytest.mark.parametrize("source,target", [
    ("The Physics of Ocean Waves", "Wave physics"),
    ("The Physics of Ocean Waves", "Ocean waves explained"),
    ("I tried something new and it completely changed my workflow — Nintendo Switch 2",
     "Nintendo Switch 2 hardware teardown"),
    ("Apple Vision Pro review", "Vision Pro teardown"),
    ("Do not buy expensive Apple Vision Pro", "Apple Vision Pro teardown"),
    ("Kubernetes", "Kubernetes networking"),
    ("BattleBots", "BattleBots championship"),
    ("Ｆｕｓｉｏｎ Reactor", "fusion reactor engineering"),
    ("Cafe\u0301 astronomy", "Café astronomy lecture"),
    ("人生のメリーゴーランド - 久石譲", "久石譲 人生のメリーゴーランド ピアノ"),
    ("久石譲", "久石譲 ピアノ"),
])
def test_specific_subjects_and_name_variants_qualify(source, target):
    assert suggestion_score(video(CURRENT, source), video(FIRST, target)) > 0


@pytest.mark.parametrize("source,target", [
    ("The Physics of Ocean Waves", "Physics of black holes"),
    ("The Physics of Ocean Waves", "Ocean cruise travel"),
    ("Apple Vision Pro review", "Apple orchard harvest"),
    ("Apple Vision Pro review", "Apple iPhone review"),
    ("Apple Vision Pro review", "Vision therapy exercises"),
    ("Apple Vision Pro review", "Vision guide for pro athletes"),
    ("The best tech review — Apple Vision Pro", "The best tech review — Samsung Galaxy"),
    ("The future of technology — fusion reactors", "The future of technology — social media"),
    ("Kubernetes networking tutorial", "Sourdough baking tutorial"),
    ("AI", "AI daily news"),
    ("Official video 4K", "Official video 4K"),
    ("Not EVERYTHING Is Ridiculously Expensive", "Our Most Expensive Fails EVER | 100% NOT FUNNY"),
    ("Not EVERYTHING Is Ridiculously Expensive", "You're Not Broke. Your Life Is Too Expensive"),
    ("Do not buy expensive Apple Vision Pro", "Do not buy expensive Samsung Galaxy"),
    ("人生のメリーゴーランド - 久石譲", "人生相談 ラーメンの作り方"),
])
def test_shared_generic_words_or_ambiguous_single_matches_do_not_qualify(source, target):
    assert suggestion_score(video(CURRENT, source), video(FIRST, target)) == 0


def test_metadata_and_same_creator_cannot_make_an_unrelated_title_eligible():
    source = video(CURRENT, "Kubernetes networking", channelId="same-channel", categoryId="28")
    candidate = video(
        FIRST, "Sourdough baking", channelId="same-channel", categoryId="28",
        tags=["Kubernetes", "networking"],
        description="Baking today.\n\nSubscribe for Kubernetes networking and other tech videos.",
    )
    assert suggestion_score(source, candidate) == 0


@pytest.mark.parametrize("field,value", [("title", None), ("title", 42), ("tags", None), ("tags", 42)])
def test_optional_malformed_metadata_never_crashes_relevance(field, value):
    candidate = video(FIRST, "Kubernetes networking", **({field: value} if field != "title" else {}))
    candidate["snippet"][field] = value
    score = suggestion_score(video(CURRENT, "Kubernetes networking"), candidate)
    assert score >= 0
    if field == "title":
        assert score == 0


def test_query_keeps_topic_at_title_tail_and_strips_search_operators():
    query = suggestion_query(
        "I tried something new and it completely changed my workflow — Nintendo Switch 2", "Creator",
    )
    assert "Nintendo Switch 2" in query
    long_query = suggestion_query(
        "Ocean waves water deep sea current coast beach wind tide ship marine science study Nintendo Switch",
        "",
    )
    assert "Ocean" in long_query and long_query.endswith("Nintendo Switch")
    assert len(long_query) <= 180
    assert suggestion_query("Ocean | -waves #physics", "Creator") == "Ocean waves physics"


@pytest.mark.parametrize("title", [
    "Official video 4K", "Full documentary", "Official podcast",
    "Not EVERYTHING Is Ridiculously Expensive", "Not cheap or affordable", "Never expensive",
])
async def test_generic_only_seed_is_empty_cached_and_does_not_search(settings, monkeypatch, title):
    youtube = YouTube(settings)
    request = AsyncMock(return_value={"items": [video(CURRENT, title, channelTitle="Creator")]})
    monkeypatch.setattr(youtube, "request", request)
    first = await youtube.suggestions(CURRENT, "viewer")
    assert first["items"] == [] and first["next_page_token"] is None
    assert await youtube.suggestions(CURRENT, "viewer") == first
    assert request.await_count == 1
    assert request.call_args.args[0] == "videos"


@pytest.mark.parametrize("stage", [0, 1, 2])
async def test_malformed_provider_item_lists_fail_readably_without_caching(settings, monkeypatch, stage):
    youtube = YouTube(settings)
    responses = [
        {"items": [video(CURRENT, "Kubernetes networking")]},
        {"items": [{"id": {"videoId": FIRST}}]},
        {"items": [video(FIRST, "Kubernetes networking")]},
    ]
    responses[stage] = {"items": None}
    request = AsyncMock(side_effect=responses)
    monkeypatch.setattr(youtube, "request", request)
    with pytest.raises(HTTPException) as error:
        await youtube.suggestions(CURRENT, "viewer")
    assert error.value.status_code == 502
    assert request.await_count == stage + 1
    assert not youtube._suggestion_pages


async def test_equal_relevance_retains_provider_order_with_one_search_and_hydration(settings, monkeypatch):
    youtube = YouTube(settings)
    request = AsyncMock(side_effect=[
        {"items": [video(CURRENT, "Ocean waves")]},
        {"items": [{"id": {"videoId": SECOND}}, {"id": {"videoId": FIRST}}]},
        {"items": [video(FIRST, "Ocean waves"), video(SECOND, "Ocean waves")]},
    ])
    monkeypatch.setattr(youtube, "request", request)
    result = await youtube.suggestions(CURRENT, "viewer")
    assert [item["id"] for item in result["items"]] == [SECOND, FIRST]
    assert [call.args[0] for call in request.call_args_list] == ["videos", "search", "videos"]


async def test_unrelated_only_page_keeps_cursor_without_auto_filling(settings, monkeypatch):
    youtube = YouTube(settings)
    request = AsyncMock(side_effect=[
        {"items": [video(CURRENT, "Kubernetes networking")]},
        {"items": [{"id": {"videoId": FIRST}}], "nextPageToken": "opaque+next=="},
        {"items": [video(FIRST, "Sourdough baking")]},
        {"items": [video(CURRENT, "Kubernetes networking")]},
        {"items": [{"id": {"videoId": SECOND}}]},
        {"items": [video(SECOND, "Kubernetes networking guide")]},
    ])
    monkeypatch.setattr(youtube, "request", request)
    first = await youtube.suggestions(CURRENT, "viewer")
    assert first["items"] == [] and first["next_page_token"]
    assert request.await_count == 3, "Filtering cannot silently spend another search to fill the page."
    second = await youtube.suggestions(CURRENT, "viewer", first["next_page_token"])
    assert [item["id"] for item in second["items"]] == [SECOND]
    assert request.call_args_list[4].args[1]["pageToken"] == "opaque+next=="
    assert request.await_count == 6


@pytest.mark.parametrize("title", ["Official video 4K", "Not EVERYTHING Is Ridiculously Expensive"])
async def test_generic_provider_topic_stays_empty_without_spending_more_quota_on_feed_refresh(
    settings, monkeypatch, title,
):
    youtube = YouTube(settings)
    service = Recommendations(Database(settings.data_dir), youtube)
    item = service.db.add(f"https://www.youtube.com/watch?v={CURRENT}", CURRENT,
                          "Ocean waves", 200, initial_status="ready")
    service.db.record_playback(item["id"], "started", datetime.now(UTC))
    before = service.db.list()
    clock = [100.0]
    monkeypatch.setattr("app.recommendations.time", SimpleNamespace(monotonic=lambda: clock[0]))
    monkeypatch.setattr("app.youtube.time", SimpleNamespace(monotonic=lambda: clock[0]))
    request = AsyncMock(return_value={"items": [video(CURRENT, title)]})
    monkeypatch.setattr(youtube, "request", request)
    try:
        first = await service.feed()
        assert first["items"] == [] and first["empty_reason"] == "no_unwatched_results"
        assert not first["partial"]
        # Both the feed snapshot and direct suggestions page expire here, but
        # an empty topic remains reusable for an hour like a nonempty topic.
        clock[0] += 601
        refreshed = await service.feed()
        assert refreshed["items"] == [] and not refreshed["partial"]
        assert request.await_count == 1
        assert service.db.list() == before
    finally:
        await service.close()


@pytest.mark.parametrize("marker", ["#shorts", "#ytshorts", "#YouTubeShorts", "#YTSHORTS"])
async def test_explicit_title_shorts_aliases_are_filtered_before_ranking(settings, monkeypatch, marker):
    youtube = YouTube(settings)
    request = AsyncMock(side_effect=[
        {"items": [video(CURRENT, "Ocean waves")]},
        {"items": [{"id": {"videoId": FIRST}}, {"id": {"videoId": SECOND}}]},
        {"items": [video(FIRST, f"Ocean waves {marker}"),
                   {**video(SECOND, "Ocean waves #shortstory"),
                    "contentDetails": {"duration": "PT30S"}}]},
    ])
    monkeypatch.setattr(youtube, "request", request)
    result = await youtube.suggestions(CURRENT, "viewer")
    assert [item["id"] for item in result["items"]] == [SECOND]


@pytest.mark.parametrize("marker", ["#ytshorts", "#YouTubeShorts"])
def test_for_you_final_filter_also_excludes_explicit_shorts_aliases(marker):
    items, basis = interleave([Group("watch_activity", [
        {"id": FIRST, "title": f"Ocean waves {marker}"},
        {"id": SECOND, "title": "Ocean waves", "duration_seconds": 30},
    ], [])], set())
    assert [item["id"] for item in items] == [SECOND]
    assert basis == ["watch_activity"]
