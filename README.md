# homelab

Host configuration for the machines on this LAN: what runs, how it is reached,
and what has to be true for it to keep working.

This repo is the **source of truth for the hosts**: what runs, how it is reached,
and the substrate that makes it reachable — DNS names, TLS, the reverse proxy,
and the networks that let separate Compose projects find each other.

Application stacks live here too, in the directory of the host that runs them
(`hosts/roadkill/<app>/`), because a stack *is* host configuration: a volume, a
network, a port. An application with its own release cadence, CI, or contributors
keeps its own repository; this repo owns the stacks it runs and only needs the
names of external services it calls.

```
hosts/
  roadkill/            # the always-on Linux box
    compose.yaml       # Caddy: TLS termination and routing
    caddy/             # mounted read-only at /etc/caddy (directory mount, not file)
      Caddyfile        # every site served from this host
    compose.tinfoil.yaml
    README.md          # what runs here, and the addresses it answers on
    metabase/          # BI front-end for barkeep's Postgres, with its own Postgres
      compose.yaml
      .env.example     # copy to .env and fill in the secrets
      backup.sh
      metabase-backup.service
      metabase-backup.timer
    openwebui/         # chat front-end; Ollama stays on the PC
      compose.yaml
      backup.sh
      openwebui-backup.service
      openwebui-backup.timer
    n8n/               # workflow automation, with its own Postgres
      compose.yaml
      .env.example     # copy to .env and fill in the secrets
      backup.sh
      n8n-backup.service
      n8n-backup.timer
    hermes/            # personal AI agent, using Open WebUI as its model
      compose.yaml
      config.yaml      # seeded into the volume once on first start
      .env.example     # copy to .env and fill in the secrets
      backup.sh
      hermes-backup.service
      hermes-backup.timer
    android-sms-gateway/ # SMS API backed by a phone on the LAN/VPN
      compose.yaml
      .env.example     # copy to .env and fill in the secrets
      backup.sh
      android-sms-gateway-backup.service
      android-sms-gateway-backup.timer
    postgres-mcp/      # read-only SQL/EXPLAIN for barkeep analytics, private network
      compose.yaml
      .env.example     # copy to .env and fill in the password
      README.md
    monitoring/        # Prometheus + Grafana + Alertmanager, probes, workflow metrics
      compose.yaml
      prometheus/      # scrape config and alert rules
      alertmanager/    # routes alerts to the ntfy bridge
      ntfy-bridge/     # formats Alertmanager webhooks for ntfy
      grafana/         # provisioned datasources and dashboards
      blackbox/        # HTTP probe modules, trusting Caddy's CA
      .env.example     # copy to .env and fill in Grafana login and ntfy topic
      backup.sh
      grafana-backup.service
      grafana-backup.timer
      README.md
  pihole/              # Pi-hole v6 DNS on a Raspberry Pi (native, no Docker)
    config/
      dns-hosts.txt    # local A records, applied with pihole-FTL --config
      settings         # dns.upstreams and dns.listeningMode
    install.sh         # applies settings; node-exporter, status, backup units
    README.md
  wireguard/           # WireGuard VPN server on a Raspberry Pi (native, no Docker)
    config/
      wg0.conf.template
      peers.conf       # peer public keys and AllowedIPs; PSKs stay on the Pi
      sysctl.d/99-wireguard.conf
    install.sh         # adopts secrets, renders wg0.conf, applies live
    add-peer.sh        # generate a new peer PSK and print the block to commit
    README.md
scripts/
  check.sh             # validate every Caddyfile, Compose file, and monitoring config, start nothing, plus native host scripts
```

## Adding a host

Create `hosts/<name>/` as one of two kinds:

- **Compose host** (roadkill): its own `compose.yaml` and `caddy/Caddyfile`.
  Nothing here is shared between hosts except the conventions, so a second
  host is a directory rather than a refactor.
- **Native host** (pihole, wireguard): no Docker at all. Requires `README.md`,
  an executable `install.sh` run as root after pulling, and tracked config,
  systemd units, and scripts in the host directory. `scripts/check.sh` runs
  `bash -n` on every `*.sh` there instead of the Compose/Caddy checks, and
  rejects a native host with no README, installer, or scripts.

Every `compose.yaml` in this repo must declare a top-level `name:`. That name
decides the Docker volume names, and for the proxy it holds the local CA — the
root certificate every device on the LAN trusts. Losing it means re-trusting a
new CA on every browser and phone. `scripts/check.sh` fails when the pin is
missing.

## Deploying

This repo is public, and the host only ever reads it, so deploy over HTTPS and
give the host no GitHub credentials at all. Pushing stays a workstation concern.

On the host:

```bash
sudo mkdir -p /opt/homelab && sudo chown "$USER": /opt/homelab
git clone https://github.com/derekmiller/homelab.git /opt/homelab
cd /opt/homelab/hosts/roadkill
docker compose up -d
```

Updating:

```bash
cd /opt/homelab && git pull && cd hosts/roadkill && docker compose up -d
# Caddyfile changes also need a reload:
docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile
```

This root Compose project is Caddy; the `tinfoil` stack uses its own
`compose.tinfoil.yaml`. Each app stack (`metabase/`, `openwebui/`, `n8n/`,
`hermes/`, `postgres-mcp/`, `android-sms-gateway/`, `monitoring/`) is a separate
Compose project and is updated from its own directory after the pull, as
documented in its README.

Unlike Caddy's directory mount, some stacks mount config files individually
(monitoring's `prometheus.yml`, `alertmanager.yml`, `blackbox.yml`, and
`ntfy-bridge/server.py`). After `git pull` replaces such a file, a reload reads
the old mounted copy; recreate the affected container with
`docker compose up -d --force-recreate --no-deps <service>`. That is spelled out
in [`hosts/roadkill/monitoring/README.md`](hosts/roadkill/monitoring/README.md#deploying-config-changes).

The two Raspberry Pis are **native hosts** with their own installers and no
Docker. They pull the same public repo over HTTPS and deploy from the host
directory:

```bash
cd /opt/homelab && git pull && cd hosts/pihole && sudo ./install.sh
cd /opt/homelab && git pull && cd hosts/wireguard && sudo ./install.sh
```

Both accept `--dry-run` to print what would change without touching anything.
Secrets (WireGuard private/preshared keys) live only on the `wireguard` Pi and
are adopted from the existing install on first run; see each host's README.

## Moving from an ad-hoc `/opt/edge`

If Caddy already runs from a directory that is not this clone, the project name
— not the path — is what preserves the CA. The old directory derived `edge` from
its name; `compose.yaml` here declares it, so `edge_caddy_data` is adopted rather
than replaced:

```bash
cd /path/to/old/stack
docker compose down                               # never -v
docker volume ls | grep caddy_data                # edge_caddy_data
git clone https://github.com/derekmiller/homelab.git /opt/homelab
cd /opt/homelab/hosts/roadkill && docker compose up -d
docker volume ls | grep caddy_data                # same volume, new directory
```

`docker compose down` before the move stops the old containers from holding
ports 80/443. If the new stack starts and browsers still trust the certificate,
the volume was adopted correctly; if they warn, check that the volume name is
still `edge_caddy_data` — a different name means a different CA.

## Checking before you deploy

```bash
./scripts/check.sh
```

It renders each Compose file, runs `caddy validate` against each Caddyfile in
the same image the host uses, checks the monitoring Prometheus rules,
Alertmanager config, blackbox config, dashboards, and ntfy bridge, and
syntax-checks the native hosts' shell scripts. A broken Caddyfile takes down
every site at once, so this runs in CI on every push as well.

## Dependency updates

Pinned image tags are bumped by pull request, not by a program on the host.
Renovate runs as a GitHub Action (`.github/workflows/renovate.yml`) and opens a
PR against the rules in `renovate.json`; you merge it. Nothing runs on
`roadkill`, and nothing on the host has write access to the Docker socket. No
third-party app is installed on this repository.

It manages every `image:` tag here: Caddy, the Tinfoil proxy, Metabase with its
Postgres, Open WebUI, n8n with its Postgres, Hermes Agent, Postgres MCP Pro,
the android-sms-gateway server and MariaDB images, and the monitoring stack's
Prometheus, Grafana, Alertmanager, exporters, and ntfy bridge Python image.

**Native binaries on the Pis are not managed.** Pi-hole updates via
`pihole -up`, WireGuard via apt, and node-exporter's version is pinned in each
Pi's `install.sh` (kept in step with the monitoring stack's node-exporter
image). Bump those by hand and re-run the host's `install.sh`.

**GitHub Action versions are not managed.** Bumping one means editing
`.github/workflows`, which requires the Workflows permission on `RENOVATE_TOKEN`
— a permission an hourly job should not hold, because it can rewrite CI. The
dashboard lists those updates as ignored; change them by hand, and pin the new
commit sha rather than a tag.

The workflow runs **hourly**, and that is deliberate: the cron decides how often
Renovate looks, while the three-day `minimumReleaseAge` inside `renovate.json`
decides when a release may open a PR. It authenticates with `RENOVATE_TOKEN`, a
fine-grained token scoped to this repository with `contents: write`,
`pull_requests: write`, `issues: write` (for the Dependency Dashboard), and
`statuses: write`. The last is required because `minimumReleaseAge` makes
Renovate set the `renovate/stability-days` commit status; if the token cannot
post statuses, Renovate aborts with "Repository has changed during renovation"
after pushing the branch and never opens the PR. The default `GITHUB_TOKEN`
keeps read-only access.

One cost of running on Actions: a scheduled workflow is **disabled after 60 days
without repository activity**. If PRs stop arriving, run
`gh workflow list --all` before suspecting the configuration.

**A merged PR is not a deployment.** Nothing restarts. `hosts/roadkill` still
needs `git pull && docker compose up -d` for Caddy, and each app stack
(`metabase/`, `openwebui/`, `n8n/`, `hermes/`, `android-sms-gateway/`,
`monitoring/`) needs its own `up -d` from its own directory. That is deliberate:
`edge_caddy_data` holds the LAN's local CA, so a proxy restart is never
incidental.

Release age, priority, and labels:

- **Routine** updates soak for three days after release, then Renovate opens the
  PR on its next hourly run. This is a rolling age gate, not a weekly calendar
  window, so a release published just after a run is not delayed a week.
- **Caddy** skips the soak (`minimumReleaseAge: "0 days"`) and wins the hourly
  PR limit (`prPriority: 10`). It terminates TLS for every site, and
  `allowedVersions` keeps it to patch releases, so there is nothing to soak.
- **The Tinfoil proxy** uses the same three-day soak but wins the hourly PR
  limit (`prPriority: 10`). It is pre-1.0, and its 0.x minors have changed CLI
  flags before.
- **Open WebUI** carries `needs-backup` and `manual-upgrade`: it migrates its
  SQLite database on start, and `openwebui-backup.timer` is what makes that
  safe. Take a manual backup before merging one of its PRs.
- **n8n and its Postgres** also carry `needs-backup` and `manual-upgrade`: n8n
  migrates its schema on start. Take a manual dump before merging either. A
  Postgres **major** bump cannot reuse the old data directory, so follow the
  fresh-volume dump-and-restore procedure in
  [`hosts/roadkill/n8n/README.md`](hosts/roadkill/n8n/README.md#postgresql-major-upgrades).
- **Metabase and its Postgres** carry `needs-backup` and `manual-upgrade`:
  Metabase migrates its application database in place on first start, and its
  Postgres has the same fresh-volume major-upgrade requirement. Take a manual
  backup before merging either; the procedure is in
  [`hosts/roadkill/metabase/README.md`](hosts/roadkill/metabase/README.md#postgresql-major-upgrades).
- **Hermes Agent** carries `needs-backup` and `manual-upgrade`: it migrates its
  saved state on start. Take a manual backup before merging one.
- **Postgres MCP Pro** carries `manual-upgrade`: it is pre-1.0,
  security-relevant, and its HTTP flags have changed between minors. Review
  the release notes and flags in `compose.yaml` before merging, per
  [`hosts/roadkill/postgres-mcp/README.md`](hosts/roadkill/postgres-mcp/README.md).
- **android-sms-gateway and MariaDB** carry `needs-backup` and `manual-upgrade`:
  the server migrates its schema on start, and a MariaDB major bump can migrate
  the datastore itself. Take a manual backup before merging either, per
  [`hosts/roadkill/android-sms-gateway/README.md`](hosts/roadkill/android-sms-gateway/README.md).
- **Grafana** carries `needs-backup` and `manual-upgrade`: it migrates its
  SQLite database in place on start and cannot be downgraded. Take a manual
  backup before merging one, per
  [`hosts/roadkill/monitoring/README.md`](hosts/roadkill/monitoring/README.md#backups).
- **Prometheus** carries `manual-upgrade` on major versions: storage format or
  flag defaults can change between majors. Metric history is disposable, so no
  backup is needed; minor and patch releases are routine.

A Caddy bump is the one update with a real safety net: `scripts/check.sh` runs
`caddy validate` against the image the compose file pins, so CI checks the
`Caddyfile` against the new Caddy before you merge.

## Two rules that are easy to break

1. **Never `docker compose down -v` here.** The `-v` discards `caddy_data`, the
   local CA, and every device's trust in it. A restart or `up -d` is safe; a
   volume removal is not.
2. **`tls internal` requires installing the CA on each client.** Extract it from
   the running container and add it to the trust store:

   ```bash
   docker compose exec caddy cat /data/caddy/pki/authorities/local/root.crt > caddy-root.crt
   ```

   macOS: `sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain caddy-root.crt`
   and use `/usr/bin/curl` to test, because Homebrew's curl uses its own bundle.
