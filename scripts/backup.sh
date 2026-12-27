#!/usr/bin/env bash
# Stop the worker during backup so database and media describe one state.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
if [ "$#" -gt 1 ]; then
  printf '%s\n' 'Usage: scripts/backup.sh [existing-backup-directory]' >&2
  exit 1
fi
backup_dir="${1:-}"
if [ -z "$backup_dir" ]; then
  # Ask Compose to resolve .env; never execute a configuration file as shell code.
  compose_environment="$(docker compose config --environment)"
  while IFS= read -r setting; do
    case "$setting" in
      HIKATUBE_HOST_BACKUP_DIR=*) backup_dir="${setting#HIKATUBE_HOST_BACKUP_DIR=}" ;;
    esac
  done <<< "$compose_environment"
fi
if [ -z "$backup_dir" ]; then
  backup_dir=backups
  mkdir -p "$backup_dir"
elif [ ! -d "$backup_dir" ]; then
  printf 'Backup directory is unavailable: %s. Mount the drive and create the directory first.\n' "$backup_dir" >&2
  exit 1
fi
partial_archive="$(mktemp "$backup_dir/.hikatube-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")"
archive="$backup_dir/$(basename "$partial_archive" | cut -c 2-).tar.gz"
service_stopped=false
cleanup() {
  backup_status=$?
  trap - EXIT
  rm -f "$partial_archive" || true
  if [ "$service_stopped" = true ]; then
    if ! docker compose start api >/dev/null; then
      printf '%s\n' 'Backup cleanup could not restart HikaTube. Run docker compose start api.' >&2
      backup_status=1
    fi
  fi
  exit "$backup_status"
}
trap cleanup EXIT
if [ -z "$(docker compose ps --status running -q api)" ]; then
  printf '%s\n' 'Start HikaTube before using this backup script.' >&2
  exit 1
fi
service_stopped=true
docker compose stop api
docker compose run --rm --no-deps -T --entrypoint tar api -czf - -C /data . > "$partial_archive"
# Publish only complete, valid archives. The private temporary file is removed on failure.
gzip -t "$partial_archive"
chmod 600 "$partial_archive"
mv "$partial_archive" "$archive"
printf 'Private backup saved: %s\n' "$archive"
