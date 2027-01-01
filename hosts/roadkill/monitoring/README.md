# monitoring

Prometheus, Grafana, Alertmanager, node-exporter, and blackbox-exporter: one
Compose project watching every public site on roadkill for up/down, collecting
host metrics, and tracking n8n workflow runs, with alerts pushed to **ntfy** on
the phone.

It is its own project (`name: monitoring`) and publishes no ports. Grafana is
the only UI, reached through Caddy as `grafana:3000` over the shared `edge`
network at `https://grafana.roadkill.lan`. Prometheus, Alertmanager, the
exporters, and the ntfy bridge stay on the private `backend` network; only
Prometheus also joins the dedicated `n8n_metrics` network to scrape n8n.

## What it watches

| Source | What it checks |
| ------ | -------------- |
| `blackbox-http` | `https://metabase.roadkill.lan/api/health`, `https://openwebui.roadkill.lan/health`, `https://n8n.roadkill.lan/healthz`, `https://roadkill.lan/` — expects 2xx through Caddy |
| `blackbox-web` | `https://hermes.roadkill.lan/`, `https://android-sms-gateway.roadkill.lan/`, `http://192.168.0.2/admin/` (Pi-hole UI, by IP) — expects any non-5xx response (login redirect/401 counts as up) |
| `blackbox-dns` | `192.168.0.2:53` — asks Pi-hole for `roadkill.lan` and requires `192.168.0.231` back, so DNS failing while FTL is up is caught |
| `node` | host CPU, memory, load, filesystems, uptime on `roadkill` (container), and natively installed node-exporter on `pihole` (`192.168.0.2:9100`) and `wireguard` (`192.168.0.3:9100`) |
| `n8n` | workflow runs by result and workflow ID, plus workflow ID-to-name lookups, scraped from n8n's `/metrics` over the private `n8n_metrics` network |
| `prometheus`, `alertmanager` | self-monitoring (rule failures, failed notifications, rejected config) |

The two native hosts report systemd unit health every minute through
node-exporter's textfile collector (`homelab_unit_active{unit="…"}`), which is
what `PiholeDown` and `WireguardDown` alert on. On roadkill the node-exporter
container reads the same kind of textfile metrics from
`/var/lib/node-exporter/textfile`; barkeep's own health timer writes
`barkeep.prom` there for the `Barkeep*` alerts and dashboard.

Probes take the same path a browser does: name → Caddy network alias → app, so
a broken Caddy site or certificate is caught as a failure, not just a dead
container. `blackbox-exporter` joins `edge` so `*.roadkill.lan` resolves to
Caddy instead of hanging on the host's LAN IP, and mounts `../pki/bundle.pem`
so it trusts Caddy's internal CA. **Run `../pki/make-bundle.sh` before the
first `up -d`**, exactly like Open WebUI, n8n, and Hermes.

## First start

```bash
cd /opt/homelab/hosts/roadkill/pki && ./make-bundle.sh   # once, and after a CA change
docker network create n8n_metrics   # once; shared only by n8n and Prometheus
cd /opt/homelab/hosts/roadkill/monitoring
cp .env.example .env
# Edit .env: Grafana admin password, NTFY_URL, NTFY_TOPIC (and NTFY_TOKEN if
# the topic is protected). Generate with `openssl rand -hex 24` / `-hex 16`.
chmod 600 .env
docker compose up -d
docker compose ps
```

`.env` is gitignored and must never be committed. The compose project renders
without it (CI's `check.sh` relies on that), but Grafana cannot log in with an
empty admin password and the bridge cannot publish without `NTFY_TOPIC`.

The roadkill node-exporter mounts `/var/lib/node-exporter/textfile` from the
host for the barkeep health metrics. Create it before starting the stack so it
is owned by the service user that writes the file, not by Docker's automatic
root-owned mount directory:

```bash
sudo install -d -o barkeep -g barkeep -m 0755 /var/lib/node-exporter/textfile
```

Then finish the plumbing on the host:

1. The record `grafana.roadkill.lan → 192.168.0.231` is tracked in
   [`../../pihole/config/dns-hosts.txt`](../../pihole/config/dns-hosts.txt); if
   you have not deployed the Pi-hole host yet, run
   `cd /opt/homelab/hosts/pihole && sudo ./install.sh` there.
2. The Caddy site and its network alias live in `../caddy/Caddyfile` and
   `../compose.yaml`. Pulling those changes needs Caddy recreated for the
   alias, then a reload for the Caddyfile:

   ```bash
   cd /opt/homelab/hosts/roadkill
   docker compose up -d
   docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile
   ```

   `docker compose up -d` recreates Caddy without touching `edge_caddy_data`,
   so the LAN CA is preserved — never use `down -v`.

3. Open `https://grafana.roadkill.lan` and sign in with `GF_SECURITY_ADMIN_USER`
   / `GF_SECURITY_ADMIN_PASSWORD`. Sign-up and anonymous access are disabled.

### How host metrics are collected

`node-exporter` is a normal container on the private `backend` network, reached
by Prometheus as `node-exporter:9100` through Docker DNS. It is not host
networked and publishes nothing: host CPU, memory, load, uptime, and filesystems
come from read-only mounts of `/proc`, `/sys`, and `/` (`/:/host:ro,rslave`)
with `--path.rootfs=/host`. It runs unprivileged, has no capabilities added,
and mounts no Docker socket.

Host interface throughput is intentionally not collected on roadkill: in bridge
mode `node_network_*` would describe the exporter's own container interface
rather than the LAN/WAN NICs, so the dashboard uses a Disk free panel instead.
Adding host network throughput later would require a deliberate host-networking
design, not a flag flip.

On `pihole` (192.168.0.2) and `wireguard` (192.168.0.3), node-exporter v1.13.1
is installed natively by each host's `install.sh` (pinned release tarball,
checksum-verified) and scraped at its LAN address. Its unit sets
`IPAddressAllow=192.168.0.231` / `IPAddressDeny=any`, so only roadkill can
reach port 9100. Each Pi's `service-status.timer` writes
`/var/lib/node-exporter/textfile/service-status.prom` every minute with
`homelab_unit_active` for its service and `homelab_status_last_run_timestamp_seconds`.

Roadkill's container mounts the host's `/var/lib/node-exporter/textfile`
read-only at the same path and passes
`--collector.textfile.directory=/var/lib/node-exporter/textfile`. Barkeep's
`barkeep-health.timer` writes `barkeep.prom` there every minute; the directory
must be owned by `barkeep` (mode 0755) so the unprivileged timer can write it
and the container can read 0644 files.

## Deploying config changes

After pulling on roadkill (`cd /opt/homelab && git pull --ff-only`), run
Compose from this directory. How a change is picked up depends on whether the
file is mounted as a single file or as a directory:

- **Single-file mounts** — `prometheus/prometheus.yml`,
  `alertmanager/alertmanager.yml`, `blackbox/blackbox.yml`, and
  `ntfy-bridge/server.py`. `git pull` replaces these files by rename, so the
  running container keeps seeing the old inode. `SIGHUP`/reload re-reads that
  old mounted file, not the new one from the repo. Recreate the affected
  container (named volumes, including Prometheus history and Grafana data, are
  preserved):

  ```bash
  docker compose up -d --force-recreate --no-deps prometheus blackbox-exporter
  ```

  Use `alertmanager` or `ntfy-bridge` instead of those two when changing their
  files. Confirm the container actually sees the new file, for example:

  ```bash
  docker compose exec prometheus cat /etc/prometheus/prometheus.yml | grep blackbox-dns
  docker compose exec blackbox-exporter cat /etc/blackbox_exporter/config.yml | grep dns_lan
  ```

- **Directory mounts** — `prometheus/rules/`, `grafana/dashboards/`,
  `grafana/provisioning/`. Files replaced inside these directories are visible
  to the running container without recreation. Prometheus still has to reload
  rules with `docker compose kill -s HUP prometheus`; Grafana scans dashboards
  every 30 seconds. Alertmanager rules config is a single-file mount (recreate
  it), and Grafana provisioning file changes need
  `docker compose restart grafana`.

## Alerts and ntfy

Rules live in `prometheus/rules/homelab.rules.yml`; routing lives in
`alertmanager/alertmanager.yml`. Alerts fire for:

- **SiteDown** (critical): any blackbox probe failing for 3 minutes
- **SiteSlow** (warning): probe over 5s for 10 minutes
- **TargetDown** / **HostDown** (critical): Prometheus cannot scrape a target
  or node-exporter (the summary names the affected `host`)
- **PiholeDown** / **WireguardDown** (critical): `pihole-FTL.service` or
  `wg-quick@wg0.service` not active for 2 minutes
- **ServiceStatusStale** (warning): a Pi's `service-status.timer` has not
  reported for 5 minutes, so the service alerts may be blind
- **BarkeepIngestFailed** / **BarkeepBackupFailed** (critical): a barkeep
  oneshot unit entered the failed state
- **BarkeepServiceRunFailed** (critical): the latest ingest or backup attempt
  failed, even while systemd is still retrying; clears on the next success
- **BarkeepIngestMissed** / **BarkeepBackupMissed** (critical): no successful
  ingest or backup in over 26 hours; stays silent until a run has been recorded
- **BarkeepDataStale** (warning): newest loaded sales report is over 3 days old
- **BarkeepReportNotArrived** (warning): after the 09:30 host-local cutoff, the
  previous business day's report still has not been loaded
- **BarkeepPermissionsBroken** (critical): the barkeep service user lost read
  or execute access to its checkout
- **BarkeepBackupEmpty** (critical): no non-empty dump in the backup directory
- **BarkeepDbUnhealthy** (critical): the barkeep Postgres healthcheck is failing
- **BarkeepMetricsMissing** / **BarkeepMetricsStale** (warning): the barkeep
  health timer or textfile collector has stopped reporting
- **N8nWorkflowFailed** (warning): a non-manual n8n workflow run finished with
  `status="failed"`; one alert per workflow, resolving about 10 minutes after
  the last failure, with a link to its executions. It does not include the
  error message, and it does not fire when a workflow simply stops running.
- **DiskSpaceLow** (warning, under 15% free) and **DiskSpaceCritical**
  (critical, under 5%)
- **MemoryPressure** (warning, under 10% available) and **HighLoad** (warning,
  load average above 2× CPU count for 15 minutes)
- **PrometheusRuleEvaluationFailures**, **AlertmanagerNotificationsFailing**,
  **AlertmanagerConfigReloadFailed** (warning): the monitoring stack itself is
  unhealthy

Alertmanager has no built-in ntfy receiver, so a small standard-library Python
bridge (`ntfy-bridge/server.py`, pinned `python` image) receives its webhook
POST, formats the alerts into a readable title/body, and publishes to ntfy with
priority 5 for critical and 3 for warning (2 when resolved). The topic and
optional bearer token stay in `.env`. **On public ntfy.sh the topic name is the
only secret**, so use a long random one and subscribe to it in the ntfy app.

Test delivery without stopping a service:

```bash
cd /opt/homelab/hosts/roadkill/monitoring
docker compose exec alertmanager amtool alert add \
  --alertmanager.url=http://127.0.0.1:9093 \
  alertname=TestAlert severity=warning \
  --annotation=summary="Test alert from roadkill"
```

A notification should arrive within ~30 seconds (the group wait). Expire or
remove the test alert through Grafana's Alertmanager page to see the "resolved"
notice arrive as well.

To change rules: edit the file under `prometheus/rules/`, validate with
`../../scripts/check.sh`, pull on the host, then validate and reload Prometheus.
Rules are in a directory mount, so `SIGHUP` sees the new file; if you also
changed `prometheus.yml`, recreate Prometheus first as described in
[Deploying config changes](#deploying-config-changes):

```bash
cd /opt/homelab && git pull --ff-only
cd hosts/roadkill/monitoring
docker compose exec prometheus promtool check config /etc/prometheus/prometheus.yml
docker compose kill -s HUP prometheus   # Prometheus reloads config and rules on SIGHUP
```

## Dashboards

Grafana provisions its datasources and dashboards from this repo at start:

- `grafana/provisioning/datasources/datasources.yml` — Prometheus (default) and
  Alertmanager
- `grafana/provisioning/dashboards/dashboards.yml` — loads every JSON in
  `grafana/dashboards/` into the **Homelab** folder every 30 seconds
- `grafana/dashboards/homelab-overview.json` — site up/down tiles and history,
  probe response time, CPU/memory/disk/load, disk free, host uptime, scrape
  targets
- `grafana/dashboards/barkeep.json` — barkeep ingest/backup status, last-success
  age, newest business date age, permissions, database health, and backup size
- `grafana/dashboards/n8n-workflows.json` — production n8n runs, failures,
  success rate, runs and failures over time by workflow, p50/p95 duration, and
  a per-workflow result table. Manual editor runs are excluded. Prometheus keeps
  the aggregates for 30 days or 2 GB; n8n's own Executions view is where a
  particular run's inputs, outputs, and error live.

UI edits are not written back to the volume (`allowUiUpdates: false`):
dashboards are source of truth in the repo. Change the JSON, commit, pull on
the host — Grafana picks it up within 30 seconds. Provisioning file changes
need `docker compose restart grafana`.

To add a site to the probes, add its URL to the appropriate `static_configs`
list in `prometheus/prometheus.yml` (use `blackbox-http` with an
unauthenticated health endpoint, or `blackbox-web` for a root URL behind login),
add the Caddy site and alias as usual, add its A record to
`hosts/pihole/config/dns-hosts.txt` and deploy the Pi-hole host, then recreate
Prometheus as described in
[Deploying config changes](#deploying-config-changes) (changing `prometheus.yml`
is a single-file mount, so a reload alone would read the old config). If you
added a module to `blackbox.yml`, recreate `blackbox-exporter` too.

## Backups

`grafana-data` holds users, API keys, annotations, and `grafana.db`; the
dashboard and datasource definitions are already in this repo. The nightly
`grafana-backup.timer` stops Grafana for a few seconds at 04:10, archives the
volume to `/var/lib/grafana-backup` (root-only), verifies the archive contains
`grafana.db`, restarts Grafana, and keeps 14 days. Prometheus's TSDB and
Alertmanager's silence state are not backed up: metric history is disposable
and silences are short-lived.

Install the units once:

```bash
sudo cp /opt/homelab/hosts/roadkill/monitoring/grafana-backup.service \
        /opt/homelab/hosts/roadkill/monitoring/grafana-backup.timer \
        /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now grafana-backup.timer
systemctl list-timers grafana-backup.timer
sudo systemctl start grafana-backup     # once, now
```

Run a backup with `sudo systemctl start grafana-backup`, or as root with
`sudo ./backup.sh`. The default directory is root-only, so a plain `./backup.sh`
as your normal user fails on `mkdir`, same as the other stacks.

To restore Grafana after a failed upgrade, revert the image tag in
`compose.yaml` first, then replace the volume from the newest archive:

```bash
cd /opt/homelab/hosts/roadkill/monitoring
archive="$(sudo find /var/lib/grafana-backup -maxdepth 1 -name 'grafana-*.tgz' \
  -printf '%T@ %p\n' | sort -nr | head -n1 | cut -d' ' -f2-)"
echo "$archive"

docker compose down
docker volume rm monitoring-grafana-data
docker volume create monitoring-grafana-data
docker run --rm -v monitoring-grafana-data:/data -v "$archive":/archive.tgz:ro alpine:3.24 \
  tar xzf /archive.tgz -C /data
docker compose up -d
```

The volume is recreated with its explicit name; plain `docker compose down`
(no `-v`) never removes it.

## Upgrading

All images are pinned. Renovate opens PRs; nothing updates on its own.

- **Grafana** (`needs-backup`, `manual-upgrade`): migrates `grafana.db` in
  place on first start and cannot be downgraded. Take a backup through the
  systemd timer, read the release notes, then merge/pull and `docker compose up -d`.
- **Prometheus** (`manual-upgrade` on major versions): storage format or flag
  defaults can change between majors; minor/patch releases are routine. The
  TSDB is metric history only — no backup needed, but expect a gap if a major
  migration fails.
- **Alertmanager, node-exporter, blackbox-exporter, ntfy-bridge Python**: routine
  PRs; review and deploy from this directory after pulling. The native
  node-exporter on the two Pis is pinned separately in their `install.sh`; bump
  that by hand and re-run the host's installer.

A merged PR is not a deployment: pull on the host and run
`docker compose up -d` here after `../../scripts/check.sh` passes.

## Known limitation

Monitoring runs on roadkill, so it cannot alert you when roadkill itself — or
the whole LAN, or the internet path that carries the ntfy publish — is down. If
host-down alerts matter, add an external dead-man's-switch check from another
machine (the PC or a hosted heartbeat service). Everything else (a particular
service, Caddy, disk filling, memory pressure) is covered.

n8n alerts cover runs that finish as failed. A workflow whose trigger or
schedule stops running without recording a failed execution is not detected;
that needs a per-workflow "no successful run in X" rule using its expected
interval.
