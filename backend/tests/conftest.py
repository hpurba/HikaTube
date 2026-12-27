from __future__ import annotations

from dataclasses import replace

import pytest
from fastapi.testclient import TestClient

from app.main import create_app
from app.settings import Settings


@pytest.fixture
def settings(tmp_path):
    return Settings(
        api_token="test-api-token-" + "a" * 40,
        stream_secret="test-signing-secret-" + "b" * 40,
        data_dir=tmp_path,
        downloads_enabled=True,
        allowed_media_hosts=("media.example.org",),
        allow_private_media_hosts=True,
    )


@pytest.fixture
def client(settings):
    with TestClient(create_app(settings, start_workers=False)) as test_client:
        test_client.headers["Authorization"] = f"Bearer {settings.api_token}"
        yield test_client


@pytest.fixture
def ready(client):
    def seed(content=b"0123456789abcdefghijklmnopqrstuvwxyz", **fields):
        db = client.app.state.db
        item = db.add("import:" + str(len(db.list())), "local_fixture", "Test video", 200)
        directory = db.media_root / item["id"]
        directory.mkdir()
        path = directory / "video.mp4"
        path.write_bytes(content)
        db.update(
            item["id"],
            status="ready",
            progress=1,
            file_path=str(path.relative_to(db.root)),
            downloaded_bytes=len(content),
            total_bytes=len(content),
            **fields,
        )
        return db.get(item["id"]), content

    return seed


@pytest.fixture
def public_settings(settings):
    return replace(settings, allow_private_media_hosts=False)
