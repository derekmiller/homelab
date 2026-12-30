#!/usr/bin/env bash
#
# Deploy the tracked Pi-hole settings and host agents on the pihole Pi.
#
# Run as root after pulling the repo:
#
#   cd /opt/homelab && git pull && cd hosts/pihole && sudo ./install.sh
#
#   sudo ./install.sh --dry-run    # print what would change, apply nothing
#
# The repo owns only dns.upstreams, dns.hosts (config/dns-hosts.txt), and
# dns.listeningMode. They are applied through `pihole-FTL --config`; the admin
# password hash, TLS files, gravity DB, and every other setting stay on the Pi.
set -euo pipefail

repo_dir=$(cd "$(dirname "$0")" && pwd)
dry_run=0
case ${1:-} in
    --dry-run) dry_run=1 ;;
    "") ;;
    *) echo "usage: sudo $0 [--dry-run]" >&2; exit 2 ;;
esac

if [[ $EUID -ne 0 ]]; then
    echo "run as root: sudo $0" >&2
    exit 1
fi
if ! command -v pihole-FTL >/dev/null 2>&1; then
    echo "pihole-FTL not found — is this the Pi-hole host (pihole)?" >&2
    exit 1
fi

# Keep in step with the prom/node-exporter image pin in
# hosts/roadkill/monitoring/compose.yaml.
node_exporter_version=1.13.1
node_exporter_bin=/usr/local/bin/node_exporter
textfile_dir=/var/lib/node-exporter/textfile

units_changed=0
node_exporter_changed=0
reload_dns=0
restart_ftl=0

run() {
    if (( dry_run )); then
        printf 'would run: %s\n' "$*"
    else
        "$@"
    fi
}

normalize() { tr -d '[:space:]"' <<<"$1" | tr -d "'"; }

ftl_get() {
    local key=$1 out
    out=$(pihole-FTL --config "$key")
    out=${out#"$key = "}
    printf '%s' "$out"
}

apply_ftl() {
    local key=$1 value=$2 current rc=0
    current=$(ftl_get "$key")
    if [[ $(normalize "$current") == "$(normalize "$value")" ]]; then
        printf 'unchanged %s\n' "$key"
        return 0
    fi
    printf 'setting %s = %s\n' "$key" "$value"
    if (( dry_run )); then
        printf '  (dry run, not applied)\n'
    else
        pihole-FTL --config "$key" "$value" >/dev/null || rc=$?
        if (( rc != 0 )); then
            printf 'failed to set %s (pihole-FTL exited %s)\n' "$key" "$rc" >&2
            exit 1
        fi
        # Verify the write instead of trusting a silent no-op.
        current=$(ftl_get "$key")
        if [[ $(normalize "$current") != "$(normalize "$value")" ]]; then
            printf 'setting %s did not take effect (still: %s)\n' "$key" "$current" >&2
            exit 1
        fi
    fi
    case $key in
        dns.listeningMode) restart_ftl=1 ;;
        *) reload_dns=1 ;;
    esac
}

sync_unit() {
    local name=$1
    if [[ -f /etc/systemd/system/$name ]] &&
        cmp -s "$repo_dir/$name" "/etc/systemd/system/$name"; then
        return 0
    fi
    echo "installing unit /etc/systemd/system/$name"
    units_changed=1
    if (( ! dry_run )); then
        install -m 0644 "$repo_dir/$name" "/etc/systemd/system/$name"
    fi
}

tmpdirs=()
cleanup() {
    for d in "${tmpdirs[@]}"; do
        rm -rf "$d"
    done
}
trap cleanup EXIT

install_node_exporter() {
    local arch installed_version tarball base tmp
    case $(uname -m) in
        aarch64|arm64) arch=arm64 ;;
        armv7l) arch=armv7 ;;
        armv6l) arch=armv6 ;;
        x86_64) arch=amd64 ;;
        *) echo "unsupported architecture: $(uname -m)" >&2; exit 1 ;;
    esac

    installed_version=""
    if [[ -x $node_exporter_bin ]]; then
        installed_version=$("$node_exporter_bin" --version 2>/dev/null |
            sed -n 's/.*version \([0-9][0-9.]*\).*/\1/p' | head -n1 || true)
    fi
    if [[ $installed_version == "$node_exporter_version" ]]; then
        echo "node_exporter $node_exporter_version already installed"
        return 0
    fi

    echo "installing node_exporter $node_exporter_version ($arch)"
    node_exporter_changed=1
    if (( dry_run )); then
        echo "  (dry run, not downloaded)"
        return 0
    fi

    tarball="node_exporter-${node_exporter_version}.linux-${arch}.tar.gz"
    base="https://github.com/prometheus/node_exporter/releases/download/v${node_exporter_version}"
    tmp=$(mktemp -d)
    tmpdirs+=("$tmp")
    curl -fsSL -o "$tmp/$tarball" "$base/$tarball"
    curl -fsSL -o "$tmp/sha256sums.txt" "$base/sha256sums.txt"
    awk -v f="$tarball" '$2 == f { print $1 "  " f }' "$tmp/sha256sums.txt" > "$tmp/sha256"
    [[ -s $tmp/sha256 ]] || { echo "no checksum for $tarball" >&2; exit 1; }
    ( cd "$tmp" && sha256sum -c sha256 >/dev/null )
    tar xzf "$tmp/$tarball" -C "$tmp"
    install -m 0755 "$tmp/node_exporter-${node_exporter_version}.linux-${arch}/node_exporter" \
        "$node_exporter_bin"
}

echo "== Pi-hole settings =="
while IFS= read -r line || [[ -n $line ]]; do
    line=${line%%#*}
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [[ -z $line ]] && continue
    key=${line%%=*}
    value=${line#*=}
    key=${key%"${key##*[![:space:]]}"}
    value=${value#"${value%%[![:space:]]*}"}
    apply_ftl "$key" "$value"
done < "$repo_dir/config/settings"

mapfile -t records < <(
    sed -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
        "$repo_dir/config/dns-hosts.txt" | grep -v '^$' || true
)
if (( ${#records[@]} == 0 )); then
    echo "no records in config/dns-hosts.txt" >&2
    exit 1
fi
# pihole-FTL's config CLI expects array entries as quoted strings, e.g.
# [ "192.168.0.2 name", ... ]. Unquoted entries make --config return nonzero
# without changing the setting.
dns_hosts_rendered="[ "
for record in "${records[@]}"; do
    escaped=${record//\\/\\\\}
    escaped=${escaped//\"/\\\"}
    dns_hosts_rendered+="\"$escaped\", "
done
dns_hosts_rendered="${dns_hosts_rendered%, } ]"
apply_ftl dns.hosts "$dns_hosts_rendered"

if (( restart_ftl )); then
    run systemctl restart pihole-FTL
elif (( reload_dns )); then
    run pihole reloaddns
fi

echo "== node-exporter =="
install_node_exporter

echo "== units =="
sync_unit node-exporter.service
sync_unit service-status.service
sync_unit service-status.timer
sync_unit pihole-backup.service
sync_unit pihole-backup.timer

if ! command -v sqlite3 >/dev/null 2>&1; then
    echo "sqlite3 is required for pihole-backup"
    if (( dry_run )); then
        echo "would install sqlite3 with apt-get"
    elif command -v apt-get >/dev/null 2>&1; then
        apt-get install -y sqlite3 >/dev/null
    else
        echo "install sqlite3 and rerun" >&2
        exit 1
    fi
fi

if (( units_changed )); then
    run systemctl daemon-reload
fi
if [[ ! -d $textfile_dir ]]; then
    echo "creating $textfile_dir"
    run install -d -m 0755 "$textfile_dir"
fi
for unit in node-exporter.service service-status.timer pihole-backup.timer; do
    run systemctl enable --now "$unit"
done
if (( node_exporter_changed || units_changed )); then
    run systemctl restart node-exporter.service
fi
if (( units_changed )); then
    run systemctl restart service-status.timer
    run systemctl restart pihole-backup.timer
fi
run systemctl start service-status.service
echo "done"
