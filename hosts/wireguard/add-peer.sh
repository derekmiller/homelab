#!/usr/bin/env bash
#
# Generate a PresharedKey for a new WireGuard peer on the wireguard Pi and print
# the block to add to hosts/wireguard/config/peers.conf.
#
#   sudo ./add-peer.sh <name> <client-public-key> <allowed-ips>
#   sudo ./add-peer.sh laptop 'abc...=' 10.8.0.4/32
#
# Then commit the printed block to config/peers.conf, pull on the Pi, and run
# sudo ./install.sh to apply it with wg syncconf.
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "run as root: sudo $0 <name> <client-public-key> <allowed-ips>" >&2
    exit 1
fi
if [[ $# -ne 3 ]]; then
    echo "usage: sudo $0 <name> <client-public-key> <allowed-ips>" >&2
    exit 2
fi

name=$1
public_key=$2
allowed_ips=$3

if [[ ! $name =~ ^[A-Za-z0-9_-]+$ ]]; then
    echo "peer name must contain only letters, digits, '-' and '_': $name" >&2
    exit 1
fi
command -v wg >/dev/null 2>&1 || {
    echo "wg not found — is this the WireGuard host?" >&2
    exit 1
}

psk_dir=/etc/wireguard/peers
psk_file="$psk_dir/$name.psk"
if [[ -e $psk_file ]]; then
    echo "$psk_file already exists; refusing to overwrite key material" >&2
    exit 1
fi

install -d -m 0700 /etc/wireguard "$psk_dir"
(
    umask 077
    wg genpsk > "$psk_file"
)
psk=$(<"$psk_file")

cat <<EOF
Created $psk_file (root-only).

1. Add this block to hosts/wireguard/config/peers.conf and commit it:

[peer $name]
PublicKey = $public_key
AllowedIPs = $allowed_ips

2. PresharedKey for the client's WireGuard config (copy to the client; never commit):
$psk

3. On the Pi:
   cd /opt/homelab && git pull && cd hosts/wireguard && sudo ./install.sh
EOF

