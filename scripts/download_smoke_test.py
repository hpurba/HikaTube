"""Run inside the built container: docker compose exec -T api python < scripts/download_smoke_test.py

This optional network test acquires the 4.4 MB Sintel trailer from W3C's media host
in an isolated temporary library and removes it afterward. Attribution:
© copyright Blender Foundation | https://durian.blender.org
License: https://durian.blender.org/sharing/ (Creative Commons Attribution 3.0).
This is a real remote acquisition test; it never changes the running service's
download policy, queue, credentials, or stored media. No API provider is used.
"""
from __future__ import annotations

import secrets
import tempfile
import time
from pathlib import Path
from urllib.parse import urlsplit

from fastapi.testclient import TestClient

from app.main import create_app
from app.settings import Settings


def main() -> None:
    with tempfile.TemporaryDirectory(prefix="hikatube-download-check-") as directory:
        settings = Settings(
            api_token=secrets.token_urlsafe(48),
            stream_secret=secrets.token_urlsafe(48),
            data_dir=Path(directory),
            downloads_enabled=True,
            allowed_media_hosts=("media.w3.org",),
            max_download_bytes=10 * 1024**2,
            download_timeout_seconds=120,
        )
        with TestClient(create_app(settings)) as client:
            headers = {"Authorization": "Bearer " + settings.api_token}
            response = client.post("/api/v1/queue", headers=headers, json={
                "url": "https://media.w3.org/2010/05/sintel/trailer.mp4",
                "permission_confirmed": True,
            })
            assert response.status_code == 201, "Authorized queue request failed"
            item_id = response.json()["id"]
            states = {response.json()["status"]}
            deadline = time.monotonic() + 150
            while time.monotonic() < deadline:
                item = client.get(f"/api/v1/queue/{item_id}", headers=headers).json()
                states.add(item["status"])
                if item["status"] in {"ready", "failed"}:
                    break
                time.sleep(0.2)
            assert item["status"] == "ready", "HTTPS acquisition did not finish: " + (item.get("error") or "timeout")
            assert item["downloaded_bytes"] > 4_000_000 and item["duration_seconds"] > 40
            stream = client.post(f"/api/v1/queue/{item_id}/stream-url", headers=headers, json={})
            assert stream.status_code == 200
            signed = urlsplit(stream.json()["url"])
            response = client.get(signed.path + "?" + signed.query, headers={"Range": "bytes=0-4095"})
            assert response.status_code == 206 and len(response.content) == 4096
            assert b"ftyp" in response.content
            assert client.delete(f"/api/v1/queue/{item_id}", headers=headers).status_code == 204
            assert not list((settings.data_dir / "media").iterdir())
            print("PASS: real allowlisted HTTPS queue → download → H.264/AAC preparation → signed byte-range stream → removal")
            print("Observed queue states:", ", ".join(sorted(states)))
            print("Sintel trailer © Blender Foundation, CC BY 3.0; temporary media removed.")


if __name__ == "__main__":
    main()
