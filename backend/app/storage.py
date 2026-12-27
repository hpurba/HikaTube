"""Verify external media mounts without ever creating a replacement directory."""

import os
import stat
from pathlib import Path

STORAGE_MARKER = ".hikatube-storage-id"
STORAGE_UNAVAILABLE = "Media storage is unavailable; reconnect the configured drive and retry."


class MediaStorageUnavailable(OSError):
    pass


def require_storage(root: Path, storage_id: str) -> None:
    if not storage_id:
        return
    try:
        for directory in (root / "media", root / "imports"):
            marker = directory / STORAGE_MARKER
            # Do not follow symlinks, block on special files, or read an unbounded replacement file.
            descriptor = os.open(marker, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            with os.fdopen(descriptor, "rb") as handle:
                if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
                    raise MediaStorageUnavailable(STORAGE_UNAVAILABLE)
                content = handle.read(257)
                if len(content) > 256 or content.decode().strip() != storage_id:
                    raise MediaStorageUnavailable(STORAGE_UNAVAILABLE)
    except (OSError, UnicodeError) as exc:
        raise MediaStorageUnavailable(STORAGE_UNAVAILABLE) from exc
