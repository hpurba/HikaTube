#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
python3 - <<'PY'
from pathlib import Path
import json
import os
import secrets
import subprocess
import tempfile


def checked_host_path(source):
    """Never manufacture a mountpoint on the Mac's internal disk."""
    path = Path(source).absolute()
    for candidate in (path, path.resolve()):
        if candidate.parts[:2] == ('/', 'Volumes'):
            if len(candidate.parts) < 3:
                raise SystemExit('Choose a directory on a mounted volume, not /Volumes itself.')
            mount = Path(*candidate.parts[:3])
            if not os.path.ismount(mount):
                raise SystemExit(
                    f'Storage volume is not mounted at {mount}. Connect and mount the drive '
                    'before running setup; no storage directory was created.'
                )
    return path


def check_external_directory(path, storage_id, label):
    if not path.is_dir():
        raise SystemExit(
            f'External {label} directory is missing. Reconnect the configured drive or '
            'finish the storage migration before running setup; setup will not create it.'
        )
    marker = path / '.hikatube-storage-id'
    try:
        if marker.is_symlink() or not marker.is_file() or marker.stat().st_size > 256:
            raise ValueError('invalid marker')
        if marker.read_text().strip() != storage_id:
            raise ValueError('wrong storage')
    except (OSError, UnicodeError, ValueError):
        raise SystemExit(
            f'External {label} storage marker is missing or does not match HIKATUBE_STORAGE_ID. '
            'Reconnect the correct drive or restore its original configuration; '
            'setup will not replace the marker.'
        ) from None
    try:
        with tempfile.NamedTemporaryFile(prefix='.hikatube-write-check-', dir=path) as probe:
            probe.write(b'HikaTube storage write check\n')
            probe.flush()
            os.fsync(probe.fileno())
    except OSError:
        raise SystemExit(
            f'External {label} storage is not writable. Check the mounted drive and '
            'permissions for your configured runtime UID/GID before starting Docker.'
        ) from None

target = Path('.env')
if target.is_symlink():
    raise SystemExit('Refusing a symlink .env; keep private configuration in a regular file.')
if target.exists():
    print('Keeping existing .env. Credentials were not changed.')
    text = target.read_text()
    additions = []
    for name, value in [('HIKATUBE_UID', os.getuid()), ('HIKATUBE_GID', os.getgid())]:
        if not any(line.strip().startswith(name + '=') for line in text.splitlines()):
            additions.append(f'{name}={value}')
    if additions:
        with target.open('a') as handle:
            handle.write('\n' + '\n'.join(additions) + '\n')
else:
    text = Path('.env.example').read_text()
    text = text.replace('HIKATUBE_API_TOKEN=\n', 'HIKATUBE_API_TOKEN=' + secrets.token_urlsafe(48) + '\n', 1)
    text = text.replace('HIKATUBE_STREAM_SECRET=\n', 'HIKATUBE_STREAM_SECRET=' + secrets.token_urlsafe(48) + '\n', 1)
    text = text.replace('HIKATUBE_UID=10001\n', f'HIKATUBE_UID={os.getuid()}\n', 1)
    text = text.replace('HIKATUBE_GID=10001\n', f'HIKATUBE_GID={os.getgid()}\n', 1)
    with target.open('x') as handle:
        handle.write(text)
    print('Created .env with private credentials (mode 600).')
target.chmod(0o600)
# Ask Compose to resolve env-file interpolation; never source .env as executable shell
# or print its fully expanded configuration, which contains credentials.
result = subprocess.run(
    ['docker', 'compose', 'config', '--format', 'json'], capture_output=True, text=True,
)
if result.returncode:
    raise SystemExit('Compose configuration is invalid. Review .env locally; expanded values were not printed.')
try:
    config = json.loads(result.stdout)
    service = config['services']['api']
    volumes = {v['target']: v for v in service['volumes']}
    data = checked_host_path(volumes['/data']['source'])
    external = any(target in volumes for target in ('/data/media', '/data/imports'))
    if external:
        storage_id = str(service.get('environment', {}).get('HIKATUBE_STORAGE_ID') or '').strip()
        if not storage_id:
            raise SystemExit('External storage requires HIKATUBE_STORAGE_ID in .env.')
        for name in ('media', 'imports'):
            volume = volumes.get('/data/' + name, {})
            if volume.get('type') != 'bind' or volume.get('bind', {}).get('create_host_path') is not False:
                raise SystemExit(
                    'External storage requires both guarded bind mounts from compose.external.yaml. '
                    'Set COMPOSE_FILE=compose.yaml:compose.external.yaml in .env.'
                )
            check_external_directory(checked_host_path(volume['source']), storage_id, name)
        data.mkdir(parents=True, exist_ok=True, mode=0o700)
        print('External media and imports are present, identified and writable. SQLite stays in the data directory.')
    else:
        (data / 'imports').mkdir(parents=True, exist_ok=True, mode=0o700)
        Path('backups').mkdir(exist_ok=True)
except (KeyError, TypeError, ValueError, OSError):
    raise SystemExit(
        'Unable to prepare configured storage. Review the Compose mounts and directory permissions '
        'locally; expanded configuration values were not printed.'
    ) from None
PY
docker compose config --quiet
printf '%s\n' 'Configuration valid. Start: docker compose up -d --build' 'Read docs/OPERATIONS.md before configuring iPhone access.'
