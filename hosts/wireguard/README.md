# wireguard

The VPN server into the LAN: **WireGuard** on a Raspberry Pi at **192.168.0.3**
(Debian 13 trixie, arm64), installed from apt (`wireguard-tools`) and run by the
standard `wg-quick@wg0.service`. It is not a Docker host. `wg0` is
`10.8.0.1/24`, listening on UDP 51820, and masquerades client traffic out
`eth0` so VPN clients can reach the LAN.

There is no `wireguard.lan` DNS record — nothing needs it (Prometheus scrapes
the Pi by address, and SSH by address or hosts file is fine). Add one to
`hosts/pihole/config/dns-hosts.txt` later if you want a name.

## What this repo owns

| Path | Purpose |
| ---- | ------- |
| `config/wg0.conf.template` | The `[Interface]` section (address, port, MTU, iptables `PostUp`/`PostDown`); `PrivateKey` is a placeholder |
| `config/peers.conf` | Peer set: names, public keys, AllowedIPs. No secrets |
| `config/sysctl.d/99-wireguard.conf` | `net.ipv4.ip_forward = 1` |
| `install.sh` | Adopts secrets, renders `/etc/wireguard/wg0.conf`, applies changes, installs node-exporter/status/backup units |
| `add-peer.sh` | Generates a new peer's PresharedKey and prints the block to commit |
| `node-exporter.service` | Pinned node-exporter 1.13.1, reachable only from roadkill |
| `service-status.*` | Writes `wg-quick@wg0.service` health into node-exporter's textfile collector every minute |
| `wg-backup.*`, `backup.sh` | Nightly root-only backup of `/etc/wireguard` (config **and keys**) |

**Secrets live only on the Pi**, root-only mode 0600:

- `/etc/wireguard/wg0.key` — the server private key
- `/etc/wireguard/peers/<name>.psk` — each peer's PresharedKey (currently
  `phone.psk`)

The rendered `/etc/wireguard/wg0.conf` naturally contains those values at
runtime (wg-quick has no include mechanism), but the on-host secret files are
what `install.sh` reads, so re-rendering never loses or invents keys. They are
gitignored (`*.key`, `*.psk`) and must never be committed — this repo is
public.

## First start / backport

The Pi already runs WireGuard with a standard `wg-quick@wg0` setup;
`install.sh` adopts it rather than rebuilding it. On the Pi:

```bash
sudo mkdir -p /opt/homelab && sudo chown "$USER": /opt/homelab
git clone https://github.com/derekmiller/homelab.git /opt/homelab
cd /opt/homelab/hosts/wireguard
sudo ./install.sh --dry-run    # review the changes; secrets are redacted
sudo ./install.sh
```

What the first real run does:

1. **Adopts existing secrets.** Reads `PrivateKey` out of the current
   `/etc/wireguard/wg0.conf` into `/etc/wireguard/wg0.key`, and each peer's
   `PresharedKey` (matched by `PublicKey`) into
   `/etc/wireguard/peers/<name>.psk`, both created with `umask 077`. If no
   server key exists at all, a new one is generated and its public key printed;
   if a peer's PSK cannot be found, the run **fails closed** rather than
   rendering a peer without its PresharedKey.
2. **Renders `wg0.conf`** from `config/wg0.conf.template` + `config/peers.conf`
   + the secret files, into a temp file (0600) first. The private key is
   validated with `wg pubkey` before rendering, so a malformed key stops the
   run instead of writing a broken `wg0.conf`. Nothing is printed with real
   keys; `--dry-run` prints the rendered config with `PrivateKey` and
   `PresharedKey` redacted.
3. **Applies only the difference.** The existing `wg0.conf` is copied to
   `/etc/wireguard/backups/wg0.conf.<timestamp>` (root-only, excluded from the
   backups) before being replaced. Peer-only changes are applied with
   `wg syncconf wg0` — no tunnel drop, the phone's handshake continues.
   Interface changes (`Address`, `ListenPort`, `PostUp`, …) restart
   `wg-quick@wg0` and briefly drop peers. Run this on the LAN, never over the
   VPN you are changing.
4. Installs `ip_forward` sysctl, node-exporter (checksum-verified release
   tarball, version pinned in `install.sh`), the status and backup units, and
   enables their timers.

Monitoring then sees the Pi through roadkill's Prometheus at
`192.168.0.3:9100`; node-exporter is firewalled with
`IPAddressAllow=192.168.0.231` / `IPAddressDeny=any`.

## Adding a peer

On the Pi, create the PSK and get the block to commit:

```bash
cd /opt/homelab/hosts/wireguard
sudo ./add-peer.sh laptop '<laptop-public-key>' 10.8.0.4/32
```

It writes `/etc/wireguard/peers/laptop.psk` (root-only, refuses to overwrite
an existing key), prints the PresharedKey to put in the client's config, and
prints the `[peer laptop]` block to add to `config/peers.conf`. Commit that
block, then on the Pi:

```bash
cd /opt/homelab && git pull && cd hosts/wireguard && sudo ./install.sh
```

The new peer is applied live with `wg syncconf`. The client needs the server's
public key (`sudo wg show wg0 public-key`), its own private key, its
PresharedKey, the server's public endpoint, and `AllowedIPs` for what it should
route (its assigned `10.8.0.x/32` address plus the LAN `192.168.0.0/24` for
split tunnel, or `0.0.0.0/0` for full tunnel).

## Removing a peer

Delete its `[peer <name>]` block from `config/peers.conf`, commit, pull, and run
`sudo ./install.sh`. The peer disappears from the rendered config and `wg
syncconf` drops it. `install.sh` deliberately leaves the orphaned
`/etc/wireguard/peers/<name>.psk` in place; delete it yourself when you are
sure it is no longer needed.

## Updating

```bash
cd /opt/homelab && git pull && cd hosts/wireguard
sudo ./install.sh --dry-run
sudo ./install.sh
```

`--dry-run` prints the redacted rendered config, and when interface settings
differ it prints a redacted `[Interface]` diff so a real change (like `MTU`)
is distinguishable from harmless whitespace or line-order differences, which
the comparison ignores.

## Monitoring and alerts

- `WireguardDown` fires when `homelab_unit_active{unit="wg-quick@wg0.service"}`
  is 0 for 2 minutes; `HostDown`/`TargetDown` fire if node-exporter stops;
  `ServiceStatusStale` fires if `service-status.timer` stops writing for 5
  minutes. See [`../roadkill/monitoring/README.md`](../roadkill/monitoring/README.md).

## Backups

`wg-backup.timer` runs `backup.sh` nightly at 04:30, writing
`/var/lib/wireguard-backup/wireguard-<timestamp>.tgz` (root-only, mode 0700).
It contains **every WireGuard secret on the Pi**: `wg0.conf`, `wg0.key`, and
`peers/*.psk`. It verifies the archive contains `wg0.conf` and `wg0.key` before
rotating anything, keeps 14 days, and excludes the pre-change copies in
`/etc/wireguard/backups`.

Losing `wg0.key` or a peer PSK means re-keying that side of the tunnel — the
LAN keeps working, but the VPN peer must be reconfigured. So consider setting
`WG_BACKUP_REMOTE=user@host:/path` in `/etc/wireguard/backup.env` (root-only,
mode 0600) for an off-box copy, and treat that copy as secret material.

```bash
sudo systemctl start wg-backup
systemctl status wg-backup --no-pager
systemctl list-timers wg-backup.timer
sudo ls -lt /var/lib/wireguard-backup | head
```

Restore:

```bash
archive=/var/lib/wireguard-backup/wireguard-<timestamp>.tgz
sudo systemctl stop wg-quick@wg0
sudo tar xzf "$archive" -C /etc/wireguard
sudo chmod 700 /etc/wireguard /etc/wireguard/peers
sudo chmod 600 /etc/wireguard/wg0.conf /etc/wireguard/wg0.key /etc/wireguard/peers/*.psk
sudo systemctl start wg-quick@wg0
```

## Upgrading WireGuard

`wireguard` and `wireguard-tools` come from apt and are not managed by
Renovate. Update with the rest of the system (`sudo apt update && sudo apt
upgrade`); kernel and userspace versions move together with the Raspberry Pi
OS kernel package. No config changes are needed between apt versions.
