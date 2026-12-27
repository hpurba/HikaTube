from __future__ import annotations

import socket

import httpx
import pytest

from app.db import Database
from app.media import MediaWorker


async def test_public_download_pins_address_and_preserves_tls_hostname(
    public_settings, monkeypatch, tmp_path
):
    monkeypatch.setattr(
        socket,
        "getaddrinfo",
        lambda *_args, **_kwargs: [
            (socket.AF_INET, 1, 6, "", ("8.8.8.8", 443)),
        ],
    )
    seen = []

    def handler(request):
        seen.append(request)
        return httpx.Response(200, content=b"public media fixture")

    original_client = httpx.AsyncClient
    monkeypatch.setattr(
        httpx,
        "AsyncClient",
        lambda **kwargs: original_client(
            transport=httpx.MockTransport(handler),
            **kwargs,
        ),
    )
    db = Database(public_settings.data_dir)
    item = db.add("https://media.example.org/media.mp4", "local_fixture", "Fixture", 200)
    output = tmp_path / "download.mp4"
    await MediaWorker(db, public_settings).direct(item, output)
    assert output.read_bytes() == b"public media fixture"
    assert seen[0].url.host == "8.8.8.8"
    assert seen[0].headers["host"] == "media.example.org"
    assert seen[0].extensions["sni_hostname"] == "media.example.org"


async def test_dns_rebinding_between_validation_and_connection_is_rejected(
    public_settings, monkeypatch, tmp_path
):
    resolutions = iter(["8.8.8.8", "127.0.0.1"])
    monkeypatch.setattr(
        socket,
        "getaddrinfo",
        lambda *_args, **_kwargs: [
            (socket.AF_INET, 1, 6, "", (next(resolutions), 443)),
        ],
    )
    db = Database(public_settings.data_dir)
    item = db.add("https://media.example.org/media.mp4", "local_fixture", "Fixture", 200)
    with pytest.raises(ValueError, match="private address"):
        await MediaWorker(db, public_settings).direct(item, tmp_path / "must-not-exist.mp4")
    assert not (tmp_path / "must-not-exist.mp4").exists()
