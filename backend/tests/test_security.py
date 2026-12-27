from __future__ import annotations

import socket
from dataclasses import replace

import pytest
from fastapi import HTTPException

from app.security import require_public_dns, validate_source, youtube_id
from app.settings import Settings


@pytest.mark.parametrize(
    "url",
    [
        "file:///etc/passwd",
        "ftp://media.example.org/a.mp4",
        "https://media.example.org.evil.org/a.mp4",
        "https://user:password@media.example.org/a.mp4",
        "https://127.0.0.1/a.mp4",
        "http://169.254.169.254/latest/meta-data",
        "https://media.example.org:4443/a.mp4",
        "https://media.example.org/a.mp4?token=secret",
        "https://media.example.org/a.mp4#fragment",
        "https://media.example.org:invalid/a.mp4",
    ],
)
def test_rejects_unsafe_sources(url, public_settings):
    with pytest.raises(HTTPException):
        validate_source(url, public_settings)


@pytest.mark.parametrize("address", ["127.0.0.1", "10.0.0.1", "169.254.169.254", "::1", "192.168.1.12"])
async def test_rejects_private_dns(address, monkeypatch, public_settings):
    monkeypatch.setattr(
        socket, "getaddrinfo", lambda *_args, **_kwargs: [(socket.AF_INET, 1, 6, "", (address, 443))]
    )
    with pytest.raises(ValueError, match="public"):
        await require_public_dns("https://media.example.org/video.mp4", public_settings)


def test_youtube_approval_is_independent_and_canonicalizes(settings):
    url = "https://youtu.be/abcdefghijk?t=60"
    assert youtube_id(url) == "abcdefghijk"
    with pytest.raises(HTTPException, match="422"):
        validate_source(url, settings)
    configured = replace(settings, youtube_downloads_approved=True)
    assert validate_source(url, configured) == ("https://www.youtube.com/watch?v=abcdefghijk", "abcdefghijk")
    assert youtube_id("https://youtube.com.evil.org/watch?v=abcdefghijk") is None


def test_experimental_youtube_is_explicit_and_does_not_claim_platform_approval(settings, monkeypatch):
    url = "https://youtu.be/abcdefghijk?t=60"
    assert settings.experimental_youtube_enabled is False
    with pytest.raises(HTTPException) as rejected:
        validate_source(url, settings)
    assert "disabled" in rejected.value.detail
    assert "approval" not in rejected.value.detail
    configured = replace(settings, experimental_youtube_enabled=True)
    assert configured.youtube_downloads_approved is False
    assert validate_source(url, configured) == ("https://www.youtube.com/watch?v=abcdefghijk", "abcdefghijk")
    monkeypatch.setenv("HIKATUBE_EXPERIMENTAL_YOUTUBE_ENABLED", "true")
    enabled = Settings.from_env().experimental_youtube_enabled
    assert enabled is True
    monkeypatch.delenv("HIKATUBE_EXPERIMENTAL_YOUTUBE_ENABLED")
    enabled = Settings.from_env().experimental_youtube_enabled
    assert enabled is False


def test_rejects_weak_or_reused_secrets(settings):
    with pytest.raises(ValueError):
        replace(settings, api_token="short").validate()
    with pytest.raises(ValueError):
        replace(settings, stream_secret=settings.api_token).validate()
