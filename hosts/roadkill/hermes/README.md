# Hermes Agent

[Nous Research Hermes Agent](https://github.com/NousResearch/hermes-agent) on
`roadkill`, reachable at `https://hermes.roadkill.lan`. It runs as a single
container (the gateway, which also serves the browser Webapp on port 9120) and
stores everything in the `hermes-data` volume. The stack publishes no port and
is reached only through Caddy over `edge`.

The agent uses **your Open WebUI** as its model provider through Open WebUI's
OpenAI-compatible API. Messaging platforms (Telegram, Discord, etc.) are not
configured; add them later from the Webapp or `hermes gateway setup` if wanted.

## First start

`../pki/bundle.pem` must exist first — Hermes mounts it so it can call
`https://openwebui.roadkill.lan` (and any other `*.roadkill.lan` service)
without losing public roots.

```bash
cd /opt/homelab/hosts/roadkill/pki && ./make-bundle.sh   # once, and after a CA change
cd /opt/homelab/hosts/roadkill/hermes
cp .env.example .env
# Edit .env:
#   HERMES_DASHBOARD_BASIC_AUTH_USERNAME   login you choose (default admin)
#   HERMES_DASHBOARD_BASIC_AUTH_PASSWORD   password you choose
#   HERMES_DASHBOARD_BASIC_AUTH_SECRET     `openssl rand -hex 32`
#   OPENWEBUI_API_KEY                      Open WebUI -> Settings -> Account -> API Keys
chmod 600 .env
docker compose up -d
docker compose ps
```

The first `up -d` runs `config-init`, which seeds `/opt/data/config.yaml` from
the tracked `config.yaml` in this directory, and then starts the gateway with
the Webapp enabled at `https://hermes.roadkill.lan`. The seed is copied once
only; later settings live in the volume and win.

The record `hermes.roadkill.lan` → `192.168.0.231` is tracked in
[`../../pihole/config/dns-hosts.txt`](../../pihole/config/dns-hosts.txt) and
applied by `hosts/pihole/install.sh`. Then pick a model from Open WebUI:

```bash
docker compose exec hermes hermes model
# choose Open WebUI, then a model
# or: docker compose exec hermes hermes config set model.default <model-name>
docker compose restart hermes
```

You can also do this from the Webapp's settings once signed in. Sign in at
`https://hermes.roadkill.lan` with the username and password from `.env`.

After editing `caddy/Caddyfile` in the host directory, reload Caddy (it does not
watch the file):

```bash
cd /opt/homelab/hosts/roadkill
docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile
```

## Login

The Webapp's sign-in gate uses Hermes's built-in username/password provider,
supplied by `HERMES_DASHBOARD_BASIC_AUTH_*` on the container. It is one shared
credential with no MFA, intended for a LAN-only service behind Caddy's internal
TLS; never port-forward this site to the internet. Changing the password or
username in `.env` and recreating the container signs every browser out; without
`HERMES_DASHBOARD_BASIC_AUTH_SECRET` every gateway restart would sign you out.

## Model provider (Open WebUI)

The seeded `config.yaml` sets:

```yaml
model:
  provider: custom
  base_url: https://openwebui.roadkill.lan/api
  key_env: OPENWEBUI_API_KEY

custom_providers:
  - name: Open WebUI
    base_url: https://openwebui.roadkill.lan/api
    key_env: OPENWEBUI_API_KEY
```

Open WebUI's OpenAI-compatible endpoint is `/api/chat/completions`, which is
why the base URL ends at `/api`. `OPENWEBUI_API_KEY` comes from the gitignored
`.env`; the model name is chosen with `hermes model` or the Webapp.

The `custom_providers` entry is what makes Open WebUI appear in `hermes model`
and lets it probe `/api/models` for the model list. An anonymous
`model.provider: custom` route works for inference but is not listed by the
picker. Volumes seeded before that entry existed keep their old config, so add
the block to `/opt/data/config.yaml` in the volume (or choose **Custom endpoint
(enter URL manually)** once in `hermes model`) and restart.

Because Open WebUI in turn forwards to Ollama on the PC (`pc.lan:11434`), chat
stops if the PC is off or asleep.

## Upgrading

Hermes migrates its saved state on start. Take a manual backup with
`sudo systemctl start hermes-backup` (install the unit from
[Backups](#backups) if needed), check the release notes, then:

```bash
cd /opt/homelab/hosts/roadkill/hermes
docker compose pull hermes config-init
docker compose up -d
```

The image tag is pinned to an exact stable release. Renovate opens PRs labelled
`needs-backup` and `manual-upgrade`; do not merge one without a fresh backup.

## Backups

`hermes-backup.timer` snapshots the `hermes-data` volume nightly at 03:55 via
`backup.sh`. It stops the container for a few seconds (SQLite WAL cannot be
copied live), archives the volume, verifies gzip and that `./state.db` is
present, rotates archives older than 14 days, and optionally rsyncs off-box
when `HERMES_BACKUP_REMOTE` is set.

```bash
sudo cp /opt/homelab/hosts/roadkill/hermes/hermes-backup.service \
        /opt/homelab/hosts/roadkill/hermes/hermes-backup.timer \
        /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now hermes-backup.timer
systemctl list-timers hermes-backup.timer
sudo systemctl start hermes-backup     # once, now
```

Archives land in `/var/lib/hermes-backup`, root-owned and mode 0700: every chat
and memory is in there. Back up `.env` separately — it holds the login and the
Open WebUI API key and is not in the archive unless you added keys through the
Webapp (which stores them in the volume's `.env`).

Restore by stopping the container, unpacking the newest archive into a fresh
`hermes-data` volume, and starting it again:

```bash
cd /opt/homelab/hosts/roadkill/hermes
archive="$(sudo find /var/lib/hermes-backup -maxdepth 1 -name 'hermes-data-*.tgz' \
  -printf '%T@ %p\n' | sort -nr | head -n1 | cut -d' ' -f2-)"
echo "$archive"

docker compose down
docker volume rm hermes-data
docker volume create hermes-data
docker run --rm -v hermes-data:/data -v "$archive":/archive.tgz:ro alpine:3.24 \
  tar xzf /archive.tgz -C /data
docker compose up -d
```
