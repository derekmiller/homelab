#!/usr/bin/env bash
#
# Snapshot Pi-hole configuration and the gravity database, verify the archive,
# rotate old copies, and optionally copy the new one off the Pi.
#
# Run by pihole-backup.service. Safe to run by hand as root:
#
#   sudo ./backup.sh
#
# Environment:
#   PIHOLE_REPO_DIR      checkout to run from          (/opt/homelab/hosts/pihole)
#   PIHOLE_BACKUP_DIR    where archives are written     (/var/lib/pihole-backup)
#   PIHOLE_BACKUP_KEEP   days of archives to keep       (14)
#   PIHOLE_BACKUP_REMOTE rsync target, e.g. user@mac:/vol/pihole
#
# The archive contains pihole.toml (admin password hash, TLS paths), local
# DNS records, and gravity.db, so the directory is root-only.
set -euo pipefail

backup_dir="${PIHOLE_BACKUP_DIR:-/var/lib/pihole-backup}"
keep="${PIHOLE_BACKUP_KEEP:-14}"
remote="${PIHOLE_BACKUP_REMOTE:-}"
pihole_dir=/etc/pihole

if [[ $EUID -ne 0 ]]; then
    echo "run as root: sudo $0" >&2
    exit 1
fi
command -v sqlite3 >/dev/null 2>&1 || {
    echo "sqlite3 not installed (apt-get install -y sqlite3)" >&2
    exit 1
}
[[ -f $pihole_dir/pihole.toml ]] || {
    echo "$pihole_dir/pihole.toml not found — is this the Pi-hole host?" >&2
    exit 1
}
[[ -f $pihole_dir/gravity.db ]] || {
    echo "$pihole_dir/gravity.db not found" >&2
    exit 1
}

install -d -m 0700 "$backup_dir"
stamp=$(date -u +%Y-%m-%dT%H%M%SZ)
target="${backup_dir}/pihole-${stamp}.tgz"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

fail() {
    printf 'backup failed: %s\n' "$1" >&2
    rm -f "$target"
    exit 1
}

cp -a "$pihole_dir/pihole.toml" "$stage/pihole.toml" || fail "could not copy pihole.toml"
for extra in dnsmasq.conf tls_ca.crt tls.crt tls.pem; do
    if [[ -e $pihole_dir/$extra ]]; then
        cp -a "$pihole_dir/$extra" "$stage/$extra" || fail "could not copy $extra"
    fi
done
if [[ -d $pihole_dir/hosts ]]; then
    cp -a "$pihole_dir/hosts" "$stage/hosts" || fail "could not copy hosts/"
fi

# Online consistent copy of the gravity DB; the live file has a WAL alongside
# it and copying the database file directly can miss committed rows.
sqlite3 "$pihole_dir/gravity.db" ".backup '$stage/gravity.db'" ||
    fail "sqlite3 backup of gravity.db failed"

tar czf "$target" -C "$stage" . || fail "tar returned nonzero"
[[ -s $target ]] || fail "archive is empty"
gzip -t "$target" || fail "archive is not valid gzip"

listing=$(tar -tzf "$target")
grep -Fx './pihole.toml' <<<"$listing" >/dev/null ||
    fail "archive has no ./pihole.toml"
grep -Fx './gravity.db' <<<"$listing" >/dev/null ||
    fail "archive has no ./gravity.db"
chmod 0600 "$target"

size=$(du -h "$target" | cut -f1)
printf 'wrote %s (%s)\n' "$target" "$size"

# Rotation runs after the new archive is verified, so a failing backup never
# deletes the last good copy.
deleted=$(find "$backup_dir" -maxdepth 1 -type f -name 'pihole-*.tgz' \
    -mtime +"$keep" -print -delete | wc -l)
printf 'rotated %s archive(s) older than %s days\n' "$deleted" "$keep"

if [[ -n $remote ]]; then
    command -v rsync >/dev/null 2>&1 ||
        fail "PIHOLE_BACKUP_REMOTE is set but rsync is not installed"
    rsync -a --partial "$target" "${remote%/}/" ||
        fail "off-box copy to ${remote} failed"
    printf 'copied to %s\n' "$remote"
fi
