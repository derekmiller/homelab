#!/usr/bin/env bash
#
# Dump the Metabase application Postgres database, verify the dump, rotate old
# copies, and optionally copy the new one off the host.
#
# Run by metabase-backup.service. Safe to run by hand as root (the default
# backup directory is root-only):
#
#   sudo ./backup.sh
#
# Environment:
#   METABASE_REPO_DIR      checkout to run compose in   (/opt/homelab/hosts/roadkill/metabase)
#   METABASE_BACKUP_DIR    where dumps are written      (/var/lib/metabase-backup)
#   METABASE_BACKUP_KEEP   days of dumps to keep        (14)
#   METABASE_BACKUP_REMOTE rsync target, e.g. user@mac:/vol/metabase
#
# pg_dump runs against the live database; it takes a consistent snapshot
# without stopping Metabase. The dump contains users, dashboards, questions,
# settings, and data-source definitions.
#
set -euo pipefail

repo_dir="${METABASE_REPO_DIR:-/opt/homelab/hosts/roadkill/metabase}"
backup_dir="${METABASE_BACKUP_DIR:-/var/lib/metabase-backup}"
keep="${METABASE_BACKUP_KEEP:-14}"
remote="${METABASE_BACKUP_REMOTE:-}"

cd "$repo_dir"
mkdir -p "$backup_dir"

stamp=$(date -u +%Y-%m-%dT%H%M%SZ)
target="${backup_dir}/metabase-${stamp}.sql.gz"

fail() {
    printf 'backup failed: %s\n' "$1" >&2
    rm -f "$target"
    exit 1
}

if ! docker compose exec -T postgres pg_dump -U metabase -d metabase | gzip > "$target"; then
    fail "pg_dump returned nonzero"
fi

[[ -s $target ]] || fail "dump is empty"

gzip -t "$target" || fail "dump is not valid gzip"

# pg_dump only prints this marker after a complete dump; its absence means the
# stream was cut short, and an archive that restores half a schema is worse
# than no archive.
#
# Do not use grep -q here: with pipefail, an early grep exit sends SIGPIPE to
# gzip, which then fails the pipeline even though the marker was found. Redirect
# grep's output instead so it consumes the whole stream.
gzip -dc "$target" | grep -F -- '-- PostgreSQL database dump complete' >/dev/null \
    || fail "dump is missing the pg_dump completion marker"

size=$(du -h "$target" | cut -f1)
printf 'wrote %s (%s)\n' "$target" "$size"

# Rotation runs after the new dump is verified, so a failing backup never
# deletes the last good copy.
deleted=$(find "$backup_dir" -maxdepth 1 -type f -name '*.sql.gz' \
    -mtime +"$keep" -print -delete | wc -l)
printf 'rotated %s dump(s) older than %s days\n' "$deleted" "$keep"

if [[ -n $remote ]]; then
    command -v rsync >/dev/null 2>&1 \
        || fail "METABASE_BACKUP_REMOTE is set but rsync is not installed"
    rsync -a --partial "$target" "${remote%/}/" \
        || fail "off-box copy to ${remote} failed"
    printf 'copied to %s\n' "$remote"
fi
