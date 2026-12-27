#!/usr/bin/env bash
# Refuse restoration over existing data. No automatic deletion.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
if [ "$#" -ne 1 ] || [ ! -f "$1" ]; then
  printf '%s\n' 'Usage: scripts/restore.sh /absolute/path/to/backup.tar.gz' >&2
  exit 1
fi
archive="$1"
if [ -n "$(docker compose ps --status running -q api)" ]; then
  printf '%s\n' 'Stop HikaTube first: docker compose down' >&2
  exit 1
fi
# Stage and validate the full archive before touching the restored library.
# stdin contains archive bytes only. When media has its own mounted directory,
# stage there so the archive and extracted videos stay off the internal disk.
docker compose run --rm --no-deps -T --entrypoint python api -c '
from pathlib import Path, PurePosixPath
import os, shutil, sys, tarfile, tempfile
root = Path("/data")
marker_name = ".hikatube-storage-id"
marker_files = (marker_name, "._" + marker_name)
mounted_roots = {}
for entry in root.iterdir():
    if entry.name not in {"media", "imports"} or entry.is_symlink() or not entry.is_dir():
        raise SystemExit("Restore needs empty data; move existing data aside first.")
    marker = entry / marker_name
    allowed = marker_files if marker.is_file() and not marker.is_symlink() else (marker_name,)
    for child in entry.iterdir():
        if child.name not in allowed or child.is_symlink() or not child.is_file():
            raise SystemExit("Restore needs empty media and imports directories (storage markers may remain).")
    mounted_roots[entry.name] = entry
expected_storage_id = os.environ.get("HIKATUBE_STORAGE_ID", "").strip()
if expected_storage_id:
    for name in ("media", "imports"):
        marker = root / name / marker_name
        if not marker.is_file() or marker.read_text().strip() != expected_storage_id:
            raise SystemExit("External storage is unavailable or its storage marker does not match.")
# macOS may create an AppleDouble companion on ExFAT. Keep current marker metadata
# together with the marker, and do not import stale metadata from another drive.
active_markers = {name + "/" + filename for name, directory in mounted_roots.items()
                  if (directory / marker_name).is_file() for filename in marker_files}
staging_root = mounted_roots.get("media", root)
staging_device = staging_root.stat().st_dev
os.umask(0o077)
with tempfile.TemporaryDirectory(prefix=".restore-", dir=staging_root) as staging:
    staging = Path(staging)
    packed, extracted = staging / "backup.tar.gz", staging / "extracted"
    extracted.mkdir(mode=0o700)
    with packed.open("wb") as handle:
        shutil.copyfileobj(sys.stdin.buffer, handle)
    with tarfile.open(packed, mode="r:gz") as archive:
        members, names, selected = archive.getmembers(), set(), []
        required = {staging_device: [staging_root, 0]}
        database_found = False
        for member in members:
            path = PurePosixPath(member.name)
            if path.is_absolute() or ".." in path.parts or "\\" in member.name:
                raise SystemExit("Unsafe archive path")
            if not (member.isfile() or member.isdir()) or member.sparse:
                raise SystemExit("Archive must contain only regular files and directories")
            name = str(path)
            if name in names:
                raise SystemExit("Archive contains duplicate paths")
            names.add(name)
            if name == "." and not member.isdir():
                raise SystemExit("Archive root must be a directory")
            if name in mounted_roots and not member.isdir():
                raise SystemExit("Archive media and imports roots must be directories")
            if name == "hikatube.sqlite3" and member.isfile():
                database_found = True
            if name in active_markers:
                if not member.isfile():
                    raise SystemExit("Archive storage markers must be regular files")
                continue
            if any(name.startswith(marker + "/") for marker in active_markers):
                raise SystemExit("Archive storage markers must be regular files")
            selected.append(member)
            required[staging_device][1] += member.size
            destination_root = mounted_roots.get(path.parts[0], root) if path.parts else root
            device = destination_root.stat().st_dev
            if device != staging_device:
                required.setdefault(device, [destination_root, 0])[1] += member.size
            member.mode = 0o700 if member.isdir() else 0o600
        if not database_found:
            raise SystemExit("Archive does not contain a HikaTube database")
        for directory, size in required.values():
            if size + 16 * 1024 * 1024 > shutil.disk_usage(directory).free:
                raise SystemExit("Insufficient free space to restore this archive safely: " + str(directory))
        archive.extractall(extracted, members=selected, filter="data")
    # Keep mount roots and their current identity markers. Move only their contents.
    # shutil.move also handles the small database crossing back to the local disk.
    pending = []
    for entry in extracted.iterdir():
        if entry.name in mounted_roots:
            pending.extend((child, root / entry.name / child.name) for child in entry.iterdir())
        else:
            pending.append((entry, root / entry.name))
    for source, destination in pending:
        if destination.exists() or destination.is_symlink():
            raise SystemExit("Restore refuses to overwrite existing data: " + str(destination))
    for source, destination in pending:
        shutil.move(str(source), str(destination))
print("Restore complete; start with docker compose up -d")
' < "$archive"
