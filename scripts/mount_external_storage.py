#!/usr/bin/env python3
"""Attach an existing external library image after verifying its identities.

The optional login job calls this one-shot helper. It never creates a library,
formats a volume, changes Docker, or detaches an image. Configuration contains
paths and storage identities only; it does not read the private application .env.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import fcntl
import json
import os
from pathlib import Path
import plistlib
import stat
import subprocess
import sys
from typing import Callable
from uuid import UUID


class StorageError(Exception):
    pass


@dataclass(frozen=True)
class Configuration:
    drive_path: Path
    drive_uuid: str
    image_path: Path
    mountpoint: Path
    volume_uuid: str
    storage_id: str

    @classmethod
    def load(cls, path: Path) -> Configuration:
        values = json.loads(path.read_text())
        config = cls(
            drive_path=Path(values['drive_path']),
            drive_uuid=str(UUID(values['drive_uuid'])).upper(),
            image_path=Path(values['image_path']),
            mountpoint=Path(values['mountpoint']),
            volume_uuid=str(UUID(values['volume_uuid'])).upper(),
            storage_id=values['storage_id'],
        )
        for location in (config.drive_path, config.image_path, config.mountpoint):
            if not location.is_absolute() or '..' in location.parts:
                raise StorageError('Storage configuration requires absolute paths without parent traversal.')
        if config.drive_path.parent != Path('/Volumes') or config.mountpoint.parent != Path('/Volumes'):
            raise StorageError('Drive and image mountpoints must be separate volumes directly beneath /Volumes.')
        if config.drive_path == config.mountpoint or not config.image_path.is_relative_to(config.drive_path):
            raise StorageError('The image must be stored on the external drive with a separate mountpoint.')
        if config.image_path.suffix != '.sparsebundle':
            raise StorageError('Expected an existing sparsebundle image.')
        if not isinstance(config.storage_id, str) or not config.storage_id.strip() or len(config.storage_id) > 256:
            raise StorageError('A valid existing library storage ID is required.')
        return config


def run_plist(arguments: list[str]) -> dict:
    try:
        result = subprocess.run(arguments, capture_output=True, check=False, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise StorageError('Storage command failed or timed out; inspect the drive and macOS access permission.') from exc
    if result.returncode:
        raise StorageError('Storage command failed; inspect the drive and macOS access permission.')
    try:
        return plistlib.loads(result.stdout)
    except (ValueError, plistlib.InvalidFileException) as exc:
        raise StorageError('Storage command returned an invalid response.') from exc


def require_markers(config: Configuration) -> None:
    for name in ('media', 'imports'):
        marker = config.mountpoint / name / '.hikatube-storage-id'
        try:
            descriptor = os.open(marker, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            with os.fdopen(descriptor, 'rb') as handle:
                if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
                    raise StorageError('Library identity markers must be regular files.')
                content = handle.read(257)
                if len(content) > 256 or content.decode().strip() != config.storage_id:
                    raise StorageError('Library identity markers do not match the configured storage.')
        except (OSError, UnicodeError) as exc:
            raise StorageError('Library identity markers are unavailable; no replacement was created.') from exc


def ensure_mounted(
    config: Configuration,
    *,
    check_only: bool = False,
    runner: Callable[[list[str]], dict] = run_plist,
    is_mount: Callable[[Path], bool] = os.path.ismount,
) -> str:
    if not is_mount(config.drive_path):
        return 'unavailable'
    drive = runner(['/usr/sbin/diskutil', 'info', '-plist', str(config.drive_path)])
    if drive.get('VolumeUUID', '').upper() != config.drive_uuid or drive.get('MountPoint') != str(config.drive_path):
        raise StorageError('The mounted external drive does not match the configured volume UUID.')
    if not config.image_path.is_dir() or config.image_path.resolve() != config.image_path:
        raise StorageError('The existing storage image is missing or its path contains a symlink.')

    def attached_images() -> list[dict]:
        return runner(['/usr/bin/hdiutil', 'info', '-plist']).get('images', [])

    def matching_image(images: list[dict]) -> dict | None:
        return next((image for image in images if image.get('image-path') == str(config.image_path)), None)

    def verify(images: list[dict]) -> None:
        if not is_mount(config.mountpoint):
            raise StorageError('The storage image is not mounted at its configured location.')
        volume = runner(['/usr/sbin/diskutil', 'info', '-plist', str(config.mountpoint)])
        if (volume.get('VolumeUUID', '').upper() != config.volume_uuid
                or volume.get('FilesystemType') != 'apfs'
                or volume.get('MountPoint') != str(config.mountpoint)):
            raise StorageError('The mounted storage volume does not match the configured APFS identity.')
        image = matching_image(images)
        if image is None or not any(
            entity.get('mount-point') == str(config.mountpoint)
            for entity in image.get('system-entities', [])
        ):
            raise StorageError('The storage volume is not backed by the configured external image.')
        require_markers(config)

    images = attached_images()
    if is_mount(config.mountpoint):
        verify(images)
        return 'ready'
    if config.mountpoint.is_symlink() or (
        config.mountpoint.exists() and (
            not config.mountpoint.is_dir() or any(config.mountpoint.iterdir())
        )
    ):
        raise StorageError('The configured mountpoint is occupied; refusing to cover existing files.')
    if matching_image(images) is not None:
        raise StorageError('The image is already attached elsewhere or unmounted; inspect it before retrying.')
    if check_only:
        return 'unavailable'
    runner(['/usr/bin/hdiutil', 'attach', '-plist', '-mountpoint',
            str(config.mountpoint), str(config.image_path)])
    verify(attached_images())
    return 'attached'


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', type=Path, required=True, help='Local JSON configuration with paths and storage identities')
    parser.add_argument('--check', action='store_true', help='Read-only check; return failure when storage is unavailable')
    parser.add_argument('--verbose', action='store_true')
    args = parser.parse_args()
    try:
        config = Configuration.load(args.config)
        if args.check:
            state = ensure_mounted(config, check_only=True)
        else:
            # Keep the lock beside local configuration, never on the removable disk.
            with args.config.with_suffix(args.config.suffix + '.lock').open('a') as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    return 0
                state = ensure_mounted(config)
        if args.verbose or state == 'attached':
            print('External storage: ' + state)
        return int(args.check and state == 'unavailable')
    except StorageError as exc:
        print(str(exc), file=sys.stderr)
        return 1
    except (OSError, ValueError, KeyError, TypeError):
        # Do not dump command responses, image metadata or private configuration.
        print('External storage could not be verified or mounted. Check the configured drive, image, identities and macOS access permission.', file=sys.stderr)
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
