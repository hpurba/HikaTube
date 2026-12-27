"""Local administrative commands; imports never expose arbitrary filesystem access over HTTP."""

from __future__ import annotations

import argparse
import asyncio
import hashlib
import json
import shutil
from pathlib import Path

from .db import Database, public_item
from .media import prepare_mp4
from .settings import Settings


async def import_media(path: Path, title: str, settings: Settings) -> dict:
    settings.validate()
    db = Database(settings.data_dir, settings.storage_id)
    path = path.resolve(strict=True)
    if not path.is_relative_to(db.root / "imports") or not path.is_file():
        raise ValueError("Import files must be regular files inside HIKATUBE_DATA_DIR/imports")
    if path.stat().st_size > settings.max_download_bytes:
        raise ValueError("Import file exceeds the configured size limit")
    digest = hashlib.sha256()
    with path.open("rb") as source:
        while data := source.read(1024**2):
            digest.update(data)
    fingerprint = digest.hexdigest()
    db.require_storage()
    url = "import:" + fingerprint
    item = db.add(
        url,
        "local_" + fingerprint[:16],
        title or path.stem,
        settings.max_queue_items,
        initial_status="downloading",
    )
    if item["status"] == "ready" and db.media_path(item) and db.media_path(item).is_file():
        return public_item(item)
    directory = db.media_root / item["id"]
    db.update(item["id"], status="downloading", error=None)
    destination = directory / "video.mp4"
    try:
        db.require_storage()
        directory.mkdir(exist_ok=True, mode=0o700)
        metadata = await prepare_mp4(path, destination)
        db.require_storage()
        size = destination.stat().st_size
        if size > settings.max_download_bytes:
            raise ValueError("Prepared import exceeds the configured size limit")
        db.update(
            item["id"],
            title=title or path.stem,
            status="ready",
            progress=1.0,
            downloaded_bytes=size,
            total_bytes=size,
            error=None,
            file_path=str(destination.relative_to(db.root)),
            **metadata,
        )
    except BaseException:
        db.update(
            item["id"], status="failed", error="Local import failed; check the source and ffmpeg installation"
        )
        if db.storage_available():
            shutil.rmtree(directory, ignore_errors=True)
        raise
    return public_item(db.get(item["id"]))


def main() -> None:
    parser = argparse.ArgumentParser(description="Manage HikaTube's private local media")
    commands = parser.add_subparsers(dest="command", required=True)
    importer = commands.add_parser(
        "import", help="Import an owned or licensed H.264 MP4 from the imports directory"
    )
    importer.add_argument("path", type=Path)
    importer.add_argument("--title", default="")
    args = parser.parse_args()
    try:
        result = asyncio.run(import_media(args.path, args.title, Settings.from_env()))
    except (ValueError, OSError) as exc:
        parser.exit(1, f"Import failed: {exc}\n")
    print(json.dumps(result))


if __name__ == "__main__":
    main()
