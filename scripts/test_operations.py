#!/usr/bin/env python3
"""Exercise real backup/restore scripts with isolated files and a fake Docker CLI.

No running service, private configuration, network access, or API key is used.
Container-level backup/restore should also be tested against a disposable library.
"""

from __future__ import annotations

import io
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest

PROJECT = Path(__file__).resolve().parent.parent
FAKE_DOCKER = r'''#!/usr/bin/env python3
import os, subprocess, sys, tarfile
from pathlib import Path
args = sys.argv[1:]
with Path(os.environ["OPS_TEST_LOG"]).open("a") as log:
    log.write(" ".join(args[:5]) + "\n")
if args[:3] == ["compose", "ps", "--status"]:
    if os.environ.get("OPS_TEST_RUNNING") == "yes": print("fixture")
    raise SystemExit(0)
if args == ["compose", "config", "--environment"]:
    if os.environ.get("OPS_TEST_BACKUP_DIR"):
        print("HIKATUBE_HOST_BACKUP_DIR=" + os.environ["OPS_TEST_BACKUP_DIR"])
    raise SystemExit(0)
if args[:2] in (["compose", "stop"], ["compose", "start"]):
    raise SystemExit(0)
if args[:2] == ["compose", "run"]:
    if "-c" in args:
        code = args[args.index("-c") + 1].replace(
            'root = Path("/data")', 'root = Path(' + repr(os.environ["OPS_TEST_DATA"]) + ')'
        )
        if os.environ.get("OPS_TEST_SPLIT_DEVICES") == "yes":
            code = r"""
from pathlib import Path
import os, shutil, tempfile
original_stat = Path.stat
original_temporary = tempfile.TemporaryDirectory
fixture_root = Path(os.environ["OPS_TEST_DATA"])
def split_stat(path, *args, **kwargs):
    result = list(original_stat(path, *args, **kwargs))
    for index, name in enumerate(("media", "imports")):
        if path.is_relative_to(fixture_root / name):
            result[2] += 1000 + index
    return os.stat_result(result)
def temporary(*args, **kwargs):
    with Path(os.environ["OPS_TEST_LOG"]).open("a") as log:
        log.write("staging " + str(kwargs.get("dir")) + "\n")
    return original_temporary(*args, **kwargs)
original_usage = shutil.disk_usage
def usage(path):
    with Path(os.environ["OPS_TEST_LOG"]).open("a") as log:
        log.write("space " + str(path) + "\n")
    if str(path) == os.environ.get("OPS_TEST_FULL_DISK"):
        return original_usage(path)._replace(free=0)
    return original_usage(path)
Path.stat = split_stat
tempfile.TemporaryDirectory = temporary
shutil.disk_usage = usage
""" + code
        raise SystemExit(subprocess.run([sys.executable, "-c", code], stdin=sys.stdin.buffer).returncode)
    if os.environ.get("OPS_TEST_FAIL_BACKUP") == "yes":
        sys.stdout.buffer.write(b"failed partial output")
        raise SystemExit(1)
    with tarfile.open(fileobj=sys.stdout.buffer, mode="w|gz") as archive:
        archive.add(os.environ["OPS_TEST_DATA"], arcname=".")
    raise SystemExit(0)
raise SystemExit(1)
'''


class OperationsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory(prefix="hikatube-operations-test-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        (self.root / "scripts").mkdir()
        (self.root / "bin").mkdir()
        self.data = self.root / "data"
        self.data.mkdir()
        for name in ("backup.sh", "restore.sh"):
            (self.root / "scripts" / name).write_text((PROJECT / "scripts" / name).read_text())
        docker = self.root / "bin" / "docker"
        docker.write_text(FAKE_DOCKER)
        docker.chmod(0o755)
        self.log = self.root / "docker.log"
        self.environment = dict(
            os.environ,
            PATH=str(self.root / "bin") + os.pathsep + os.environ["PATH"],
            OPS_TEST_DATA=str(self.data),
            OPS_TEST_LOG=str(self.log),
            OPS_TEST_RUNNING="no",
        )
        self.environment.pop("HIKATUBE_STORAGE_ID", None)

    def run_script(self, name: str, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", str(self.root / "scripts" / name), *args],
            env=self.environment, capture_output=True, text=True, check=False,
        )

    def test_complete_backup_is_private_and_service_restarts(self) -> None:
        (self.data / "hikatube.sqlite3").write_bytes(b"private database fixture")
        self.environment["OPS_TEST_RUNNING"] = "yes"
        result = self.run_script("backup.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        archives = list((self.root / "backups").glob("*.tar.gz"))
        self.assertEqual(len(archives), 1)
        self.assertEqual(archives[0].stat().st_mode & 0o777, 0o600)
        with tarfile.open(archives[0]) as archive:
            self.assertEqual(archive.extractfile("./hikatube.sqlite3").read(), b"private database fixture")
        self.assertIn("compose start api", self.log.read_text())
        self.assertFalse(list((self.root / "backups").glob(".hikatube-*")))

    def test_failed_backup_is_not_published_and_service_restarts(self) -> None:
        self.environment.update(OPS_TEST_RUNNING="yes", OPS_TEST_FAIL_BACKUP="yes")
        result = self.run_script("backup.sh")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(list((self.root / "backups").iterdir()))
        self.assertIn("compose start api", self.log.read_text())

    def test_backup_uses_configured_directory_without_executing_env(self) -> None:
        external = self.root / "external drive"
        external.mkdir()
        self.environment.update(OPS_TEST_RUNNING="yes", OPS_TEST_BACKUP_DIR=str(external))
        (self.root / ".env").write_text("touch should-not-execute\n")
        (self.data / "hikatube.sqlite3").write_bytes(b"database")
        result = self.run_script("backup.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(list(external.glob("*.tar.gz"))), 1)
        self.assertFalse((self.root / "backups").exists())
        self.assertFalse((self.root / "should-not-execute").exists())

    def test_explicit_backup_directory_overrides_configuration(self) -> None:
        external = self.root / "external"
        external.mkdir()
        self.environment.update(OPS_TEST_RUNNING="yes", OPS_TEST_BACKUP_DIR="/unavailable")
        result = self.run_script("backup.sh", str(external))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(list(external.glob("*.tar.gz"))), 1)

    def test_missing_backup_directory_is_not_created(self) -> None:
        missing = self.root / "unmounted" / "backups"
        self.environment.update(OPS_TEST_RUNNING="yes", OPS_TEST_BACKUP_DIR=str(missing))
        result = self.run_script("backup.sh")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(missing.parent.exists())
        self.assertNotIn("compose stop api", self.log.read_text())

    def make_archive(self, kind: str) -> Path:
        path = self.root / "fixture.tar.gz"
        with tarfile.open(path, "w:gz") as archive:
            if kind != "missing_db":
                info = tarfile.TarInfo("./hikatube.sqlite3")
                info.mode, info.size = 0o777, 6
                archive.addfile(info, io.BytesIO(b"sqlite"))
            if kind == "symlink":
                info = tarfile.TarInfo("unsafe")
                info.type, info.linkname = tarfile.SYMTYPE, "/tmp"
                archive.addfile(info)
            if kind in {"traversal", "duplicate"}:
                name = "../outside" if kind == "traversal" else "hikatube.sqlite3"
                info = tarfile.TarInfo(name)
                info.size = 3
                archive.addfile(info, io.BytesIO(b"bad"))
            if kind in {"valid", "markers"}:
                info = tarfile.TarInfo("media")
                info.type, info.mode = tarfile.DIRTYPE, 0o777
                archive.addfile(info)
                info = tarfile.TarInfo("media/video.mp4")
                info.size, info.mode = 5, 0o777
                archive.addfile(info, io.BytesIO(b"media"))
                info = tarfile.TarInfo("imports/local.mp4")
                info.size, info.mode = 6, 0o777
                archive.addfile(info, io.BytesIO(b"import"))
            if kind == "markers":
                for name in ("media", "imports"):
                    info = tarfile.TarInfo(name + "/.hikatube-storage-id")
                    info.size = 8
                    archive.addfile(info, io.BytesIO(b"old-drive"[:8]))
                    info = tarfile.TarInfo(name + "/._.hikatube-storage-id")
                    info.size = 12
                    archive.addfile(info, io.BytesIO(b"old-metadata"))
        return path

    def test_valid_restore_restricts_permissions(self) -> None:
        result = self.run_script("restore.sh", str(self.make_archive("valid")))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.data / "hikatube.sqlite3").read_bytes(), b"sqlite")
        self.assertEqual((self.data / "hikatube.sqlite3").stat().st_mode & 0o777, 0o600)
        self.assertEqual((self.data / "media").stat().st_mode & 0o777, 0o700)

    def test_unsafe_and_corrupt_archives_leave_destination_empty(self) -> None:
        for kind in ("symlink", "traversal", "duplicate", "missing_db", "invalid_gzip"):
            with self.subTest(kind=kind):
                path = self.make_archive(kind)
                if kind == "invalid_gzip":
                    path.write_bytes(b"broken")
                result = self.run_script("restore.sh", str(path))
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(list(self.data.iterdir()))
                self.assertFalse((self.root / "outside").exists())

    def test_restore_preserves_existing_data(self) -> None:
        (self.data / "existing").write_bytes(b"keep")
        result = self.run_script("restore.sh", str(self.make_archive("valid")))
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.data / "existing").read_bytes(), b"keep")

    def prepare_split_storage(self, markers: bool = True) -> dict[str, int]:
        inodes = {}
        for name in ("media", "imports"):
            directory = self.data / name
            directory.mkdir()
            inodes[name] = directory.stat().st_ino
            if markers:
                (directory / ".hikatube-storage-id").write_text("current-drive\n")
        self.environment["OPS_TEST_SPLIT_DEVICES"] = "yes"
        if markers:
            self.environment["HIKATUBE_STORAGE_ID"] = "current-drive"
        return inodes

    def test_restore_into_split_roots_preserves_mounts_and_current_markers(self) -> None:
        inodes = self.prepare_split_storage()
        result = self.run_script("restore.sh", str(self.make_archive("markers")))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.data / "hikatube.sqlite3").read_bytes(), b"sqlite")
        self.assertEqual((self.data / "media" / "video.mp4").read_bytes(), b"media")
        self.assertEqual((self.data / "imports" / "local.mp4").read_bytes(), b"import")
        for name, inode in inodes.items():
            self.assertEqual((self.data / name).stat().st_ino, inode)
            self.assertEqual((self.data / name / ".hikatube-storage-id").read_text(), "current-drive\n")
            self.assertIn("space " + str(self.data / name), self.log.read_text())
        self.assertIn("staging " + str(self.data / "media"), self.log.read_text())
        self.assertIn("space " + str(self.data) + "\n", self.log.read_text())
        self.assertFalse(list((self.data / "media").glob(".restore-*")))

    def test_restore_accepts_empty_split_roots(self) -> None:
        self.prepare_split_storage(markers=False)
        result = self.run_script("restore.sh", str(self.make_archive("valid")))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.data / "media" / "video.mp4").read_bytes(), b"media")

    def test_restore_preserves_appledouble_storage_marker_companions(self) -> None:
        self.prepare_split_storage()
        for name in ("media", "imports"):
            (self.data / name / "._.hikatube-storage-id").write_bytes(b"current-metadata")
        result = self.run_script("restore.sh", str(self.make_archive("markers")))
        self.assertEqual(result.returncode, 0, result.stderr)
        for name in ("media", "imports"):
            self.assertEqual((self.data / name / "._.hikatube-storage-id").read_bytes(), b"current-metadata")
            self.assertEqual((self.data / name / ".hikatube-storage-id").read_text(), "current-drive\n")
        self.assertEqual((self.data / "media" / "video.mp4").read_bytes(), b"media")

    def test_restore_rejects_orphan_or_symlink_marker_companion(self) -> None:
        self.prepare_split_storage(markers=False)
        companion = self.data / "media" / "._.hikatube-storage-id"
        companion.write_bytes(b"orphan")
        archive = self.make_archive("valid")
        result = self.run_script("restore.sh", str(archive))
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(companion.read_bytes(), b"orphan")
        companion.unlink()
        marker = self.data / "media" / ".hikatube-storage-id"
        marker.write_text("current-drive\n")
        companion.symlink_to(marker)
        result = self.run_script("restore.sh", str(archive))
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(companion.is_symlink())
        self.assertFalse((self.data / "hikatube.sqlite3").exists())

    def test_restore_checks_each_destination_device_capacity(self) -> None:
        self.prepare_split_storage()
        for name in ("", "media", "imports"):
            with self.subTest(device=name or "local database"):
                self.environment["OPS_TEST_FULL_DISK"] = str(self.data / name)
                result = self.run_script("restore.sh", str(self.make_archive("valid")))
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Insufficient free space", result.stderr)
                self.assertFalse((self.data / "hikatube.sqlite3").exists())
                for directory in (self.data / "media", self.data / "imports"):
                    self.assertEqual([p.name for p in directory.iterdir()], [".hikatube-storage-id"])

    def test_restore_rejects_wrong_storage_and_existing_media(self) -> None:
        self.prepare_split_storage()
        marker = self.data / "media" / ".hikatube-storage-id"
        marker.write_text("wrong-drive\n")
        result = self.run_script("restore.sh", str(self.make_archive("valid")))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("storage marker does not match", result.stderr)
        self.assertFalse((self.data / "hikatube.sqlite3").exists())
        marker.write_text("current-drive\n")
        (self.data / "media" / "video.mp4").write_bytes(b"keep")
        result = self.run_script("restore.sh", str(self.make_archive("valid")))
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.data / "media" / "video.mp4").read_bytes(), b"keep")
        self.assertFalse((self.data / "hikatube.sqlite3").exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
