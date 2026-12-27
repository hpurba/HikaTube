from __future__ import annotations

import asyncio
import json
import socket
import time
from dataclasses import replace
from types import SimpleNamespace
from unittest.mock import AsyncMock
from urllib.parse import parse_qs, urlsplit

import httpx
import pytest
from fastapi import HTTPException
from fastapi.testclient import TestClient
from starlette.requests import ClientDisconnect

from app import previews
from app.main import create_app
from app.previews import Preview, PreviewService, checked_range, pinned_source, validate_url
from app.security import sign_stream

VIDEO = "abcdefghijk"
SOURCE = "https://r1---sn-test.googlevideo.com/videoplayback?secret=ephemeral"


def metadata(video_id=VIDEO):
    return {"id": video_id, "url": SOURCE, "height": 360, "fps": 30, "vcodec": "avc1.4d401e",
            "acodec": "none", "ext": "mp4", "protocol": "https", "is_live": False}


class Bytes(httpx.AsyncByteStream):
    def __init__(self, data):
        self.data = data
        self.closed = False

    async def __aiter__(self):
        for index in range(0, len(self.data), 8192):
            yield self.data[index:index + 8192]

    async def aclose(self):
        self.closed = True


def transport_for(monkeypatch, service, data=b"0123456789", *, overrides=None, status=206):
    requests, streams = [], []

    async def dns(host, port, **kwargs):
        assert host == "r1---sn-test.googlevideo.com" and port == 443
        return [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("8.8.8.8", 443))]

    monkeypatch.setattr(asyncio.get_running_loop(), "getaddrinfo", dns)

    def handler(request):
        requests.append(request)
        assert request.url.host == "8.8.8.8"
        assert request.headers["host"] == "r1---sn-test.googlevideo.com"
        assert request.extensions["sni_hostname"] == "r1---sn-test.googlevideo.com"
        assert request.headers["accept-encoding"] == "identity"
        assert "authorization" not in request.headers and "cookie" not in request.headers
        start, end = map(int, request.headers["range"][6:].split("-"))
        body = Bytes(data[start:end + 1])
        streams.append(body)
        headers = {"Content-Range": f"bytes {start}-{end}/{len(data)}",
                   "Content-Length": str(end - start + 1), "Content-Type": "video/mp4",
                   "Set-Cookie": "must-not-forward", "Location": "https://unsafe.invalid"}
        headers.update(overrides or {})
        return httpx.Response(status, headers=headers, stream=body)

    monkeypatch.setattr(service, "client", lambda: httpx.AsyncClient(
        transport=httpx.MockTransport(handler), trust_env=False, follow_redirects=False))
    return requests, streams


@pytest.fixture
def service(settings):
    return PreviewService(replace(settings, experimental_youtube_enabled=True))


@pytest.mark.parametrize("url", [
    "http://r1.googlevideo.com/video", "https://googlevideo.com/video", "https://googlevideo.com.evil/video",
    "https://r1.googlevideo.com@127.0.0.1/video", "https://user:pass@r1.googlevideo.com/video",
    "https://r1.googlevideo.com:444/video", "https://127.0.0.1/video", "file:///video.mp4",
    "https://r1.googlevideo.com/video#fragment", "https://r1.googlevideo.com/white space",
])
def test_preview_source_only_accepts_plain_https_googlevideo_subdomains(url):
    with pytest.raises(ValueError):
        validate_url(url)
    assert validate_url(SOURCE) == SOURCE


@pytest.mark.parametrize("addresses", [["127.0.0.1"], ["8.8.8.8", "10.0.0.1"], ["::1"], []])
async def test_dns_rebinding_private_or_mixed_answers_are_refused(monkeypatch, addresses):
    resolver = AsyncMock(return_value=[(socket.AF_INET, socket.SOCK_STREAM, 6, "", (item, 443))
                                       for item in addresses])
    monkeypatch.setattr(asyncio.get_running_loop(), "getaddrinfo", resolver)
    with pytest.raises(ValueError):
        await pinned_source(SOURCE)


async def test_preview_resolution_is_deduplicated_cached_and_one_byte_only(service, monkeypatch):
    extract = AsyncMock(return_value=metadata())
    monkeypatch.setattr(previews, "extract_preview", extract)
    requests, streams = transport_for(monkeypatch, service)
    first, second = await asyncio.gather(service.resolve(VIDEO), service.resolve(VIDEO))
    third = await service.resolve(VIDEO)
    assert first is second is third and first.size == 10
    assert first.expires <= int(time.time()) + 300
    assert extract.await_count == 1 and len(requests) == 1
    assert requests[0].headers["range"] == "bytes=0-0" and streams[0].closed
    assert not service.resolutions


@pytest.mark.parametrize("changes", [{"acodec": "mp4a"}, {"height": 720}, {"fps": 60},
    {"protocol": "m3u8_native"}, {"vcodec": "vp9"}, {"is_live": True}, {"url": "https://evil.invalid"}])
async def test_non_preview_formats_are_rejected_before_network(service, monkeypatch, changes):
    monkeypatch.setattr(previews, "extract_preview", AsyncMock(return_value=metadata() | changes))
    probe = AsyncMock()
    monkeypatch.setattr(service, "_probe", probe)
    with pytest.raises(HTTPException) as exc:
        await service.resolve(VIDEO)
    assert exc.value.status_code == 503 and "evil" not in exc.value.detail
    probe.assert_not_awaited()
    assert not service.cache


@pytest.mark.parametrize("headers,status", [
    ({"Content-Range": "bytes 1-1/10"}, 206), ({"Content-Range": "bytes 0-0/*"}, 206),
    ({"Content-Length": "10"}, 206), ({"Content-Encoding": "gzip"}, 206),
    ({"Content-Type": "text/html"}, 206), ({}, 302), ({}, 200),
])
async def test_probe_rejects_redirects_wrong_ranges_and_encoded_non_mp4_bodies(
    service, monkeypatch, headers, status,
):
    monkeypatch.setattr(previews, "extract_preview", AsyncMock(return_value=metadata()))
    requests, streams = transport_for(monkeypatch, service, overrides=headers, status=status)
    with pytest.raises(HTTPException) as exc:
        await service.resolve(VIDEO)
    assert exc.value.status_code == 503 and len(requests) == 1 and streams[0].closed


async def test_canceling_one_waiter_keeps_shared_resolution_then_last_cancel_stops_it(service, monkeypatch):
    started, finish, canceled = asyncio.Event(), asyncio.Event(), asyncio.Event()

    async def extract(_video):
        started.set()
        try:
            await finish.wait()
            return metadata()
        finally:
            canceled.set()

    monkeypatch.setattr(previews, "extract_preview", extract)
    monkeypatch.setattr(service, "_probe", AsyncMock(return_value=10))
    first = asyncio.create_task(service.resolve(VIDEO))
    second = asyncio.create_task(service.resolve(VIDEO))
    await started.wait()
    first.cancel()
    with pytest.raises(asyncio.CancelledError):
        await first
    assert not canceled.is_set()
    second.cancel()
    with pytest.raises(asyncio.CancelledError):
        await second
    assert canceled.is_set() and not service.resolutions and not service.cache


async def test_http_disconnect_cancels_its_pending_resolution(service, monkeypatch):
    started, canceled = asyncio.Event(), asyncio.Event()

    async def extract(_video):
        started.set()
        try:
            await asyncio.Event().wait()
        finally:
            canceled.set()

    async def disconnected():
        await started.wait()
        return True

    monkeypatch.setattr(previews, "extract_preview", extract)
    with pytest.raises(HTTPException) as exc:
        await service.resolve_connected(VIDEO, disconnected)
    assert exc.value.status_code == 499 and canceled.is_set()
    assert not service.resolutions and not service.cache


async def test_disabled_previews_do_not_start_an_extractor(settings, monkeypatch):
    service = PreviewService(settings)
    extract = AsyncMock()
    monkeypatch.setattr(previews, "extract_preview", extract)
    with pytest.raises(HTTPException) as exc:
        await service.resolve(VIDEO)
    assert exc.value.status_code == 503
    extract.assert_not_awaited()


async def test_extraction_concurrency_is_two_and_cache_is_bounded(service, monkeypatch):
    active, maximum = 0, 0

    async def extract(video_id):
        nonlocal active, maximum
        active += 1
        maximum = max(maximum, active)
        await asyncio.sleep(0)
        active -= 1
        return metadata(video_id)

    monkeypatch.setattr(previews, "extract_preview", extract)
    monkeypatch.setattr(service, "_probe", AsyncMock(return_value=10))
    for batch in range(0, 36, 3):
        await asyncio.gather(*(service.resolve(f"v{value:010d}") for value in range(batch, batch + 3)))
    assert maximum == 2 and len(service.cache) == 32
    assert "v0000000000" not in service.cache and not service.resolutions


async def test_stream_uses_exact_ranges_allowlisted_headers_and_closes_on_cancel(service, monkeypatch):
    data = b"x" * (256 * 1024)
    service.cache[VIDEO] = Preview(SOURCE, len(data), int(time.time()) + 60)
    requests, streams = transport_for(monkeypatch, service, data=data)
    response = await service.stream(VIDEO, "bytes=0-")
    assert response.status_code == 206
    assert response.headers["content-range"] == f"bytes 0-{len(data) - 1}/{len(data)}"
    assert "set-cookie" not in response.headers and "location" not in response.headers
    assert await anext(response.body_iterator) == b"x" * (64 * 1024)
    await response.body_iterator.aclose()
    assert streams[0].closed and service.stream_slots._value == 4
    assert requests[0].headers["range"] == f"bytes=0-{len(data) - 1}"


async def test_disconnect_before_response_start_still_closes_upstream_and_releases_slot(service, monkeypatch):
    service.cache[VIDEO] = Preview(SOURCE, 10, int(time.time()) + 60)
    _, streams = transport_for(monkeypatch, service)
    response = await service.stream(VIDEO, "bytes=0-3")

    async def disconnected_send(_message):
        raise OSError("Client disconnected")

    with pytest.raises(ClientDisconnect):
        await response({"type": "http", "asgi": {"spec_version": "2.4"}}, AsyncMock(), disconnected_send)
    assert streams[0].closed and service.stream_slots._value == 4


async def test_head_suffix_invalid_range_and_expired_preview_do_not_extract_or_fetch(service, monkeypatch):
    service.cache[VIDEO] = Preview(SOURCE, 10, int(time.time()) + 60)
    client = AsyncMock()
    monkeypatch.setattr(service, "client", client)
    head = await service.stream(VIDEO, "bytes=-3", head=True)
    assert head.status_code == 206 and head.headers["content-range"] == "bytes 7-9/10"
    assert head.headers["content-length"] == "3"
    with pytest.raises(HTTPException) as exc:
        await service.stream(VIDEO, "bytes=100-101")
    assert exc.value.status_code == 416
    with pytest.raises(HTTPException) as exc:
        await service.stream(VIDEO, "bytes=" + "9" * 5000 + "-")
    assert exc.value.status_code == 416
    service.cache[VIDEO] = Preview(SOURCE, 10, int(time.time()) - 1)
    with pytest.raises(HTTPException) as exc:
        await service.stream(VIDEO, None)
    assert exc.value.status_code == 410
    client.assert_not_called()


async def test_stream_rejects_changed_upstream_body_and_releases_slot(service, monkeypatch):
    service.cache[VIDEO] = Preview(SOURCE, 10, int(time.time()) + 60)
    _, streams = transport_for(monkeypatch, service, overrides={"Content-Encoding": "gzip"})
    with pytest.raises(HTTPException) as exc:
        await service.stream(VIDEO, "bytes=0-3")
    assert exc.value.status_code == 503
    assert streams[0].closed and service.stream_slots._value == 4 and not service.cache


def test_signed_preview_routes_are_namespaced_private_and_do_not_mutate_queue(settings, monkeypatch):
    configured = replace(settings, experimental_youtube_enabled=True)
    with TestClient(create_app(configured, start_workers=False)) as client:
        client.headers["Authorization"] = f"Bearer {settings.api_token}"
        service = client.app.state.previews
        preview = Preview(SOURCE, 10, int(time.time()) + 60)
        service.cache[VIDEO] = preview
        monkeypatch.setattr(service, "resolve", AsyncMock(return_value=preview))
        before = client.app.state.db.list()
        ticket = client.post(f"/api/v1/videos/{VIDEO}/preview", json={})
        assert ticket.status_code == 200
        assert "googlevideo" not in ticket.text and "ephemeral" not in ticket.text
        url = ticket.json()["url"]
        client.headers.pop("Authorization")
        head = client.head(url, headers={"Range": "bytes=2-5"})
        assert head.status_code == 206 and head.headers["content-length"] == "4"
        assert head.headers["cache-control"] == "no-store"
        expires = int(parse_qs(urlsplit(url).query)["expires"][0])
        wrong = sign_stream(VIDEO, expires, settings.stream_secret)
        wrong_url = f"/api/v1/previews/{VIDEO}/stream?expires={expires}&signature={wrong}"
        assert client.head(wrong_url).status_code == 401
        assert client.post(f"/api/v1/videos/{VIDEO}/preview", json={}).status_code == 401
        assert client.app.state.db.list() == before
        assert not list(client.app.state.db.media_root.iterdir())


def test_ready_queue_preview_reuses_file_without_resolution_or_watch_events(client, ready, monkeypatch):
    item, content = ready()
    with client.app.state.db.connect() as connection:
        connection.execute("UPDATE queue SET video_id = ? WHERE id = ?", (VIDEO, item["id"]))
    before = client.app.state.db.list()
    resolve = AsyncMock()
    monkeypatch.setattr(client.app.state.previews, "resolve", resolve)
    result = client.post(f"/api/v1/videos/{VIDEO}/preview", json={})
    assert result.status_code == 200 and f"/queue/{item['id']}/stream?" in result.json()["url"]
    assert client.get(result.json()["url"], headers={"Range": "bytes=0-3"}).content == content[:4]
    assert client.app.state.db.list() == before
    resolve.assert_not_awaited()


async def test_metadata_subprocess_is_skip_download_bounded_and_has_no_credential_environment(monkeypatch):
    reader = asyncio.StreamReader()
    reader.feed_data(json.dumps(metadata()).encode())
    reader.feed_eof()
    process = SimpleNamespace(stdout=reader, wait=AsyncMock(), returncode=0)
    spawn = AsyncMock(return_value=process)
    terminate = AsyncMock()
    monkeypatch.setattr(asyncio, "create_subprocess_exec", spawn)
    monkeypatch.setattr(previews, "terminate", terminate)
    monkeypatch.setenv("SECRET_TEST_TOKEN", "must-not-reach-extractor")
    assert (await previews.extract_preview(VIDEO))["id"] == VIDEO
    args = spawn.call_args.args
    assert "--skip-download" in args and "--dump-single-json" in args
    assert "--no-remote-components" in args and "--no-plugin-dirs" in args
    assert "--no-cache-dir" in args and "--ignore-config" in args
    assert "--cookies" not in args and "--output" not in args and "--write-subs" not in args
    assert "SECRET_TEST_TOKEN" not in spawn.call_args.kwargs["env"]
    terminate.assert_awaited_once_with(process)
    reader = asyncio.StreamReader()
    reader.feed_data(b"x" * (previews.MAX_METADATA_BYTES + 1))
    reader.feed_eof()
    process.stdout = reader
    with pytest.raises(ValueError):
        await previews.extract_preview(VIDEO)
    assert terminate.await_count == 2


async def test_metadata_timeout_terminates_the_process(monkeypatch):
    process = SimpleNamespace(stdout=asyncio.StreamReader(), wait=AsyncMock(), returncode=None)
    monkeypatch.setattr(asyncio, "create_subprocess_exec", AsyncMock(return_value=process))
    terminate = AsyncMock()
    monkeypatch.setattr(previews, "terminate", terminate)
    monkeypatch.setattr(previews, "RESOLVE_SECONDS", 0.01)
    with pytest.raises(TimeoutError):
        await previews.extract_preview(VIDEO)
    terminate.assert_awaited_once_with(process)


def test_stream_range_rejects_changed_size():
    response = httpx.Response(206, headers={"Content-Range": "bytes 2-3/11", "Content-Length": "2",
                                            "Content-Type": "video/mp4"})
    with pytest.raises(ValueError):
        checked_range(response, 2, 3, 10)
