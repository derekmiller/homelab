# n8n

Workflow automation on `roadkill`, reachable at `https://n8n.roadkill.lan`.
State lives in a dedicated Postgres container in the same Compose project; the
stack publishes no port and is reached only through Caddy over `edge`.

## First start

`../pki/bundle.pem` must exist first — n8n mounts it so workflows can call
other `*.roadkill.lan` services (Metabase at `https://barkeep.roadkill.lan`,
Open WebUI at `https://openwebui.roadkill.lan`) without losing public roots.
Docker creates a *directory* at a missing bind source, so a forgotten step
shows up as a file that is not a file rather than as a clear error.

```bash
cd /opt/homelab/hosts/roadkill/pki && ./make-bundle.sh   # once, and after a CA change
cd /opt/homelab/hosts/roadkill/n8n
cp .env.example .env
# Edit .env: generate each value with `openssl rand -hex 32`.
#   POSTGRES_PASSWORD     the n8n database user's password
#   N8N_ENCRYPTION_KEY    encrypts saved credentials; losing or changing it
#                         makes every stored credential unreadable
chmod 600 .env
docker compose up -d
docker compose ps
```

`.env` is gitignored and must never be committed. Keep a copy of
`N8N_ENCRYPTION_KEY` somewhere safe and off this host: it is not in the database
dump, so a restore without it brings back workflows but not usable credentials.

Then add the Pi-hole local DNS record `n8n.roadkill.lan` → `192.168.0.231`.
The first visit sets up the owner account. That account is the only thing
protecting the instance on the LAN, so use a real password and enable 2FA if
offered.

After editing `caddy/Caddyfile` in the host directory, reload Caddy (it does
not watch the file):

```bash
cd /opt/homelab/hosts/roadkill
docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile
```

## Upgrading

n8n migrates its Postgres schema on start. Take a manual backup, read the
release notes, then:

```bash
cd /opt/homelab/hosts/roadkill/n8n
docker compose pull n8n
docker compose up -d n8n
```

The image tag is pinned to an exact stable release. Renovate opens PRs labelled
`needs-backup` and `manual-upgrade`; do not merge one without a fresh backup.

## Connecting to barkeep Postgres

n8n joins the external `barkeep_data` network (created once on the host by the
barkeep deployment, `docker network create barkeep_data`) in addition to
`default` and `edge`. From an n8n Postgres credential use:

| Field | Value |
| ----- | ----- |
| Host | `db` |
| Port | `5432` |
| Database | `barkeep` |
| User | `n8n_reader` |
| Password | set out of band in barkeep (`\password n8n_reader`) |

`n8n_reader` is a login in `analytics_reader`: it can query the `analytics`
views and cannot see `core`. Do not connect as the `barkeep` owner role. The
barkeep checkout's `deploy/README.md` covers creating the network, applying
migration `009`, and setting the password.

Verify routing from the n8n container before editing the credential:

```bash
docker compose exec n8n getent hosts db
```

An empty answer means n8n is not on `barkeep_data` or barkeep's `db` has not
been recreated with its override; n8n reports `getaddrinfo EAI_AGAIN db`.

## Backups

`n8n-backup.timer` dumps the database nightly at 03:50 via `backup.sh`. It runs
`pg_dump` against the live database (no downtime), verifies gzip and the
`pg_dump` completion marker, rotates dumps older than 14 days, and optionally
rsyncs off-box when `N8N_BACKUP_REMOTE` is set. Binary workflow data is stored
in Postgres (`N8N_DEFAULT_BINARY_DATA_MODE=database`), so the dump is complete
apart from the encryption key.

```bash
sudo cp /opt/homelab/hosts/roadkill/n8n/n8n-backup.service \
        /opt/homelab/hosts/roadkill/n8n/n8n-backup.timer \
        /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now n8n-backup.timer
systemctl list-timers n8n-backup.timer
sudo systemctl start n8n-backup     # once, now
```

Dumps land in `/var/lib/n8n-backup`, root-owned and mode 0700. Restore into a
fresh database with:

```bash
cd /opt/homelab/hosts/roadkill/n8n
docker compose stop n8n
gunzip -c /var/lib/n8n-backup/n8n-<timestamp>.sql.gz \
  | docker compose exec -T postgres psql -U n8n -d n8n
docker compose start n8n
```
