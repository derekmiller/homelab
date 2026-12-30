#!/usr/bin/env bash
#
# Snapshot /etc/wireguard — wg0.conf, the server private key, and every peer's
# PresharedKey — verify the archive, rotate old copies, and optionally copy the
# new one off the Pi.
#
# Run by wg-backup.service. Safe to run by hand as root:
#
#   sudo ./backup.sh
#
# Environment:
#   WG_BACKUP_DIR    where archives are written     (/var/lib/wireguard-backup)
#   WG_BACKUP_KEEP   days of archives to keep       (14)
#   WG_BACKUP_REMOTE rsync target, e.g. user@mac:/vol/wireguard
#
# The archive contains every WireGuard secret on the Pi, so the directory is
# root-only and any off-box copy must be somewhere private as well.
set -euo pipefail

backup_dir="${WG_BACKUP_DIR:-/var/lib/wireguard-backup}"
keep="${WG_BACKUP_KEEP:-14}"
remote="${WG_BACKUP_REMOTE:-}"
wg_dir=/etc/wireguard

if [[ $EUID -ne 0 ]]; then
    echo "run as root: sudo $0" >&2
    exit 1
fi
[[ -f $wg_dir/wg0.conf ]] || {
    echo "$wg_dir/wg0.conf not found — is this the WireGuard host?" >&2
    exit 1
}

install -d -m 0700 "$backup_dir"
stamp=$(date -u +%Y-%m-%dT%H%M%SZ)
target="${backup_dir}/wireguard-${stamp}.tgz"

fail() {
    printf 'backup failed: %s\n' "$1" >&2
    rm -f "$target"
    exit 1
}

# Exclude the pre-change config copies install.sh keeps beside wg0.conf so old
# archives do not nest inside new ones; wg0.conf, wg0.key, and peers/ are all
# included.
( umask 077; tar czf "$target" -C "$wg_dir" \
    --exclude='./backups' . ) || fail "tar returned nonzero"
[[ -s $target ]] || fail "archive is empty"
gzip -t "$target" || fail "archive is not valid gzip"

listing=$(tar -tzf "$target")
grep -Fx './wg0.conf' <<<"$listing" >/dev/null || fail "archive has no ./wg0.conf"
grep -Fx './wg0.key' <<<"$listing" >/dev/null || fail "archive has no ./wg0.key"
chmod 0600 "$target"

size=$(du -h "$target" | cut -f1)
printf 'wrote %s (%s)\n' "$target" "$size"

deleted=$(find "$backup_dir" -maxdepth 1 -type f -name 'wireguard-*.tgz' \
    -mtime +"$keep" -print -delete | wc -l)
printf 'rotated %s archive(s) older than %s days\n' "$deleted" "$keep"

if [[ -n $remote ]]; then
    command -v rsync >/dev/null 2>&1 ||
        fail "WG_BACKUP_REMOTE is set but rsync is not installed"
    rsync -a --partial "$target" "${remote%/}/" ||
        fail "off-box copy to ${remote} failed"
    printf 'copied to %s\n' "$remote"
fi
