from __future__ import annotations

import os
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urlparse


def flag(name: str, default: bool = False) -> bool:
    return os.getenv(name, str(default)).strip().lower() in {"true", "1", "yes"}


def secret(name: str) -> str:
    """Load environment or a Docker secret, never display its value."""
    path = os.getenv(name + "_FILE")
    if path:
        return Path(path).read_text().strip()
    return os.getenv(name, "").strip()


@dataclass(frozen=True)
class Settings:
    api_token: str
    stream_secret: str
    data_dir: Path = Path("./data")
    storage_id: str = ""
    public_base_url: str = ""
    downloads_enabled: bool = False
    youtube_downloads_approved: bool = False
    experimental_youtube_enabled: bool = False
    allowed_media_hosts: tuple[str, ...] = ()
    max_download_bytes: int = 10 * 1024**3
    max_queue_items: int = 200
    download_timeout_seconds: int = 7200
    stream_ttl_seconds: int = 3600
    youtube_api_key: str = ""
    youtube_region: str = "US"
    openai_api_key: str = ""
    openai_model: str = "gpt-6-luna"
    transcript_provider_url: str = ""
    transcript_api_key: str = ""
    transcript_mode: str = "supadata"
    groq_api_key: str = ""
    groq_model: str = "whisper-large-v3-turbo"
    max_transcription_seconds: int = 7200
    max_transcript_chars: int = 120_000
    # Test dependency injection only; never exposed through environment configuration.
    allow_private_media_hosts: bool = False

    def validate(self) -> None:
        if len(self.api_token) < 32 or len(self.stream_secret) < 32:
            raise ValueError(
                "HIKATUBE_API_TOKEN and HIKATUBE_STREAM_SECRET must each contain at least 32 characters"
            )
        if self.api_token == self.stream_secret:
            raise ValueError("API token and stream secret must be different")
        if self.public_base_url:
            url = urlparse(self.public_base_url)
            if url.scheme not in {"https", "http"} or not url.hostname or url.query or url.fragment:
                raise ValueError("HIKATUBE_PUBLIC_BASE_URL must be an HTTP(S) origin or base URL")
            if url.username or url.password:
                raise ValueError("Public base URL must not contain credentials")
        if self.transcript_provider_url:
            url = urlparse(self.transcript_provider_url)
            if url.scheme != "https" or not url.hostname or url.username or url.password:
                raise ValueError("Transcript provider must be a configured HTTPS URL without credentials")
        if self.transcript_mode not in {"supadata", "generic", "groq"}:
            raise ValueError("Transcript mode must be supadata, generic, or groq")
        if not 60 <= self.max_transcription_seconds <= 7200:
            raise ValueError("Automatic audio transcription must be limited to 60–7200 seconds per video")
        if not 60 <= self.stream_ttl_seconds <= 86400:
            raise ValueError("Stream URL lifetime must be between 60 and 86400 seconds")
        if self.max_queue_items < 1 or self.max_download_bytes < 1 or self.download_timeout_seconds < 1:
            raise ValueError("Queue, byte, and time limits must be positive")

    @classmethod
    def from_env(cls) -> Settings:
        return cls(
            api_token=secret("HIKATUBE_API_TOKEN"),
            stream_secret=secret("HIKATUBE_STREAM_SECRET"),
            data_dir=Path(os.getenv("HIKATUBE_DATA_DIR", "./data")),
            storage_id=os.getenv("HIKATUBE_STORAGE_ID", "").strip(),
            public_base_url=os.getenv("HIKATUBE_PUBLIC_BASE_URL", "").rstrip("/"),
            downloads_enabled=flag("HIKATUBE_DOWNLOADS_ENABLED"),
            youtube_downloads_approved=flag("HIKATUBE_YOUTUBE_DOWNLOADS_APPROVED"),
            experimental_youtube_enabled=flag("HIKATUBE_EXPERIMENTAL_YOUTUBE_ENABLED"),
            allowed_media_hosts=tuple(
                host.strip().lower()
                for host in os.getenv("HIKATUBE_ALLOWED_MEDIA_HOSTS", "").split(",")
                if host.strip()
            ),
            max_download_bytes=int(os.getenv("HIKATUBE_MAX_DOWNLOAD_BYTES", str(10 * 1024**3))),
            max_queue_items=int(os.getenv("HIKATUBE_MAX_QUEUE_ITEMS", "200")),
            download_timeout_seconds=int(os.getenv("HIKATUBE_DOWNLOAD_TIMEOUT_SECONDS", "7200")),
            stream_ttl_seconds=int(os.getenv("HIKATUBE_STREAM_TTL_SECONDS", "3600")),
            youtube_api_key=secret("HIKATUBE_YOUTUBE_API_KEY"),
            youtube_region=os.getenv("HIKATUBE_YOUTUBE_REGION", "US"),
            openai_api_key=secret("OPENAI_API_KEY"),
            openai_model=os.getenv("HIKATUBE_OPENAI_MODEL", "gpt-6-luna"),
            transcript_provider_url=os.getenv("HIKATUBE_TRANSCRIPT_PROVIDER_URL", ""),
            transcript_api_key=secret("HIKATUBE_TRANSCRIPT_API_KEY"),
            transcript_mode=os.getenv("HIKATUBE_TRANSCRIPT_MODE", "supadata"),
            groq_api_key=secret("HIKATUBE_GROQ_API_KEY"),
            groq_model=os.getenv("HIKATUBE_GROQ_MODEL", "whisper-large-v3-turbo"),
            max_transcription_seconds=int(os.getenv("HIKATUBE_MAX_TRANSCRIPTION_SECONDS", "7200")),
            max_transcript_chars=int(os.getenv("HIKATUBE_MAX_TRANSCRIPT_CHARS", "120000")),
        )
