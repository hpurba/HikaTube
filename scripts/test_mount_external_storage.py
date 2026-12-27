#!/usr/bin/env python3
"""Verify mount decisions with isolated files and mocked macOS commands."""

from pathlib import Path
import tempfile
import unittest

from mount_external_storage import Configuration, StorageError, ensure_mounted


class MountStorageTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        drive = self.root / 'drive'
        drive.mkdir()
        image = drive / 'library.sparsebundle'
        image.mkdir()
        self.config = Configuration(drive, 'DRIVE-ID', image, self.root / 'library', 'APFS-ID', 'LIBRARY-ID')
        self.mounted = {drive}
        self.calls = []
        self.images = []
        self.drive_uuid = self.config.drive_uuid
        self.volume_uuid = self.config.volume_uuid
        self.filesystem = 'apfs'

    def set_attached(self):
        self.mounted.add(self.config.mountpoint)
        self.images = [{'image-path': str(self.config.image_path),
                        'system-entities': [{'mount-point': str(self.config.mountpoint)}]}]
        for name in ('media', 'imports'):
            directory = self.config.mountpoint / name
            directory.mkdir(parents=True, exist_ok=True)
            (directory / '.hikatube-storage-id').write_text(self.config.storage_id)

    def runner(self, args):
        self.calls.append(args)
        if args[:3] == ['/usr/sbin/diskutil', 'info', '-plist']:
            if args[3] == str(self.config.drive_path):
                return {'VolumeUUID': self.drive_uuid, 'MountPoint': args[3]}
            return {'VolumeUUID': self.volume_uuid, 'MountPoint': args[3], 'FilesystemType': self.filesystem}
        if args == ['/usr/bin/hdiutil', 'info', '-plist']:
            return {'images': self.images}
        if args[:2] == ['/usr/bin/hdiutil', 'attach']:
            self.set_attached()
            return {}
        self.fail('Unexpected command')

    def run_mount(self, **kwargs):
        return ensure_mounted(self.config, runner=self.runner, is_mount=self.mounted.__contains__, **kwargs)

    def assert_no_attach(self):
        self.assertFalse(any(args[1] == 'attach' for args in self.calls))

    def test_absent_drive_is_quiet_and_creates_nothing(self):
        self.mounted.clear()
        self.assertEqual(self.run_mount(), 'unavailable')
        self.assertEqual(self.calls, [])
        self.assertFalse(self.config.mountpoint.exists())

    def test_wrong_physical_drive_never_attaches_image(self):
        self.drive_uuid = 'OTHER-DRIVE'
        with self.assertRaises(StorageError):
            self.run_mount()
        self.assert_no_attach()

    def test_read_only_check_never_attaches_image(self):
        self.assertEqual(self.run_mount(check_only=True), 'unavailable')
        self.assert_no_attach()

    def test_attach_and_repeat_are_idempotent(self):
        self.assertEqual(self.run_mount(), 'attached')
        self.assertEqual(self.run_mount(), 'ready')
        self.assertEqual(sum(args[1] == 'attach' for args in self.calls), 1)

    def test_wrong_apfs_uuid_filesystem_or_backing_image_is_rejected(self):
        for case in ('uuid', 'filesystem', 'image'):
            with self.subTest(case=case):
                self.set_attached()
                self.volume_uuid = 'OTHER' if case == 'uuid' else self.config.volume_uuid
                self.filesystem = 'exfat' if case == 'filesystem' else 'apfs'
                if case == 'image':
                    self.images[0]['image-path'] = '/another/image.sparsebundle'
                with self.assertRaises(StorageError):
                    self.run_mount()
                self.assert_no_attach()

    def test_image_already_attached_elsewhere_is_not_attached_twice(self):
        self.images = [{'image-path': str(self.config.image_path),
                        'system-entities': [{'mount-point': '/elsewhere'}]}]
        with self.assertRaises(StorageError):
            self.run_mount()
        self.assert_no_attach()

    def test_missing_image_is_not_created(self):
        self.config.image_path.rmdir()
        with self.assertRaises(StorageError):
            self.run_mount()
        self.assert_no_attach()
        self.assertFalse(self.config.image_path.exists())

    def test_symlink_image_and_occupied_mountpoint_are_rejected(self):
        self.config.image_path.rmdir()
        self.config.image_path.symlink_to(self.root, target_is_directory=True)
        with self.assertRaises(StorageError):
            self.run_mount()
        self.config.image_path.unlink()
        self.config.image_path.mkdir()
        self.config.mountpoint.mkdir()
        valuable = self.config.mountpoint / 'keep.txt'
        valuable.write_text('keep')
        with self.assertRaises(StorageError):
            self.run_mount()
        self.assertEqual(valuable.read_text(), 'keep')
        self.assert_no_attach()

    def test_missing_wrong_or_symlink_markers_never_get_replaced(self):
        for kind in ('missing', 'wrong', 'symlink'):
            with self.subTest(kind=kind):
                self.set_attached()
                marker = self.config.mountpoint / 'media/.hikatube-storage-id'
                marker.unlink()
                if kind == 'wrong':
                    marker.write_text('wrong')
                elif kind == 'symlink':
                    marker.symlink_to(self.config.mountpoint / 'imports/.hikatube-storage-id')
                with self.assertRaises(StorageError):
                    self.run_mount()
                if kind == 'missing':
                    self.assertFalse(marker.exists())
                elif kind == 'wrong':
                    self.assertEqual(marker.read_text(), 'wrong')
                else:
                    self.assertTrue(marker.is_symlink())
                    marker.unlink()
                self.assert_no_attach()


if __name__ == '__main__':
    unittest.main(verbosity=2)
