#!/usr/bin/env bash
#
# Dump the android-sms-gateway MariaDB database, verify the archive, rotate
# old copies, and optionally copy the new one off the host.
#
# Run by android-sms-gateway-backup.service, but safe to run by hand:
#
#   ./backup.sh
#
# Environment:
#   ANDROID_SMS_GATEWAY_REPO_DIR      checkout to run compose in (/opt/homelab/hosts/roadkill/android-sms-gateway)
#   ANDROID_SMS_GATEWAY_BACKUP_DIR    where archives are written   (/var/lib/android-sms-gateway-backup)
#   ANDROID_SMS_GATEWAY_BACKUP_KEEP   days of archives to keep     (14)
#   ANDROID_SMS_GATEWAY_BACKUP_REMOTE rsync target, e.g. user@mac:/vol/android-sms-gateway
#
# mariadb-dump runs with --single-transaction, so nothing is stopped: InnoDB
# gives a consistent snapshot while the server keeps running. Credentials come
# from the db container's own environment, never from this script's arguments.
#
set -euo pipefail

repo_dir="${ANDROID_SMS_GATEWAY_REPO_DIR:-/opt/homelab/hosts/roadkill/android-sms-gateway}"
backup_dir="${ANDROID_SMS_GATEWAY_BACKUP_DIR:-/var/lib/android-sms-gateway-backup}"
keep="${ANDROID_SMS_GATEWAY_BACKUP_KEEP:-14}"
remote="${ANDROID_SMS_GATEWAY_BACKUP_REMOTE:-}"

cd "$repo_dir"
mkdir -p "$backup_dir"

stamp=$(date -u +%Y-%m-%dT%H%M%SZ)
target="${backup_dir}/android-sms-gateway-db-${stamp}.sql.gz"

fail() {
    printf 'backup failed: %s\n' "$1" >&2
    rm -f "$target"
    exit 1
}

# The db container holds MARIADB_ROOT_PASSWORD and MARIADB_DATABASE, so the
# dump command never puts the password on the host command line.
printf 'dumping android_sms_gateway database\n'
if ! docker compose exec -T db sh -c \
    'exec mariadb-dump --user=root --password="$MARIADB_ROOT_PASSWORD" \
        --single-transaction --quick --routines --triggers \
        "$MARIADB_DATABASE"' | gzip -c > "$target"; then
    fail "mariadb-dump returned nonzero"
fi

[[ -s $target ]] || fail "archive is empty"
gzip -t "$target" || fail "archive is not valid gzip"

# A dump with no table definitions is a connection or permission failure that
# mariadb-dump still exited 0 from. The final marker catches a truncated dump.
tables=$(gzip -dc "$target" | grep -c '^CREATE TABLE ' || true)
[[ $tables -gt 0 ]] || fail "archive contains no table definitions"

tail=$(gzip -dc "$target" | tail -n 5)
[[ $tail == *"Dump completed"* ]] || fail "archive is truncated (no Dump completed marker)"

size=$(du -h "$target" | cut -f1)
printf 'wrote %s (%s, %s tables)\n' "$target" "$size" "$tables"

# Rotation runs after the new archive is verified, so a failing backup never
# deletes the last good copy.
deleted=$(find "$backup_dir" -maxdepth 1 -type f -name '*.sql.gz' \
    -mtime +"$keep" -print -delete | wc -l)
printf 'rotated %s archive(s) older than %s days\n' "$deleted" "$keep"

if [[ -n $remote ]]; then
    command -v rsync >/dev/null 2>&1 \
        || fail "ANDROID_SMS_GATEWAY_BACKUP_REMOTE is set but rsync is not installed"
    rsync -a --partial "$target" "${remote%/}/" \
        || fail "off-box copy to ${remote} failed"
    printf 'copied to %s\n' "$remote"
fi
