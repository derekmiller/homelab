# postgres-mcp

Postgres MCP Pro serves barkeep's analytics views to agents running **on the
roadkill host** over the Model Context Protocol. It replaces the Metabase MCP
for clients that need read-only SQL and `EXPLAIN` without OAuth. It publishes
no LAN port and has no Caddy site.

## Security model

Treat the Postgres role as the boundary, not the MCP server:

- Postgres MCP Pro's Streamable HTTP transport has **no authentication**, and
  `--access-mode=restricted` only makes transactions read-only and caps
  execution time. It does not scope schemas.
- The database login is `agent_reader`, a member of `analytics_reader` (the
  `analytics` schema only, no `core`) and never the `barkeep` owner. Do not
  reuse `metabase_reader` or `n8n_reader`.
- The port is published on `127.0.0.1:8765` only, and the container is **not**
  attached to `edge`. Nothing is reachable from the LAN.
- The container **is** attached to `barkeep_data`, because that is the only
  network on which barkeep's `db` resolves. Any container on `barkeep_data` can
  therefore open a TCP connection to port 8000 inside this container.
  `--allowed-hosts` only checks the `Host` header (DNS-rebinding protection)
  and can be forged; it is not authentication. Do not add it expecting access
  control.
- Do not add this stack to `edge`, Caddy, or a LAN port publish.

## Prerequisites

Barkeep must already have:

- the external `barkeep_data` network with its Postgres reachable as `db` on
  port `5432`, database `barkeep`;
- a login role `agent_reader` that is a member of `analytics_reader` and has no
  privileges on `core`.

If `agent_reader` does not exist, stop: barkeep needs a migration to create it.
Do not create or alter roles outside the barkeep migrations.

## First start

Run on the roadkill host, in the deployment checkout (`/opt/homelab`):

```bash
cd /opt/homelab/hosts/roadkill/postgres-mcp
umask 077
printf 'AGENT_READER_PASSWORD=%s\n' "$(openssl rand -hex 24)" > .env
chmod 600 .env
docker compose up -d
docker compose ps
docker compose logs --tail=100 postgres-mcp
```

The password is written straight to `.env` and never echoed. Do not print
`.env`, and do not run `docker compose config` in a terminal you keep logs of:
it expands `${AGENT_READER_PASSWORD}` into the rendered URI.

Set the same password on the Postgres role from the barkeep checkout on
roadkill. `\password` prompts twice without echoing:

```bash
./scripts/compose.sh exec db psql -U barkeep -d barkeep -c '\password agent_reader'
```

The server starts even when the database login fails: it logs a warning and
leaves database tools failing until a valid connection is established. After
setting the role password, restart the container so it connects with the new
one:

```bash
docker compose restart postgres-mcp
```

Expected startup logs:

- `Starting PostgreSQL MCP Server in RESTRICTED mode`
- `Successfully connected to database and initialized connection pool`
- `Accepting Host headers:` including `127.0.0.1:*` and `localhost:*`
- a warning that the HTTP transport has no authentication (expected in Docker,
  even though the published port is loopback only)

Verify through the MCP `execute_sql` tool (the image does not ship `psql`):

- confirm the role: `SELECT pg_has_role(current_user, 'analytics_reader', 'MEMBER')`
  returns true and `SELECT has_schema_privilege(current_user, 'core', 'USAGE')`
  returns false;
- `SELECT count(*) FROM analytics.v_daily_total` succeeds;
- `SELECT count(*) FROM core.sale_line` fails with permission denied (schema-
  or table-level both count).

If practical, do an MCP `initialize`/`tools/list` round trip against
`http://127.0.0.1:8765/mcp` and confirm `execute_sql` and `explain_query` are
available.

## Client connection

Endpoint: `http://127.0.0.1:8765/mcp` (Streamable HTTP, not SSE).

Use the literal `127.0.0.1`, not `localhost`: `localhost` may resolve to `::1`,
where nothing is published. The endpoint has no TLS; it is loopback only.

Generic MCP client configuration (some clients spell the transport field
differently):

```json
{
  "mcpServers": {
    "barkeep": {
      "type": "streamable-http",
      "url": "http://127.0.0.1:8765/mcp"
    }
  }
}
```

### Clients elsewhere

The client must run on the roadkill host itself. Two other cases do not work
with this setup:

- **A container on roadkill** (Open WebUI, Hermes, n8n) cannot use the loopback
  URL: `127.0.0.1` inside a container is the container itself. Do not fix this
  by attaching the server to `edge` or publishing it on the LAN. If a
  containerized client needs access, design it explicitly; remember the server
  must stay on `barkeep_data`, so other containers there can already reach its
  port, and `--allowed-hosts` is not authentication.
- **A client on another machine** (such as the PC) can use an SSH tunnel to
  roadkill and then the same URL locally:

  ```bash
  ssh -N -L 8765:127.0.0.1:8765 <user>@192.168.0.231
  ```

  The tunnel carries the unauthenticated HTTP connection inside SSH; do not
  expose port 8765 directly.

## Upgrading

Postgres MCP Pro is pre-1.0 and its HTTP flags have changed between minor
releases. Renovate PRs carry the `manual-upgrade` label; read the release notes
and check the flags in `compose.yaml` before merging.

1. Bump the pinned image tag in `compose.yaml` (never `latest`), merge the PR,
   and pull on the host:

   ```bash
   cd /opt/homelab && git pull
   cd hosts/roadkill/postgres-mcp
   docker compose pull postgres-mcp
   docker compose up -d
   docker compose ps
   docker compose logs --tail=100 postgres-mcp
   ```

2. Confirm the logs still show `RESTRICTED mode`, the Streamable HTTP listener,
   and the expected Host-header list, then repeat the MCP tool check above.

3. If verification fails, restore the previous image tag in `compose.yaml` and
   run `docker compose up -d`.

There is no volume or persistent state to back up.

## Password rotation

Rotation is coordinated with barkeep because the password lives in two places:

1. On the roadkill host, generate a new password into `.env` without printing
   it, then keep the file mode 600:

   ```bash
   cd /opt/homelab/hosts/roadkill/postgres-mcp
   umask 077
   printf 'AGENT_READER_PASSWORD=%s\n' "$(openssl rand -hex 24)" > .env
   chmod 600 .env
   ```

2. In the barkeep checkout, set the same value on the role with `\password`
   (read it from `.env` in your own terminal; do not paste it into chat or shell
   history):

   ```bash
   ./scripts/compose.sh exec db psql -U barkeep -d barkeep -c '\password agent_reader'
   ```

3. Recreate the container so its pool uses the new password, and verify again:

   ```bash
   cd /opt/homelab/hosts/roadkill/postgres-mcp
   docker compose up -d --force-recreate postgres-mcp
   docker compose logs --tail=50 postgres-mcp
   ```

Existing pooled connections can survive a role password change until the
container is restarted, so do not skip step 3. The password is visible to
anyone who can run `docker inspect` on the host, as with other stacks' `.env`
values; `.env` itself is gitignored and mode 600.
