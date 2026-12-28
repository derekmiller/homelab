# postgres-mcp

Postgres MCP Pro serves barkeep's analytics views over the Model Context
Protocol to Open WebUI and to agents running **on the roadkill host**. It
replaces the Metabase MCP for clients that need read-only SQL and `EXPLAIN`
without OAuth. It publishes no LAN port and has no Caddy site.

## Security model

Treat the Postgres role as the boundary, not the MCP server:

- Postgres MCP Pro's Streamable HTTP transport has **no authentication**, and
  `--access-mode=restricted` only makes transactions read-only and caps
  execution time. It does not scope schemas.
- The database login is `agent_reader`, a member of `analytics_reader` (the
  `analytics` schema only, no `core`) and never the `barkeep` owner. Do not
  reuse `metabase_reader` or `n8n_reader`.
- The container is **not** attached to `edge`, has no Caddy site, and publishes
  `127.0.0.1:8765` on host loopback only. Nothing is reachable from the LAN.
- Containerized clients reach it over the private external network
  `barkeep-mcp`, which currently contains only this service and Open WebUI.
  The server listens on port 8000 inside the container, and
  `--allowed-hosts=postgres-mcp` accepts the service-name `Host` header used on
  that network.
- The container **must also stay on `barkeep_data`** to reach `db`. Any
  container on `barkeep_data` or `barkeep-mcp` can therefore resolve
  `postgres-mcp` and call port 8000. `--allowed-hosts` only checks the `Host`
  header (DNS-rebinding protection) and can be forged; it is not
  authentication. The read-only `agent_reader` role is what limits what any
  caller can do.
- Every client shares that one role, restricted mode, and tool set. There is no
  per-client identity, audit, or rate limiting. To give a future client
  different access, run a second instance with its own role rather than
  sharing this one.
- Do not add this stack to `edge`, Caddy, or a LAN port publish.

## Prerequisites

Barkeep must already have:

- the external `barkeep_data` network with its Postgres reachable as `db` on
  port `5432`, database `barkeep`;
- barkeep migration **`011_agent_reader.sql`** (barkeep PR #23) merged and
  applied, creating the login role `agent_reader` as a member of
  `analytics_reader` with no privileges on `core`.

This stack cannot be started before that migration is applied. Do not create or
alter roles outside the barkeep migrations. From the barkeep checkout on
roadkill, confirm the role exists before starting:

```bash
./scripts/compose.sh exec db psql -U barkeep -d barkeep -tAc \
  "SELECT pg_has_role('agent_reader', 'analytics_reader', 'MEMBER')"
```

That prints `t` when the role exists and is a member of `analytics_reader`;
anything else means stop and report that barkeep needs the migration.

The host also needs the private network shared with Open WebUI, created once:

```bash
docker network create barkeep-mcp
```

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
roadkill. `\password` prompts twice without echoing. When prompted, read
`AGENT_READER_PASSWORD` from `.env` in your own terminal and enter it at the
prompt; it is not echoed, and should not be pasted into chat or shell history.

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
- `Accepting Host headers:` including `127.0.0.1:*`, `localhost:*`, and
  `postgres-mcp`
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

## Open WebUI

Open WebUI joins `barkeep-mcp` in `../openwebui/compose.yaml`. Recreate it after
the network or that Compose file changes:

```bash
cd /opt/homelab/hosts/roadkill/openwebui
docker compose up -d
docker compose exec openwebui getent hosts postgres-mcp
```

The last command should print the Postgres MCP container's address on
`barkeep-mcp`. Then, as an Open WebUI administrator, add the connector under
**Settings → Integrations → Tools → Connectors**:

| Field | Value |
| ----- | ----- |
| Type | MCP (Streamable HTTP) |
| URL | `http://postgres-mcp:8000/mcp` |
| Auth | None |
| Access | only the users or groups that should query barkeep |
| Function Name Filter List (optional) | `execute_sql, explain_query` |

Click **Verify Connection**, save, then enable the tool in a chat and run a
read-only query. The connector lives in Open WebUI's database, not in this
repo. Anyone granted Access can use `agent_reader`'s read-only analytics
access, so keep Access restricted.

## Client connection

Two addresses reach the same server, depending on where the client runs:

| Client | URL | How it connects |
| ------ | --- | --------------- |
| Open WebUI (container) | `http://postgres-mcp:8000/mcp` | over `barkeep-mcp` |
| Agent on roadkill host | `http://127.0.0.1:8765/mcp` | published loopback port |
| Client on another machine | `http://127.0.0.1:8765/mcp` | SSH tunnel to roadkill |

All use Streamable HTTP, not SSE. The host endpoint must use the literal
`127.0.0.1`, not `localhost`: `localhost` may resolve to `::1`, where nothing
is published. Neither endpoint has TLS; Open WebUI's connection stays on the
private Docker network, and the loopback endpoint is host-local.

Generic MCP client configuration for a host or tunneled client (some clients
spell the transport field differently):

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

### Adding another containerized client

Attach the client container to the same external `barkeep-mcp` network and use
`http://postgres-mcp:8000/mcp` with no auth. No server change is needed:
`--allowed-hosts=postgres-mcp` already accepts that name, and the network is
flat, so clients on it can reach each other as well. The new client gets the
same `agent_reader` access and tools as Open WebUI; if it needs different
permissions or a separate boundary, run a second Postgres MCP Pro instance
with its own role instead. Keep the network off `edge` and out of Caddy unless
an authenticating layer is added in front. Do not attach the server to `edge`
or publish it on the LAN.

A client on another machine (such as the PC) can use an SSH tunnel to roadkill
and then the same loopback URL locally:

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
