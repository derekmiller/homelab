# pihole

The LAN's DNS server: **Pi-hole v6** running natively on a Raspberry Pi at
**192.168.0.2** (Debian 13 trixie, arm64). It is not a Docker host — Pi-hole is
installed by its own installer and runs as `pihole-FTL.service`; this directory
owns the parts of its configuration that matter to the rest of the homelab.

`pi.hole` resolves to this Pi automatically (Pi-hole special-cases it), so no
local record is needed for the Pi-hole itself.

## What this repo owns

| Path | Purpose |
| ---- | ------- |
| `config/dns-hosts.txt` | Source of truth for Pi-hole's local A records (`dns.hosts`) — every `*.roadkill.lan` name and `pc.lan` |
| `config/settings` | `dns.upstreams` (Quad9) and `dns.listeningMode` (`LOCAL`) |
| `install.sh` | Applies the above via `pihole-FTL --config`, installs node-exporter, service-status timer, and the backup timer |
| `node-exporter.service` | Pinned node-exporter 1.13.1, reachable only from roadkill |
| `service-status.*` | Writes `pihole-FTL.service` health into node-exporter's textfile collector every minute |
| `pihole-backup.*`, `backup.sh` | Nightly root-only backup of Pi-hole configuration and `gravity.db` |

**What stays on the Pi and is never tracked here:** the admin password hash,
TLS files, gravity DB and blocklists, query log, DHCP settings, and the
installer-owned `pihole-FTL.service` unit. Changes made in the Pi-hole web UI
to anything outside the table above stay in the UI/`pihole.toml`; this repo
never overwrites them.

## First start / backport

The Pi already runs Pi-hole; `install.sh` adopts it rather than reinstalling.
On the Pi:

```bash
sudo mkdir -p /opt/homelab && sudo chown "$USER": /opt/homelab
git clone https://github.com/derekmiller/homelab.git /opt/homelab
cd /opt/homelab/hosts/pihole
sudo ./install.sh --dry-run    # review what would change
sudo ./install.sh
```

The first real run compares `dns.upstreams`, `dns.listeningMode`, and
`dns.hosts` with the tracked values and only writes the ones that differ
(typically just dropping the stale `barkeep.roadkill.lan` record). It then
installs node-exporter (checksum-verified release tarball, version pinned in
`install.sh`), copies the units to `/etc/systemd/system`, enables
`node-exporter.service`, `service-status.timer`, and `pihole-backup.timer`, and
runs the status collection once. `sqlite3` is installed with apt if missing
(needed by the backup).

Monitoring then sees the Pi through roadkill's Prometheus at
`192.168.0.2:9100`; node-exporter is firewalled with
`IPAddressAllow=192.168.0.231` / `IPAddressDeny=any` so nothing else on the
LAN can reach it.

## Updating

```bash
cd /opt/homelab && git pull && cd hosts/pihole
sudo ./install.sh --dry-run
sudo ./install.sh
```

`--dry-run` changes nothing, including key/timer setup, and prints the exact
settings and units that would change. A changed `dns.listeningMode` restarts
`pihole-FTL`; other DNS setting or record changes only run `pihole reloaddns`.

## Adding or changing a local DNS record

Edit `config/dns-hosts.txt` (one `<ip> <name>` per line), commit, pull on the
Pi, and run `sudo ./install.sh`. Keep `*.roadkill.lan` names in step with
`hosts/roadkill/caddy/Caddyfile` and its network aliases in
`hosts/roadkill/compose.yaml`.

## Monitoring and alerts

- `blackbox-dns` asks `192.168.0.2:53` for `roadkill.lan` and requires
  `192.168.0.231` back, so a running FTL process that is not answering DNS is
  caught.
- `blackbox-web` probes `http://192.168.0.2/admin/` (any non-5xx response is
  up).
- `PiholeDown` fires when `homelab_unit_active{unit="pihole-FTL.service"}` is 0
  for 2 minutes; `ServiceStatusStale` fires if `service-status.timer` stops
  writing for 5 minutes. See
  [`../roadkill/monitoring/README.md`](../roadkill/monitoring/README.md).

## Backups

`pihole-backup.timer` runs `backup.sh` nightly at 04:20, writing
`/var/lib/pihole-backup/pihole-<timestamp>.tgz` (root-only, mode 0700). The
archive contains `pihole.toml`, `dnsmasq.conf`, TLS files, `hosts/`, and a
consistent `.backup` copy of `gravity.db`. It verifies the archive contains
`pihole.toml` and `gravity.db` before rotating anything, and keeps 14 days.

Run one now, or check the timer:

```bash
sudo systemctl start pihole-backup
systemctl status pihole-backup --no-pager
systemctl list-timers pihole-backup.timer
sudo ls -lt /var/lib/pihole-backup | head
```

To also copy archives off the Pi, put `PIHOLE_BACKUP_REMOTE=user@host:/path`
(and optionally `PIHOLE_BACKUP_KEEP`) in `/etc/pihole/backup.env` (root-only,
mode 0600) — the archive contains the admin password hash and TLS files, so
the remote must be private too.

Restore after a failure:

```bash
archive=/var/lib/pihole-backup/pihole-<timestamp>.tgz
sudo systemctl stop pihole-FTL
work=$(mktemp -d) && sudo tar xzf "$archive" -C "$work"
sudo cp -a "$work"/. /etc/pihole/
sudo chown -R pihole:pihole /etc/pihole
sudo systemctl start pihole-FTL
```

## Upgrading Pi-hole

Pi-hole updates itself with its own updater and is **not** managed by Renovate
(no Docker image here). Take a backup first, then:

```bash
sudo pihole -up
```

Re-run `sudo ./install.sh` afterwards to confirm the tracked settings still
match and that the node-exporter and backup services survived the upgrade.
