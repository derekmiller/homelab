# n8n

Workflow automation on `roadkill`, reachable at `https://n8n.roadkill.lan`.
State lives in a dedicated Postgres container in the same Compose project; the
stack publishes no port and is reached only through Caddy over `edge`.

## First start

`../pki/bundle.pem` must exist first — n8n mounts it so workflows can call
other `*.roadkill.lan` services (Metabase at `https://metabase.roadkill.lan`,
Open WebUI at `https://openwebui.roadkill.lan`) without losing public roots.
Docker creates a *directory* at a missing bind source, so a forgotten step
shows up as a file that is not a file rather than as a clear error.

```bash
cd /opt/homelab/hosts/roadkill/pki && ./make-bundle.sh   # once, and after a CA change
docker network create n8n_metrics   # once; shared only by n8n and Prometheus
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

The record `n8n.roadkill.lan` → `192.168.0.231` is tracked in
[`../../pihole/config/dns-hosts.txt`](../../pihole/config/dns-hosts.txt) and
applied by `hosts/pihole/install.sh`.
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

n8n migrates its Postgres schema on start. Take a manual backup with
`sudo systemctl start n8n-backup` (install the unit from
[Backups](#backups) if needed), read the release notes, then:

```bash
cd /opt/homelab/hosts/roadkill/n8n
docker compose pull n8n
docker compose up -d n8n
```

The image tag is pinned to an exact stable release. Renovate opens PRs labelled
`needs-backup` and `manual-upgrade`; do not merge one without a fresh backup.

### PostgreSQL major upgrades

A Postgres major version bump (for example `18` to `19`) cannot start on the
previous major's data directory. The official image keeps versioned data under
`/var/lib/postgresql`, and Postgres refuses to open files written by an older
major version. Treat the upgrade as a dump and restore into a fresh volume,
not an in-place image bump.

Renovate labels the Postgres PR `needs-backup` and `manual-upgrade`. Take the
dump with the **old** Postgres container before pulling the new `compose.yaml`,
and make sure the `N8N_ENCRYPTION_KEY` from `.env` is saved somewhere safe: it
is not in the dump, and a restore without it brings back workflows but not
usable credentials.

1. Take a fresh dump and capture its path in `$dump` for the later restore
   step (install the unit from [Backups](#backups) first if needed):

   ```bash
   sudo systemctl start n8n-backup
   systemctl status n8n-backup --no-pager
   dump="$(sudo find /var/lib/n8n-backup -maxdepth 1 -name 'n8n-*.sql.gz' \
     -printf '%T@ %p\n' | sort -nr | head -n1 | cut -d' ' -f2-)"
   echo "$dump"
   ```

2. Merge the Renovate PR and pull the new Compose file:

   ```bash
   cd /opt/homelab
   git pull
   ```

3. Stop n8n and the old Postgres, then discard the old data volume. The
   verified dump is the recovery source; do **not** use `down -v`, because
   that would also remove `n8n-data`.

   ```bash
   cd /opt/homelab/hosts/roadkill/n8n
   docker compose down
   docker volume rm n8n-pgdata
   ```

4. Start only the new Postgres and wait for it to become healthy. Starting
   only `postgres` keeps n8n from connecting while the database is empty:

   ```bash
   docker compose pull postgres
   docker compose up -d postgres
   docker compose ps
   ```

5. Restore the dump into the fresh `n8n` database. `ON_ERROR_STOP=1` makes
   `psql` fail instead of silently continuing past a bad statement:

   ```bash
   sudo gunzip -c "$dump" \
     | docker compose exec -T postgres psql -v ON_ERROR_STOP=1 -U n8n -d n8n
   ```

6. Start n8n and verify the upgrade:

   ```bash
   docker compose up -d n8n
   docker compose ps
   docker compose logs --tail=100 n8n
   ```

   Open `https://n8n.roadkill.lan`, confirm existing workflows and credentials
   are present, and run a manual `sudo systemctl start n8n-backup` on the new
   major version.

If verification fails, keep the dump and encryption key, stop and remove the
new containers and `n8n-pgdata` volume, restore the previous Postgres image
tag in `compose.yaml`, and restore the same dump into a fresh volume for that
major version.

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

## Monitoring

n8n exposes Prometheus metrics at `/metrics`; the `N8N_METRICS*` settings in
`compose.yaml` enable the endpoint, per-workflow labels, and the workflow
ID-to-name lookup. The endpoint has no authentication, so Caddy returns 404
for the public `/metrics` path and Prometheus scrapes `n8n:5678` directly over
the external `n8n_metrics` network. Create that network once with
`docker network create n8n_metrics`; both this stack and `monitoring` join it,
and `docker compose up -d` fails clearly if it is missing.

The dashboard and `N8nWorkflowFailed` alert follow the current workflows
automatically, with no job list to maintain. Manual editor runs are excluded.
Alertmanager sends failures to ntfy with the workflow name and a link to its
executions; Prometheus keeps aggregate history, not a run's inputs, outputs,
or error message. A workflow that stops running without recording a failure
does not alert. See [`../monitoring/README.md`](../monitoring/README.md) for the
dashboard, alert, and private-network details.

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
dump="$(sudo find /var/lib/n8n-backup -maxdepth 1 -name 'n8n-*.sql.gz' \
  -printf '%T@ %p\n' | sort -nr | head -n1 | cut -d' ' -f2-)"
echo "$dump"
sudo gunzip -c "$dump" \
  | docker compose exec -T postgres psql -v ON_ERROR_STOP=1 -U n8n -d n8n
docker compose start n8n
```
