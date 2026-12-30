#!/usr/bin/env bash
#
# Deploy the tracked WireGuard configuration and host agents on the wireguard Pi.
#
# Run as root after pulling the repo:
#
#   cd /opt/homelab && git pull && cd hosts/wireguard && sudo ./install.sh
#   sudo ./install.sh --dry-run    # print what would change, apply nothing
#
# First run adopts the existing /etc/wireguard/wg0.conf: its PrivateKey is moved
# into /etc/wireguard/wg0.key and each peer's PresharedKey into
# /etc/wireguard/peers/<name>.psk (root-only, 0600) before rendering. Secrets
# are never printed; the existing config is backed up before replacement.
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
for cmd in wg wg-quick; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "$cmd not found — is this the WireGuard host (wireguard)?" >&2
        exit 1
    fi
done

# Keep in step with the prom/node-exporter image pin in
# hosts/roadkill/monitoring/compose.yaml.
node_exporter_version=1.13.1
node_exporter_bin=/usr/local/bin/node_exporter
textfile_dir=/var/lib/node-exporter/textfile

iface=wg0
wg_dir=/etc/wireguard
conf="$wg_dir/$iface.conf"
key_file="$wg_dir/$iface.key"
peers_dir="$wg_dir/peers"

units_changed=0
node_exporter_changed=0

run() {
    if (( dry_run )); then
        printf 'would run: %s\n' "$*"
    else
        "$@"
    fi
}

trim() {
    local s=$1
    s=${s#"${s%%[![:space:]]*}"}
    s=${s%"${s##*[![:space:]]}"}
    printf '%s' "$s"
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

# Print the PresharedKey of the existing [Peer] whose PublicKey matches $2.
extract_psk() {
    local cfg=$1 pubkey=$2
    awk -v pub="$pubkey" '
        function flush() { if (matchpub && psk != "") print psk }
        /^[[:space:]]*\[/ {
            flush()
            inpeer = ($0 ~ /^[[:space:]]*\[Peer\]/)
            matchpub = 0
            psk = ""
            next
        }
        inpeer && /^[[:space:]]*PublicKey[[:space:]]*=/ {
            v = $0
            sub(/^[^=]*=[[:space:]]*/, "", v)
            gsub(/[[:space:]]+$/, "", v)
            if (v == pub) matchpub = 1
            next
        }
        inpeer && /^[[:space:]]*PresharedKey[[:space:]]*=/ {
            v = $0
            sub(/^[^=]*=[[:space:]]*/, "", v)
            gsub(/[[:space:]]+$/, "", v)
            psk = v
            next
        }
        END { flush() }
    ' "$cfg"
}

# Print the PrivateKey value from an existing wg0.conf, preserving its base64
# trailing '='. Do not split on '=' and take $2: the key itself ends in '='.
extract_private_key() {
    awk '
        /^[[:space:]]*PrivateKey[[:space:]]*=/ {
            v = $0
            sub(/^[^=]*=[[:space:]]*/, "", v)
            sub(/[[:space:]]*#.*$/, "", v)
            sub(/[[:space:]]+$/, "", v)
            print v
            exit
        }
    ' "$1"
}

interface_section() {
    # Canonicalize the [Interface] section so harmless differences in comment,
    # whitespace, spacing around '=', or line order do not look like a change:
    # trim each "key = value", collapse to "key = value", and sort the lines.
    # A real setting change (or repeated key, like two PostUp hooks) still
    # differs, which is what selects the wg-quick restart path.
    awk '
        /^[[:space:]]*\[Peer\]/ { exit }
        {
            line = $0
            sub(/[[:space:]]*#.*$/, "", line)
            sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            if (line == "") next
            eq = index(line, "=")
            if (eq > 0) {
                key = substr(line, 1, eq - 1)
                val = substr(line, eq + 1)
                sub(/[[:space:]]+$/, "", key)
                sub(/^[[:space:]]+/, "", val)
                sub(/[[:space:]]+$/, "", val)
                line = key " = " val
            }
            print line
        }
    ' "$1" | LC_ALL=C sort
}

redact() {
    sed -E 's/^(PrivateKey|PresharedKey)[[:space:]]*=.*/\1 = <redacted>/' "$@"
}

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

echo "== peers =="
peer_names=()
peer_pubs=()
peer_allowed=()
current=-1
while IFS= read -r raw || [[ -n $raw ]]; do
    line=${raw%%#*}
    line=$(trim "$line")
    [[ -z $line ]] && continue
    if [[ $line =~ ^\[peer[[:space:]]+([A-Za-z0-9_-]+)\]$ ]]; then
        peer_names+=("${BASH_REMATCH[1]}")
        peer_pubs+=("")
        peer_allowed+=("")
        current=$(( ${#peer_names[@]} - 1 ))
    elif [[ $current -lt 0 ]]; then
        echo "config/peers.conf: '$line' outside a [peer <name>] block" >&2
        exit 1
    elif [[ $line =~ ^PublicKey[[:space:]]*=[[:space:]]*(.+)$ ]]; then
        peer_pubs[$current]=$(trim "${BASH_REMATCH[1]}")
    elif [[ $line =~ ^AllowedIPs[[:space:]]*=[[:space:]]*(.+)$ ]]; then
        peer_allowed[$current]=$(trim "${BASH_REMATCH[1]}")
    else
        echo "config/peers.conf: unknown line '$line'" >&2
        exit 1
    fi
done < "$repo_dir/config/peers.conf"

for i in "${!peer_names[@]}"; do
    name=${peer_names[$i]}
    [[ -n ${peer_pubs[$i]} ]] || { echo "peer '$name' has no PublicKey" >&2; exit 1; }
    [[ -n ${peer_allowed[$i]} ]] || { echo "peer '$name' has no AllowedIPs" >&2; exit 1; }
    for j in "${!peer_names[@]}"; do
        if (( j < i )) && [[ ${peer_names[$j]} == "$name" ]]; then
            echo "duplicate peer name '$name' in config/peers.conf" >&2
            exit 1
        fi
    done
done

echo "== server private key =="
private_key=""
key_source=""
if [[ -s $key_file ]]; then
    private_key=$(<"$key_file")
    key_source=$key_file
elif [[ -f $conf ]]; then
    private_key=$(extract_private_key "$conf")
    key_source=$conf
    if [[ -n $private_key ]]; then
        echo "adopting existing PrivateKey into $key_file"
        if (( ! dry_run )); then
            install -d -m 0700 "$wg_dir"
            ( umask 077; printf '%s\n' "$private_key" > "$key_file" )
        fi
    fi
fi
if [[ -z $private_key ]]; then
    if (( dry_run )); then
        private_key='<generated>'
        echo "would generate a new server private key in $key_file"
    else
        install -d -m 0700 "$wg_dir"
        ( umask 077; wg genkey > "$key_file" )
        private_key=$(<"$key_file")
        key_source=$key_file
        echo "generated $key_file"
        echo "server public key: $(printf '%s' "$private_key" | wg pubkey)"
    fi
fi
if [[ $private_key != '<generated>' ]]; then
    if ! printf '%s' "$private_key" | wg pubkey >/dev/null 2>&1; then
        echo "server private key from $key_source is not a valid WireGuard key; refusing to render $conf" >&2
        echo "(check that it is 44 base64 characters and the trailing '=' was not lost)" >&2
        exit 1
    fi
fi

echo "== preshared keys =="
peer_psks=()
for i in "${!peer_names[@]}"; do
    name=${peer_names[$i]}
    psk_file="$peers_dir/$name.psk"
    psk=""
    if [[ -s $psk_file ]]; then
        psk=$(<"$psk_file")
    elif [[ -f $conf ]]; then
        psk=$(extract_psk "$conf" "${peer_pubs[$i]}")
        if [[ -n $psk ]]; then
            echo "adopting existing PresharedKey for peer '$name' into $psk_file"
            if (( ! dry_run )); then
                install -d -m 0700 "$peers_dir"
                ( umask 077; printf '%s\n' "$psk" > "$psk_file" )
            fi
        fi
    fi
    if [[ -z $psk ]]; then
        echo "missing preshared key for peer '$name': create $psk_file" >&2
        echo "with ./add-peer.sh $name <client-public-key> <allowed-ips>, or restore it" >&2
        echo "from a backup. Refusing to render a peer without its preshared key." >&2
        exit 1
    fi
    peer_psks+=("$psk")
done

echo "== render $conf =="
render_tmp=$(mktemp -d)
tmpdirs+=("$render_tmp")
rendered="$render_tmp/$iface.conf"
(
    umask 077
    while IFS= read -r line || [[ -n $line ]]; do
        if [[ $line =~ ^PrivateKey[[:space:]]*=[[:space:]]*__PRIVATE_KEY__[[:space:]]*$ ]]; then
            printf 'PrivateKey = %s\n' "$private_key"
        else
            printf '%s\n' "$line"
        fi
    done < "$repo_dir/config/wg0.conf.template"
    for i in "${!peer_names[@]}"; do
        printf '\n[Peer]\n# %s\nPublicKey = %s\nPresharedKey = %s\nAllowedIPs = %s\n' \
            "${peer_names[$i]}" "${peer_pubs[$i]}" "${peer_psks[$i]}" "${peer_allowed[$i]}"
    done
) > "$rendered"

if [[ -f $conf ]] && cmp -s "$rendered" "$conf"; then
    echo "$conf unchanged"
else
    if [[ -f $conf ]]; then
        peer_only=1
        if ! diff -q <(interface_section "$conf") <(interface_section "$rendered") >/dev/null; then
            peer_only=0
        fi
        if (( peer_only )); then
            echo "$conf would change (peers only)"
        else
            echo "$conf would change (interface settings; wg-quick restart needed)"
        fi
        if (( dry_run )); then
            if (( ! peer_only )); then
                if diff -q \
                    <(interface_section "$conf" | redact) \
                    <(interface_section "$rendered" | redact) >/dev/null; then
                    echo "interface differs only in PrivateKey (server key changed); wg-quick restart needed"
                else
                    echo "--- interface section diff (existing -> rendered, secrets redacted) ---"
                    diff -u --label existing --label rendered \
                        <(interface_section "$conf" | redact) \
                        <(interface_section "$rendered" | redact) || true
                fi
            fi
            echo "--- rendered config (secrets redacted) ---"
            redact "$rendered"
        else
            install -d -m 0700 "$wg_dir/backups"
            backup="$wg_dir/backups/wg0.conf.$(date -u +%Y%m%dT%H%M%SZ)"
            ( umask 077; cp -p "$conf" "$backup" )
            echo "backed up existing config to $backup"
            install -m 0600 "$rendered" "$conf"
            if (( peer_only )); then
                wg syncconf "$iface" <(wg-quick strip "$iface")
                echo "applied peer changes with wg syncconf"
            else
                systemctl restart "wg-quick@$iface"
                echo "restarted wg-quick@$iface"
            fi
        fi
    else
        echo "installing $conf"
        if (( dry_run )); then
            echo "--- rendered config (secrets redacted) ---"
            redact "$rendered"
        else
            install -d -m 0700 "$wg_dir"
            install -m 0600 "$rendered" "$conf"
            systemctl enable "wg-quick@$iface"
            systemctl restart "wg-quick@$iface"
        fi
    fi
fi

echo "== ip forwarding =="
sysctl_src="$repo_dir/config/sysctl.d/99-wireguard.conf"
sysctl_dst=/etc/sysctl.d/99-wireguard.conf
if [[ -f $sysctl_dst ]] && cmp -s "$sysctl_src" "$sysctl_dst"; then
    echo "$sysctl_dst unchanged"
else
    echo "installing $sysctl_dst"
    if (( ! dry_run )); then
        install -m 0644 "$sysctl_src" "$sysctl_dst"
        sysctl -p "$sysctl_dst" >/dev/null
    fi
fi

echo "== node-exporter =="
install_node_exporter

echo "== units =="
sync_unit node-exporter.service
sync_unit service-status.service
sync_unit service-status.timer
sync_unit wg-backup.service
sync_unit wg-backup.timer

if (( units_changed )); then
    run systemctl daemon-reload
fi
if [[ ! -d $textfile_dir ]]; then
    echo "creating $textfile_dir"
    run install -d -m 0755 "$textfile_dir"
fi
for unit in node-exporter.service service-status.timer wg-backup.timer; do
    run systemctl enable --now "$unit"
done
if (( node_exporter_changed || units_changed )); then
    run systemctl restart node-exporter.service
fi
if (( units_changed )); then
    run systemctl restart service-status.timer
    run systemctl restart wg-backup.timer
fi
run systemctl start service-status.service
echo "done"
