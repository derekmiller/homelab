# Metabase

BI front-end for the analytics views in barkeep's Postgres, reachable at
`https://metabase.roadkill.lan`. It has its own Postgres application database in
this Compose project and publishes no port; Caddy reaches it as `metabase:3000`
over `edge`.

State has two halves:

- `metabase-pgdata` — Metabase's application database (users, dashboards,
  questions, settings, data-source definitions).
- barkeep's Postgres — the actual analytics data, read over the external
  `barkeep_data` network as the analytics-scoped `metabase_reader` role.

## Configure

```bash
cd /opt/homelab/hosts/roadkill/metabase
cp .env.example .env
# Edit .env: generate POSTGRES_PASSWORD with `openssl rand -hex 32`.
# Set MB_LLM_ALLOWED_NETWORKS=allow-private only if using Metabase AI.
chmod 600 .env
```

`.env` is gitignored and must never be committed. This password belongs to the
application-database role `metabase`; it is not the `metabase_reader` password
used to query barkeep.

## First start

The `edge` and `barkeep_data` networks must already exist (Caddy's stack creates
`edge`; the barkeep deployment creates `barkeep_data`). Complete
[Configure](#configure) first, then start the stack:

```bash
docker compose up -d
docker compose ps
docker compose logs -f metabase
```

Wait for `Metabase Initialization COMPLETE`. On a fresh volume, create the admin
account at the sign-in page.

Install the backup units before relying on this stack — see
[Backups](#backups). The Pi-hole record and Caddy route for
`metabase.roadkill.lan` are part of the host stack; see
[`../README.md`](../README.md).

## Migrating the application database from barkeep

If Metabase previously ran in the barkeep checkout, its application database was
the `metabase` database inside barkeep's `db` container. Export it, restore it
into this stack's Postgres, and only then start this Metabase. Stop the old
Metabase first so the dump is consistent and the two containers do not both
claim the `metabase` name on `edge`.

1. Back up barkeep, then dump the old application database from barkeep's
   Postgres. Write the dump to your home directory, not
   `/var/lib/barkeep-backup`: that directory is root-only, so a normal shell
   redirection (`>`) fails with `Permission denied`. `--no-owner
   --no-privileges` lets the restore run as the new `metabase` role without a
   `barkeep` role in the new cluster. The dump contains users, dashboards,
   settings, and data-source definitions, so keep it mode `0600`:

   ```bash
   cd /opt/barkeep
   umask 077
   sudo systemctl start barkeep-backup
   ./scripts/compose.sh stop metabase

   dump="$HOME/metabase-app-$(date -u +%Y%m%dT%H%M%SZ).sql.gz"
   set -o pipefail
   ./scripts/compose.sh exec -T db \
     pg_dump -U barkeep --no-owner --no-privileges -d metabase \
     | gzip > "$dump"
   ls -lh "$dump"
   gzip -t "$dump"
   gzip -dc "$dump" | grep -F -- '-- PostgreSQL database dump complete' >/dev/null
   ```

   The completion-marker check must succeed before restoring.

2. Create this stack's `.env` as described in [Configure](#configure), then
   start only Postgres so the dump can be restored before Metabase runs:

   ```bash
   cd /opt/homelab/hosts/roadkill/metabase
   docker compose up -d postgres
   docker compose ps
   ```

3. Restore the dump into the fresh `metabase` database, then start Metabase.
   Use the same `dump` path from step 1:

   ```bash
   echo "$dump"
   gunzip -c "$dump" \
     | docker compose exec -T postgres psql -v ON_ERROR_STOP=1 -U metabase -d metabase
   docker compose up -d metabase
   docker compose logs -f metabase
   ```

4. Point DNS at the new name and deploy the Caddy changes from this repository.
   `metabase.roadkill.lan -> 192.168.0.231` is tracked in
   [`../../pihole/config/dns-hosts.txt`](../../pihole/config/dns-hosts.txt) (deploy
   the Pi-hole host with `cd ../pihole && sudo ./install.sh`), then apply the new
   Caddy network alias and site block:

   ```bash
   cd /opt/homelab && git pull
   cd hosts/roadkill
   docker compose up -d
   docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile
   ```

   `docker compose up -d` is needed for the `aliases:` change in
   `compose.yaml`, and `caddy reload` is needed because the bind-mounted
   Caddyfile is not watched. The old `barkeep.roadkill.lan` record has been
   removed from `dns-hosts.txt`, so deploying the Pi-hole host clears it once
   nothing still uses it.

5. Verify `https://metabase.roadkill.lan`: existing users, dashboards, and data
   sources are present, and the barkeep database still reports `analytics` only.

If the old Metabase container was the last reference to the `metabase` database
inside barkeep, drop it from barkeep's Postgres after verifying the new stack
(`DROP DATABASE metabase;`). Keep the pre-cutover dump until you are satisfied,
then remove it (`rm "$dump"`).

## Connecting to barkeep Postgres

Metabase joins `barkeep_data` in addition to `default` and `edge`, so the data
source defined in Metabase uses:

| Field | Value |
| ----- | ----- |
| Host | `db` |
| Port | `5432` |
| Database | `barkeep` |
| User | `metabase_reader` |
| Password | set out of band in barkeep (`\password metabase_reader`) |

`metabase_reader` is a login in `analytics_reader`: it reads the `analytics`
views and cannot see `core`. Do not connect as the `barkeep` owner role. The
barkeep checkout's `deploy/README.md` covers the role, network, and password.

Verify routing from the Metabase container:

```bash
docker compose exec metabase getent hosts db
```

An empty answer means Metabase is not on `barkeep_data`, or barkeep's `db` was
not recreated with its network override.

## Metabase AI

Metabase reaches the Tinfoil proxy at `http://tinfoil:3301/v1` because both join
`edge`. Because the address is private, Metabase requires
`MB_LLM_ALLOWED_NETWORKS=allow-private` in this stack's `.env`; then
`docker compose up -d metabase` to recreate (not `restart`). In Metabase, the
base URL is `http://tinfoil:3301/v1` and the model is one of the ids returned by
that endpoint.

`allow-private` permits every RFC1918 destination, not just the model, and the
feature sends table and column metadata (and sample rows when it needs them) to
that endpoint. A model on the LAN keeps the bar's numbers on the LAN; a weak one
produces plausible wrong SQL that still has to be reviewed. The Tinfoil proxy
itself is documented in `../compose.tinfoil.yaml` and `../README.md`.

Metabase also ships an MCP server at `/api/metabase-mcp`, which is how Open WebUI
queries the analytics views from a chat. It authenticates with OAuth 2.1 only —
no API key — and builds its discovery URLs from `MB_SITE_URL` / the request's
origin, so the client must use the public name, not `metabase:3000`:

```
https://metabase.roadkill.lan/api/metabase-mcp
```

That is why the name has to work from inside a container (`edge` alias, above)
rather than in the browser alone.

## Upgrading Metabase

The image tag is pinned to an exact release. A new Metabase migrates its
application database in place on first start, and an older version refuses to
start against a newer schema — there is no downgrade except restoring a backup.
Renovate PRs for `metabase/metabase` carry `needs-backup` and `manual-upgrade`;
never merge one without a fresh backup.

```bash
cd /opt/homelab/hosts/roadkill/metabase
sudo systemctl start metabase-backup
docker compose pull metabase
docker compose up -d metabase
docker compose logs -f metabase
```

There is no published port; read the running version from inside the container
instead of `docker inspect` (which reports the tag the container was created
with, not what it runs):

```bash
docker compose exec metabase curl -fsS http://localhost:3000/api/session/properties \
  | grep -o '"tag":"v[^"]*"'
```

The version it prints must match the new pin; if it still reports the old
release, the container was not recreated. Wait for `Metabase Initialization
COMPLETE`; interrupting a migration is how a half-migrated application database
happens.

### PostgreSQL major upgrades

A Postgres major version bump (for example `19` to `20`) cannot start on the
previous major's data directory. The official image keeps versioned data under
`/var/lib/postgresql`, and Postgres refuses to open files written by an older
major version. Treat the upgrade as a dump and restore into a fresh volume, not
an in-place image bump.

Renovate labels the Postgres PR `needs-backup` and `manual-upgrade`. Take the
dump with the **old** Postgres container before pulling the new `compose.yaml`:

1. With the **old** Postgres container still running, take a fresh dump and
   capture its path as `$dump` using [Taking a dump now](#taking-a-dump-now).

2. Merge the Renovate PR and pull the new Compose file:

   ```bash
   cd /opt/homelab && git pull
   ```

3. Stop Metabase and the old Postgres, then discard the old data volume. Do
   **not** use `down -v` without checking what else it would remove.

   ```bash
   cd /opt/homelab/hosts/roadkill/metabase
   docker compose down
   docker volume rm metabase-pgdata
   ```

4. Start only the new Postgres and wait for it to become healthy:

   ```bash
   docker compose pull postgres
   docker compose up -d postgres
   docker compose ps
   ```

5. Restore `$dump` and start Metabase using the commands in
   [Restoring a backup](#restoring-a-backup); skip its `stop metabase` line
   because step 3 already stopped the stack. Then verify:

   ```bash
   docker compose ps
   docker compose logs --tail=100 metabase
   ```

   Confirm `https://metabase.roadkill.lan` loads with existing dashboards and
   data sources, then run a manual `sudo systemctl start metabase-backup` on the
   new major version.

## Backups

`metabase-backup.timer` dumps the application database nightly at 04:05 via
`backup.sh`. It runs `pg_dump` against the live database (no downtime), verifies
gzip and the `pg_dump` completion marker, rotates dumps older than 14 days, and
optionally rsyncs off-box when `METABASE_BACKUP_REMOTE` is set.

```bash
sudo cp /opt/homelab/hosts/roadkill/metabase/metabase-backup.service \
        /opt/homelab/hosts/roadkill/metabase/metabase-backup.timer \
        /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now metabase-backup.timer
systemctl list-timers metabase-backup.timer
sudo systemctl start metabase-backup     # once, now
```

Dumps land in `/var/lib/metabase-backup`, root-owned and mode 0700.

### Taking a dump now

Run the backup service immediately and capture the newest archive's path in
`$dump`:

```bash
sudo systemctl start metabase-backup
systemctl status metabase-backup --no-pager
dump="$(sudo find /var/lib/metabase-backup -maxdepth 1 -name 'metabase-*.sql.gz' \
  -printf '%T@ %p\n' | sort -nr | head -n1 | cut -d' ' -f2-)"
echo "$dump"
```

### Restoring a backup

Stop Metabase, replace its application database with `$dump`, and start it
again. Recreating the database makes this safe even when the existing one still
has tables; `WITH (FORCE)` drops any leftover connections.

```bash
cd /opt/homelab/hosts/roadkill/metabase
docker compose stop metabase
docker compose exec -T postgres psql -v ON_ERROR_STOP=1 -U metabase -d postgres \
  -c 'DROP DATABASE IF EXISTS metabase WITH (FORCE)' \
  -c 'CREATE DATABASE metabase OWNER metabase'
sudo gunzip -c "$dump" \
  | docker compose exec -T postgres psql -v ON_ERROR_STOP=1 -U metabase -d metabase
docker compose start metabase
```

If you are in a new shell, re-run the path lookup in
[Taking a dump now](#taking-a-dump-now) before this block.

This backup covers dashboards, users, questions, and data-source definitions.
The analytics data itself lives in barkeep's Postgres and is covered by
barkeep's own backup timer.
