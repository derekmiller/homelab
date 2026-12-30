#!/usr/bin/env bash
#
# Write systemd unit health metrics into node-exporter's textfile collector.
# Run every minute by service-status.timer. Kept separate from node-exporter's
# systemd collector so it does not depend on unprivileged D-Bus access.
set -euo pipefail

out_dir="${STATUS_TEXTFILE_DIR:-/var/lib/node-exporter/textfile}"
units=(
    wg-quick@wg0.service
)

workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT

{
    printf '# HELP homelab_unit_active 1 if the systemd unit is active, else 0.\n'
    printf '# TYPE homelab_unit_active gauge\n'
    for unit in "${units[@]}"; do
        if systemctl is-active --quiet "$unit"; then
            value=1
        else
            value=0
        fi
        printf 'homelab_unit_active{unit="%s"} %s\n' "$unit" "$value"
    done
    printf '# HELP homelab_status_last_run_timestamp_seconds Unix time of the last status collection.\n'
    printf '# TYPE homelab_status_last_run_timestamp_seconds gauge\n'
    printf 'homelab_status_last_run_timestamp_seconds %s\n' "$(date +%s)"
} > "$workdir/service-status.prom"

install -d -m 0755 "$out_dir"
install -m 0644 "$workdir/service-status.prom" "$out_dir/service-status.prom"
