# roadkill

The always-on Linux box on the LAN: 192.168.0.231, Ubuntu 26.04. It runs the
reverse proxy for every service on the LAN, plus the applications in this
directory. Every application stack lives here as its own Compose project; most
are reached by name over the shared `edge` network, while loopback or
private-network stacks are noted in the table below.

## What runs here

| Compose project | File              | Address                             |
| --------------- | ----------------- | ----------------------------------- |
| `edge`          | `compose.yaml`    | 80, 443 (and 443/udp for HTTP/3)    |
| `tinfoil`       | `compose.tinfoil.yaml` | 127.0.0.1:3301 only            |
| `metabase`      | `metabase/compose.yaml` | `metabase:3000` over `edge`  |
| `openwebui`     | `openwebui/compose.yaml` | `openwebui:8080` over `edge`  |
| `n8n`           | `n8n/compose.yaml` | `n8n:5678` over `edge`        |
| `hermes`        | `hermes/compose.yaml` | `hermes:9120` over `edge`  |
| `postgres-mcp`  | `postgres-mcp/compose.yaml` | `127.0.0.1:8765`; `barkeep-mcp` |
| `android-sms-gateway` | `android-sms-gateway/compose.yaml` | `android-sms-gateway:3000` over `edge` |
| `monitoring`    | `monitoring/compose.yaml` | `grafana:3000` over `edge`; exporters internal |

## Names and TLS

Every site name is an A record served by Pi-hole, all pointing at 192.168.0.231.
The records are tracked in [`hosts/pihole/config/dns-hosts.txt`](../pihole/config/dns-hosts.txt)
and applied on the Pi-hole host by `hosts/pihole/install.sh` — edit that file
rather than the Pi-hole web UI. Caddy uses `tls internal`, so each client needs
Caddy's root certificate installed once — see the repository README. Without
that step names resolve and browsers still warn.

Current sites:

- `hermes.roadkill.lan` → `hermes:9120`, the stack in `hermes/`.
- `metabase.roadkill.lan` → `metabase:3000`, the stack in `metabase/`.
- `n8n.roadkill.lan` → `n8n:5678`, the stack in `n8n/`.
- `openwebui.roadkill.lan` → `openwebui:8080`, the stack in `openwebui/`.
- `android-sms-gateway.roadkill.lan` → `android-sms-gateway:3000`, the stack
  in `android-sms-gateway/`.
- `grafana.roadkill.lan` → `grafana:3000`, the monitoring UI in `monitoring/`.
- `roadkill.lan` → redirect to `metabase.roadkill.lan`.

To add a service: attach its container to the `edge` network (an external
network in its own Compose file), add a site block to `caddy/Caddyfile`, **add
the same name to Caddy's `aliases:` in `compose.yaml`** (see below), add its
A record to [`../pihole/config/dns-hosts.txt`](../pihole/config/dns-hosts.txt)
and deploy the pihole host (`cd ../pihole && sudo ./install.sh`), then reload:

```bash
docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile
```

`caddy/` is mounted as a directory, not a single file, so a `git pull` that
replaces Caddyfile is seen inside the container without recreating it. The image
runs `caddy run` **without `--watch`**, so editing the Caddyfile changes nothing
until that reload command runs. `reload` is graceful and drops no connections;
`restart` does.

`docker compose up -d` is still needed for `compose.yaml` changes, including a
new alias in the `aliases:` list below.

Reload needs the admin endpoint, which the global block binds to
`127.0.0.1:2019` inside the container. That is deliberate and safe: it is not
published, and binding loopback keeps it off the container's own interfaces. If
someone sets `admin off`, reload fails with `dial tcp [::1]:2019: connect:
connection refused` and the only way in is `docker compose restart caddy` —
which is also what you need **once** after changing the `admin` line itself,
because the old config has to be replaced before the new API exists.

An application stack this host runs lives in a subdirectory (`hosts/roadkill/`
`<app>/`), with its own `name:` and its own Compose project. Its state, backups,
and upgrade steps live with it, not in a sibling repository.

### Containers calling a `.lan` name

Two things break here, in order, and neither one looks like a network fault.

**1. The name resolves to the host, and the host is not reachable from inside.**
Pi-hole points every site name at 192.168.0.231, so a container that calls
`https://metabase.roadkill.lan/api/health` sends the packet to its own host's
published port. Docker DNATs that correctly for traffic arriving from the LAN;
the hairpin from the bridge is dropped, so the request **hangs** until it times
out instead of being refused. The browser on the same machine works, which makes
it look like the container is broken.

Caddy therefore carries every site name as a network alias:

```yaml
    networks:
      edge:
        aliases:
          - metabase.roadkill.lan
```

Any container on `edge` now resolves the name to Caddy's container and never
leaves the bridge. A name that is missing from that list keeps the broken path
silently.

**2. Caddy's CA is not in a container's trust store.** `tls internal` means the
leaf is signed by a root that only the devices have installed. A container gets
`unable to get local issuer certificate` — see `pki/`:

```bash
cd pki && ./make-bundle.sh        # before the first `up -d` of a stack that needs it
```

`pki/bundle.pem` is the public roots plus Caddy's, and the stack that calls a
`.lan` name mounts it and points `AIOHTTP_CLIENT_SSL_CERT_FILE` at it. Do **not**
point that variable at `caddy-root.crt` alone: it replaces the trust store, so
public HTTPS stops working for that container too.

## Deploying and updating

```bash
sudo mkdir -p /opt/homelab && sudo chown "$USER": /opt/homelab
git clone https://github.com/derekmiller/homelab.git /opt/homelab
cd /opt/homelab/hosts/roadkill
docker compose up -d
```

`/opt` is root-owned. This directory has to belong to the user who runs Compose:
the Caddyfile is bind-mounted from this checkout, and a root-owned tree means
running Compose with `sudo` from then on.

The clone is HTTPS on purpose: the repo is public and this host only pulls, so
it needs no SSH key. `git pull` here works unauthenticated too.

```bash
cd /opt/homelab && git pull && cd hosts/roadkill && docker compose up -d
# Caddyfile changes also need a reload:
docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile
```

This root Compose project starts Caddy only. The application stacks in
`metabase/`, `openwebui/`, `n8n/`, `hermes/`, `postgres-mcp/`,
`android-sms-gateway/`, and `monitoring/` are separate Compose projects; update
each from its own directory per its README.

Run `../../scripts/check.sh` first; CI runs the same script on every push.

## The one irreversible mistake

`docker compose down -v` deletes `edge_caddy_data`. That volume holds Caddy's
local CA — the root certificate every device on this LAN has trusted — so the
next start generates a new one and every browser shows
`ERR_CERT_AUTHORITY_INVALID` until the new root is installed everywhere.

`docker compose down` without `-v` is fine. `up -d` is fine.

## Metabase

`metabase/` is the BI front-end for barkeep's Postgres. It has its own
application-database Postgres container and backup timer; it reads the analytics
views from barkeep's Postgres over `barkeep_data` as `metabase_reader`. First
start, migrating the application database, Metabase AI and MCP, backups, and
upgrades are in [`metabase/README.md`](metabase/README.md). It publishes no port;
Caddy reaches it as `metabase:3000` over `edge`, and its public name is
`https://metabase.roadkill.lan`.

## Postgres MCP Pro

`postgres-mcp/` serves barkeep's analytics views at
`http://postgres-mcp:8000/mcp` for Open WebUI over the private external
`barkeep-mcp` network, and at `http://127.0.0.1:8765/mcp` for agents on the
roadkill host. It requires barkeep migration `011_agent_reader.sql` (barkeep PR
#23) first. Unlike Metabase's MCP, it has no authentication or OAuth:
it is not on `edge`, has no Caddy site, and the `agent_reader` role in barkeep's
Postgres is what limits it to the `analytics` schema. It has its own README with
the security model, first-start, Open WebUI connector setup, verification,
upgrade, and password-rotation steps:
[`postgres-mcp/README.md`](postgres-mcp/README.md).

## Monitoring

`monitoring/` is Prometheus + Grafana + Alertmanager, with node-exporter for
host metrics and blackbox-exporter probing every public site through Caddy.
Grafana is the only exposed UI (`https://grafana.roadkill.lan`); Prometheus,
Alertmanager, the exporters, and the ntfy bridge publish no ports. Alerts go to
an ntfy topic through a small webhook bridge. First start (including
`pki/make-bundle.sh`), dashboards, alert rules, backups, and upgrades are in
[`monitoring/README.md`](monitoring/README.md). The backups run as
`grafana-backup.timer` in that directory.

## Hermes Agent

`hermes/` is the Nous Research Hermes Agent, a self-hosted personal AI agent.
It has its own README with first-start, model-provider, upgrade, and restore
steps: [`hermes/README.md`](hermes/README.md). It publishes no port; Caddy
reaches it as `hermes:9120` over `edge`. Its `.env` (gitignored) holds the
Webapp login, session secret, and the Open WebUI API key.

## n8n

`n8n/` is workflow automation with its own Postgres container. It has its own
README with first-start, upgrade, and restore steps: [`n8n/README.md`](n8n/README.md).
It publishes no port; Caddy reaches it as `n8n:5678` over `edge`. Its `.env`
(gitignored) holds the database password and the credential encryption key. It
also joins the external `barkeep_data` network, which gives workflows access to
barkeep's Postgres as the analytics-only `n8n_reader` role without putting the
database on `edge`; see [`n8n/README.md`](n8n/README.md#connecting-to-barkeep-postgres).

## Open WebUI

`openwebui/` is the chat front-end. It needs no GPU, so it runs here while
Ollama stays on the PC, where the GPU is. That split is the stack's one runtime
dependency this host does not own: if the PC is asleep, chat stops. The
upstream is `http://pc.lan:11434`, set in `openwebui/compose.yaml`.

```bash
cd /opt/homelab/hosts/roadkill/pki && ./make-bundle.sh   # once, and after a CA change
docker volume create open-webui                          # idempotent; keeps existing data
cd /opt/homelab/hosts/roadkill/openwebui
cp .env.example .env
# Edit .env: generate WEBUI_SECRET_KEY with `openssl rand -hex 32`.
chmod 600 .env
docker compose up -d
docker compose ps
```

`.env` is gitignored and must never be committed. Keep a copy of
`WEBUI_SECRET_KEY` somewhere safe and off this host: it is not in the volume
backup, so a restore without it brings back chats but forces everyone to log in
again and reconnect OAuth tool servers.

It publishes no port. Caddy reaches it as `openwebui:8080` over `edge`. It also
joins the private `barkeep-mcp` network to reach Postgres MCP Pro without
exposing that unauthenticated server through Caddy; see
[Postgres MCP Pro](#postgres-mcp-pro).

State lives in the `open-webui` volume, created explicitly on the host and
declared `external: true` with that exact name rather than the project-prefixed
default. Compose therefore never creates, renames, or deletes it, and a project
rename cannot orphan it.

`pki/bundle.pem` is mounted read-only and named by `AIOHTTP_CLIENT_SSL_CERT_FILE`,
with the conventional `SSL_CERT_FILE` and `REQUESTS_CA_BUNDLE` pointing at the
same file for the libraries that read those instead. Without one of them the
container has no reason to trust Caddy's root: the MCP client's default context
falls back to the system OpenSSL paths, which hold only public roots, and the
handshake fails with `unable to get local issuer certificate`. Docker creates a
**directory** at a missing bind source, so if the connector reports a TLS error
the first thing to check is that the bundle was generated.

`WEBUI_AUTH` is `"True"` and password login is enabled with
`ENABLE_LOGIN_FORM` and `ENABLE_PASSWORD_AUTH`. The first account created at the
sign-in page becomes the admin, and the Metabase MCP connector stores its OAuth
token per Open WebUI user, so a real one is not optional. Chats made while auth
was off belong to the built-in anonymous user, so they may not appear under
that account — the rows are still in `webui.db`, and reassigning them is a
deliberate SQL change against a verified backup, not a default.

With persistent config enabled (the default), Open WebUI saves admin toggles
in `ui.*` keys in the `config` table of `webui.db`, and an existing row wins
over the matching `ENABLE_*` environment variable. In particular, changing
`ENABLE_LOGIN_FORM` here does not override a stored `ui.enable_login_form` row.
If a saved toggle locks you out (for example the login form was turned off
around the time auth was enabled), correct the row with the container stopped,
after a backup:

```bash
sudo systemctl start openwebui-backup
cd /opt/homelab/hosts/roadkill/openwebui
docker compose stop openwebui
docker run --rm -v open-webui:/data --entrypoint python3 \
  ghcr.io/open-webui/open-webui:v0.14.3 -c '
import json, sqlite3, time
con = sqlite3.connect("/data/webui.db")
con.execute(
    "INSERT INTO config(key, value, updated_at) VALUES(?, ?, ?) "
    "ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at",
    ("ui.enable_login_form", json.dumps(True), int(time.time())),
)
con.commit()
'
docker compose up -d
```

Do not fix this with `ENABLE_PERSISTENT_CONFIG=false`: it makes environment
variables authoritative for that run, but also stops admin UI changes from
persisting, so it is a diagnostic override rather than a setting.

`WEBUI_SECRET_KEY` is what signs sessions and encrypts stored OAuth client info
and tokens. If the container is recreated without it set, the entrypoint
generates a new `/app/backend/.webui_secret_key` in the container layer (not in
the `open-webui` volume), so the key changes each time. Setting it from `.env`
pins it. If the logs report

```text
Failed to lazily add OAuth client mcp:metabase from config: InvalidToken.
Stored OAuth client data is invalid; reconnect this tool server.
Is WEBUI_SECRET_KEY set and unchanged?
```

the stored OAuth client was encrypted with a different key and cannot be
recovered. Pin the current key in `.env` (or generate a new one), recreate the
stack, and reconnect the tool server in Open WebUI so its client info is
re-encrypted under the pinned key.

### Upgrading

Open WebUI migrates `webui.db` in place on start. Renovate PRs carry
`needs-backup` and `manual-upgrade`; take a fresh backup and review the release
notes before deploying one.

1. Take a backup through the systemd unit. The default backup directory is
   root-only, so a plain `./backup.sh` as your normal user fails on `mkdir`.
   If the unit is not installed yet, install it from [Backups](#backups) first:

   ```bash
   sudo systemctl start openwebui-backup
   systemctl status openwebui-backup --no-pager
   sudo ls -lt /var/lib/openwebui-backup | head
   ```

2. Merge the PR and pull on the host:

   ```bash
   cd /opt/homelab
   git pull
   ```

3. Deploy from the stack's own directory (`hosts/roadkill` does not include this
   Compose project), then watch startup and migrations settle:

   ```bash
   cd /opt/homelab/hosts/roadkill/openwebui
   docker compose pull openwebui
   docker compose up -d
   docker compose ps
   docker compose logs --tail=100 openwebui
   ```

4. Verify `https://openwebui.roadkill.lan`: existing chats and models load, the
   Ollama upstream works, and Hermes can still list/use Open WebUI models. If
   the update fails, revert the image tag in `compose.yaml` and restore the
   pre-update backup as described below.

### Backups

`openwebui-backup.timer` takes a nightly snapshot at 03:45. It stops the
container for a few seconds, because SQLite cannot be trusted to a filesystem
copy while it is being written, then verifies the archive and restarts it.

```bash
sudo cp /opt/homelab/hosts/roadkill/openwebui/openwebui-backup.service \
        /opt/homelab/hosts/roadkill/openwebui/openwebui-backup.timer \
        /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now openwebui-backup.timer
systemctl list-timers openwebui-backup.timer
sudo systemctl start openwebui-backup     # once, now
```

Archives land in `/var/lib/openwebui-backup`, root-owned and mode 0700: every
chat is in there. A failed run never rotates away the last good copy, and an
archive without `./webui.db` is treated as a failure rather than a small backup.

Run backups with `sudo systemctl start openwebui-backup`, or as root with
`sudo ./backup.sh`. To restore a backup after a failed update, revert the image
tag in `openwebui/compose.yaml` to the previous version first, then replace the
volume from the newest archive:

```bash
cd /opt/homelab/hosts/roadkill/openwebui
archive="$(sudo find /var/lib/openwebui-backup -maxdepth 1 -name 'open-webui-*.tgz' \
  -printf '%T@ %p\n' | sort -nr | head -n1 | cut -d' ' -f2-)"
echo "$archive"

docker compose down
docker volume rm open-webui
docker volume create open-webui
docker run --rm -v open-webui:/data -v "$archive":/archive.tgz:ro alpine:3.24 \
  tar xzf /archive.tgz -C /data
docker compose up -d
```

## android-sms-gateway

`android-sms-gateway/` is the server half of SMS Gateway for Android: a REST
API that sends and receives SMS/MMS through the Android app running on a phone
on this LAN. It has its own README with first-start, SSE-only phone setup,
upgrade, and restore steps:
[`android-sms-gateway/README.md`](android-sms-gateway/README.md). It publishes
no port; Caddy reaches it as `android-sms-gateway:3000` over `edge`. Its `.env`
(gitignored) holds the private registration token, JWT secret, and database
passwords.
