#!/usr/bin/env bash
#
# Snapshot the Hermes data volume — config, sessions, memories, skills — verify
# the archive, rotate old copies, and optionally copy the new one off the host.
#
# Run by hermes-backup.service. Safe to run by hand as root (the default
# backup directory is root-only):
#
#   sudo ./backup.sh
#
# Environment:
#   HERMES_REPO_DIR      checkout to run compose in   (/opt/homelab/hosts/roadkill/hermes)
#   HERMES_BACKUP_DIR    where archives are written   (/var/lib/hermes-backup)
#   HERMES_BACKUP_KEEP   days of archives to keep     (14)
#   HERMES_VOLUME        Docker volume to snapshot    (hermes-data)
#   HERMES_BACKUP_REMOTE rsync target, e.g. user@mac:/vol/hermes
#
# The container is stopped for the duration. Hermes keeps sessions in a SQLite
# database in WAL mode, and SQLite cannot be trusted to a filesystem copy while
# it is being written. The window is a few seconds at 03:55.
#
# The login secrets and OPENWEBUI_API_KEY live in the gitignored .env next to
# compose.yaml, not in this volume (unless you later add keys through the
# Webapp, in which case Hermes stores them in /opt/data/.env and this archive
# includes them). Back up .env separately.
#
set -euo pipefail

repo_dir="${HERMES_REPO_DIR:-/opt/homelab/hosts/roadkill/hermes}"
backup_dir="${HERMES_BACKUP_DIR:-/var/lib/hermes-backup}"
keep="${HERMES_BACKUP_KEEP:-14}"
volume="${HERMES_VOLUME:-hermes-data}"
remote="${HERMES_BACKUP_REMOTE:-}"

# Pinned: an unpinned alpine in a backup path means the thing that produces
# your only copy changes without you.
archiver=alpine:3.24

cd "$repo_dir"
mkdir -p "$backup_dir"

stamp=$(date -u +%Y-%m-%dT%H%M%SZ)
target="${backup_dir}/${volume}-${stamp}.tgz"

stopped=0
cleanup() {
    if [[ $stopped -eq 1 ]]; then
        docker compose start hermes >/dev/null 2>&1 || true
        stopped=0
    fi
}
trap cleanup EXIT

fail() {
    printf 'backup failed: %s\n' "$1" >&2
    rm -f "$target"
    exit 1
}

printf 'stopping hermes for a consistent copy\n'
docker compose stop hermes >/dev/null || fail "could not stop hermes"
stopped=1

# Archive as root inside a throwaway container: the volume is not readable by
# the invoking user, and the container sees it at the same path the app does.
if ! docker run --rm -v "$volume":/data:ro -v "$backup_dir":/backup "$archiver" \
    tar czf "/backup/$(basename "$target")" -C /data .; then
    fail "tar returned nonzero"
fi

# Restart before verifying: verification failures are about the archive, and
# the service should not stay down for them.
cleanup

[[ -s $target ]] || fail "archive is empty"

gzip -t "$target" || fail "archive is not valid gzip"

# state.db is the file whose absence makes an archive useless. Checking it
# catches a volume that was empty or unmounted, which tar would happily archive
# as nothing at all.
#
# Do not use grep -q here: with pipefail, an early grep exit sends SIGPIPE to
# tar, which then fails the pipeline even though the entry was found. Redirect
# grep's output instead so it consumes the whole listing.
tar -tzf "$target" | grep -Fx './state.db' >/dev/null || fail "archive has no ./state.db"

size=$(du -h "$target" | cut -f1)
printf 'wrote %s (%s)\n' "$target" "$size"

# Rotation runs after the new archive is verified, so a failing backup never
# deletes the last good copy.
deleted=$(find "$backup_dir" -maxdepth 1 -type f -name '*.tgz' \
    -mtime +"$keep" -print -delete | wc -l)
printf 'rotated %s archive(s) older than %s days\n' "$deleted" "$keep"

if [[ -n $remote ]]; then
    command -v rsync >/dev/null 2>&1 \
        || fail "HERMES_BACKUP_REMOTE is set but rsync is not installed"
    rsync -a --partial "$target" "${remote%/}/" \
        || fail "off-box copy to ${remote} failed"
    printf 'copied to %s\n' "$remote"
fi
