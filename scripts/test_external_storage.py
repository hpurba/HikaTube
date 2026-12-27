#!/usr/bin/env python3
"""Check setup's storage safeguards with isolated files and a fake Docker CLI.

Compose configuration tests need the Compose CLI but never start a container or
read the repository's private .env. All fixtures live in temporary directories.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

PROJECT = Path(__file__).resolve().parent.parent
MARKER = '.hikatube-storage-id'
STORAGE_ID = 'fixture-external-library'
SECRET = 'fixture-private-secret-never-print'
FAKE_DOCKER = r'''#!/usr/bin/env python3
import os, sys
from pathlib import Path
if sys.argv[1:] == ['compose', 'config', '--format', 'json']:
    sys.stdout.write(Path(os.environ['STORAGE_TEST_CONFIG']).read_text())
    raise SystemExit(int(os.environ.get('STORAGE_TEST_CONFIG_FAILURE', '0')))
if sys.argv[1:] == ['compose', 'config', '--quiet']:
    raise SystemExit(0)
raise SystemExit('Unexpected Docker invocation')
'''


def clean_environment() -> dict[str, str]:
    return {
        name: value for name, value in os.environ.items()
        if not name.startswith(('HIKATUBE_', 'COMPOSE_', 'STORAGE_TEST_'))
    }


class SetupStorageTests(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory(prefix='hikatube-storage-test-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        (self.root / 'scripts').mkdir()
        (self.root / 'bin').mkdir()
        shutil.copyfile(PROJECT / 'scripts/setup.sh', self.root / 'scripts/setup.sh')
        shutil.copyfile(PROJECT / '.env.example', self.root / '.env.example')
        (self.root / '.env').write_text(f'HIKATUBE_API_TOKEN={SECRET}\n')
        docker = self.root / 'bin/docker'
        docker.write_text(FAKE_DOCKER)
        docker.chmod(0o755)
        self.config_file = self.root / 'config.json'
        self.data = self.root / 'database'
        self.media = self.root / 'external/media'
        self.imports = self.root / 'external/imports'
        self.service = {
            'volumes': [{'type': 'bind', 'source': str(self.data), 'target': '/data'}],
            'environment': {'HIKATUBE_API_TOKEN': SECRET},
        }
        self.environment = dict(
            clean_environment(),
            PATH=str(self.root / 'bin') + os.pathsep + os.environ['PATH'],
            STORAGE_TEST_CONFIG=str(self.config_file),
        )

    def external_storage(self) -> None:
        self.service['environment']['HIKATUBE_STORAGE_ID'] = STORAGE_ID
        for name, path in (('media', self.media), ('imports', self.imports)):
            path.mkdir(parents=True)
            (path / MARKER).write_text(STORAGE_ID + '\n')
            self.service['volumes'].append({
                'type': 'bind', 'source': str(path), 'target': '/data/' + name,
                'bind': {'create_host_path': False},
            })

    def run_setup(self) -> subprocess.CompletedProcess[str]:
        self.config_file.write_text(json.dumps({'services': {'api': self.service}}))
        result = subprocess.run(
            ['bash', str(self.root / 'scripts/setup.sh')], env=self.environment,
            capture_output=True, text=True, check=False,
        )
        self.assertNotIn(SECRET, result.stdout + result.stderr)
        return result

    def test_local_default_initializes_imports_and_preserves_credentials(self) -> None:
        result = self.run_setup()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.data / 'imports').is_dir())
        self.assertTrue((self.root / 'backups').is_dir())
        self.assertIn(SECRET, (self.root / '.env').read_text())
        self.assertEqual((self.root / '.env').stat().st_mode & 0o777, 0o600)

    def test_external_mounts_are_verified_without_local_video_directories(self) -> None:
        self.external_storage()
        result = self.run_setup()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.data.is_dir())
        self.assertFalse((self.data / 'media').exists())
        self.assertFalse((self.data / 'imports').exists())
        self.assertFalse((self.root / 'backups').exists())
        for path in (self.media, self.imports):
            self.assertEqual(list(path.iterdir()), [path / MARKER])
            self.assertEqual((path / MARKER).read_text(), STORAGE_ID + '\n')

    def test_absent_external_directory_is_not_created(self) -> None:
        self.external_storage()
        shutil.rmtree(self.imports)
        result = self.run_setup()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('directory is missing', result.stderr)
        self.assertFalse(self.imports.exists())
        self.assertFalse(self.data.exists())

    def test_missing_mismatched_and_symlink_markers_are_rejected(self) -> None:
        self.external_storage()
        marker = self.media / MARKER
        for kind in ('missing', 'mismatched', 'symlink'):
            with self.subTest(kind=kind):
                marker.unlink(missing_ok=True)
                if kind == 'mismatched':
                    marker.write_text('another-drive')
                if kind == 'symlink':
                    marker.symlink_to(self.imports / MARKER)
                result = self.run_setup()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('storage marker', result.stderr)
                self.assertFalse(self.data.exists())

    def test_external_mounts_require_storage_id_and_no_automatic_path_creation(self) -> None:
        self.external_storage()
        del self.service['environment']['HIKATUBE_STORAGE_ID']
        self.assertNotEqual(self.run_setup().returncode, 0)
        self.service['environment']['HIKATUBE_STORAGE_ID'] = STORAGE_ID
        self.service['volumes'][1]['bind']['create_host_path'] = True
        result = self.run_setup()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('guarded bind mounts', result.stderr)
        self.assertFalse(self.data.exists())

    def test_external_mounts_require_both_directories(self) -> None:
        self.external_storage()
        self.service['volumes'].pop()
        result = self.run_setup()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('both guarded bind mounts', result.stderr)
        self.assertFalse(self.data.exists())

    def test_unmounted_mac_volume_is_never_manufactured(self) -> None:
        # A unique, absent /Volumes path is checked but never written by this test.
        volume = Path('/Volumes') / self.root.name
        self.assertFalse(volume.exists())
        self.service['volumes'][0]['source'] = str(volume / 'HikaTube')
        result = self.run_setup()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('not mounted', result.stderr)
        self.assertFalse(volume.exists())

    @unittest.skipIf(os.geteuid() == 0, 'root can write permission-restricted fixtures')
    def test_unwritable_external_storage_fails_without_leaving_a_probe(self) -> None:
        self.external_storage()
        self.media.chmod(0o500)
        self.addCleanup(self.media.chmod, 0o700)
        result = self.run_setup()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('not writable', result.stderr)
        self.assertEqual(list(self.media.iterdir()), [self.media / MARKER])
        self.assertFalse(self.data.exists())

    def test_invalid_compose_configuration_does_not_print_expanded_secrets(self) -> None:
        self.environment['STORAGE_TEST_CONFIG_FAILURE'] = '1'
        result = self.run_setup()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Compose configuration is invalid', result.stderr)
        self.assertFalse(self.data.exists())


class ComposeStorageTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.docker = shutil.which('docker')
        if not cls.docker:
            raise unittest.SkipTest('Docker Compose CLI is unavailable')
        result = subprocess.run([cls.docker, 'compose', 'version'], capture_output=True)
        if result.returncode:
            raise unittest.SkipTest('Docker Compose CLI is unavailable')

    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory(prefix='hikatube-compose-test-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        for name in ('compose.yaml', 'compose.external.yaml'):
            shutil.copyfile(PROJECT / name, self.root / name)
        self.values = {
            'HIKATUBE_API_TOKEN': SECRET,
            'HIKATUBE_STREAM_SECRET': SECRET,
            'HIKATUBE_HOST_DATA_DIR': './data',
            'COMPOSE_FILE': 'compose.yaml:compose.external.yaml',
            'HIKATUBE_HOST_MEDIA_DIR': str(self.root / 'External Drive/media'),
            'HIKATUBE_HOST_IMPORTS_DIR': str(self.root / 'External Drive/imports'),
            'HIKATUBE_STORAGE_ID': STORAGE_ID,
        }

    def resolve(self) -> subprocess.CompletedProcess[str]:
        (self.root / '.env').write_text('\n'.join(f'{key}={value}' for key, value in self.values.items()) + '\n')
        return subprocess.run(
            [self.docker, 'compose', 'config', '--format', 'json'],
            cwd=self.root, env=clean_environment(), capture_output=True, text=True, check=False,
        )

    def test_external_overlay_keeps_database_local_and_disables_creation(self) -> None:
        result = self.resolve()
        self.assertEqual(result.returncode, 0, result.stderr)
        api = json.loads(result.stdout)['services']['api']
        volumes = {volume['target']: volume for volume in api['volumes']}
        self.assertEqual(Path(volumes['/data']['source']).resolve(), (self.root / 'data').resolve())
        for name in ('media', 'imports'):
            self.assertEqual(Path(volumes['/data/' + name]['source']).resolve(), Path(self.values['HIKATUBE_HOST_' + name.upper() + '_DIR']).resolve())
            self.assertIs(volumes['/data/' + name]['bind']['create_host_path'], False)
        self.assertEqual(api['environment']['HIKATUBE_STORAGE_ID'], STORAGE_ID)

    def test_external_overlay_requires_each_explicit_setting(self) -> None:
        for name in ('HIKATUBE_HOST_MEDIA_DIR', 'HIKATUBE_HOST_IMPORTS_DIR', 'HIKATUBE_STORAGE_ID'):
            with self.subTest(name=name):
                value = self.values.pop(name)
                result = self.resolve()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(name, result.stderr)
                self.values[name] = value

    def test_default_compose_needs_no_external_drive(self) -> None:
        self.values = {
            name: value for name, value in self.values.items()
            if name in ('HIKATUBE_API_TOKEN', 'HIKATUBE_STREAM_SECRET', 'HIKATUBE_HOST_DATA_DIR')
        }
        result = self.resolve()
        self.assertEqual(result.returncode, 0, result.stderr)
        volumes = json.loads(result.stdout)['services']['api']['volumes']
        self.assertEqual([volume['target'] for volume in volumes], ['/data'])


if __name__ == '__main__':
    unittest.main(verbosity=2)
