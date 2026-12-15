# roadkill

The always-on Linux box on the LAN: 192.168.0.231, Ubuntu 26.04. It runs the
reverse proxy for every service on the LAN, plus the applications in this
directory. Containers deployed from *other* repositories — barkeep's Metabase —
join the same `edge` network and are reached by name; they are not configured
here.

## What runs here

| Compose project | File              | Address                             |
| --------------- | ----------------- | ----------------------------------- |
| `edge`          | `compose.yaml`    | 80, 443 (and 443/udp for HTTP/3)    |
| `tinfoil`       | `compose.tinfoil.yaml` | 127.0.0.1:3301 only            |
| `openwebui`     | `openwebui/compose.yaml` | `openwebui:8080` over `edge`  |
| `kokoro`        | `kokoro/compose.yaml` | `kokoro:8880` over `edge`       |

## Names and TLS

Every site name is an A record in Pi-hole's *Local DNS Records*, all pointing at
192.168.0.231. Caddy uses `tls internal`, so each client needs Caddy's root
certificate installed once — see the repository README. Without that step names
resolve and browsers still warn.

Current sites:

- `barkeep.roadkill.lan` → `metabase:3000`, from the barkeep pipeline.
- `openwebui.roadkill.lan` → `openwebui:8080`, the stack in `openwebui/`.
- `roadkill.lan` → redirect to `barkeep.roadkill.lan`.

To add a service: attach its container to the `edge` network (an external
network in its own Compose file), add a site block to `Caddyfile`, **add the
same name to Caddy's `aliases:` in `compose.yaml`** (see below), then reload:

```bash
docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile
```

The image runs `caddy run` **without `--watch`**, so editing the Caddyfile
changes nothing until that command runs — `docker compose up -d` will not
recreate a container because a bind-mounted file changed. `reload` is graceful
and drops no connections; `restart` does.

Reload needs the admin endpoint, which the global block binds to
`127.0.0.1:2019` inside the container. That is deliberate and safe: it is not
published, and binding loopback keeps it off the container's own interfaces. If
someone sets `admin off`, reload fails with `dial tcp [::1]:2019: connect:
connection refused` and the only way in is `docker compose restart caddy` —
which is also what you need **once** after changing the `admin` line itself,
because the old config has to be replaced before the new API exists.

An application stack this host runs lives in a subdirectory (`hosts/roadkill/`
`<app>/`), with its own `name:` and its own Compose project. An application owned
by another repository — barkeep — is cloned and run from its own checkout, and
this directory only needs the name it answers on.

### Containers calling a `.lan` name

Two things break here, in order, and neither one looks like a network fault.

**1. The name resolves to the host, and the host is not reachable from inside.**
Pi-hole points every site name at 192.168.0.231, so a container that calls
`https://barkeep.roadkill.lan/api/health` sends the packet to its own host's
published port. Docker DNATs that correctly for traffic arriving from the LAN;
the hairpin from the bridge is dropped, so the request **hangs** until it times
out instead of being refused. The browser on the same machine works, which makes
it look like the container is broken.

Caddy therefore carries every site name as a network alias:

```yaml
    networks:
      edge:
        aliases:
          - barkeep.roadkill.lan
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
```

Run `../../scripts/check.sh` first; CI runs the same script on every push.

## The one irreversible mistake

`docker compose down -v` deletes `edge_caddy_data`. That volume holds Caddy's
local CA — the root certificate every device on this LAN has trusted — so the
next start generates a new one and every browser shows
`ERR_CERT_AUTHORITY_INVALID` until the new root is installed everywhere.

`docker compose down` without `-v` is fine. `up -d` is fine.

## Metabase AI

Metabase reaches the Tinfoil proxy at `http://tinfoil:3301/v1` because both join
`edge`. Because the address is private, Metabase requires
`MB_LLM_ALLOWED_NETWORKS` to include it — set in the barkeep repository's
`.env`, not here, since that is where Metabase is configured.

Metabase also ships an MCP server at `/api/metabase-mcp`, which is how Open WebUI
queries the analytics views from a chat. It authenticates with OAuth 2.1 only —
no API key — and builds its discovery URLs from the request's own origin, so the
client must use the public name, not `metabase:3000`:

```
https://barkeep.roadkill.lan/api/metabase-mcp
```

That is why the name has to work from inside a container (`edge` alias and the
CA bundle, both above) rather than in the browser alone.

## Open WebUI

`openwebui/` is the chat front-end. It needs no GPU, so it runs here while
Ollama stays on the PC, where the GPU is. That split is the stack's one runtime
dependency this host does not own: if the PC is asleep, chat stops. The
upstream is `http://pc.lan:11434`, set in `openwebui/compose.yaml`.

```bash
cd /opt/homelab/hosts/roadkill/pki && ./make-bundle.sh   # once, and after a CA change
cd /opt/homelab/hosts/roadkill/openwebui
docker compose up -d
docker compose ps
```

It publishes no port. Caddy reaches it as `openwebui:8080` over `edge`.

State lives in the `open-webui` volume, declared with that exact name rather
than the project-prefixed default, so a project rename cannot orphan it.

`pki/bundle.pem` is mounted read-only and named by `AIOHTTP_CLIENT_SSL_CERT_FILE`,
with the conventional `SSL_CERT_FILE` and `REQUESTS_CA_BUNDLE` pointing at the
same file for the libraries that read those instead. Without one of them the
container has no reason to trust Caddy's root: the MCP client's default context
falls back to the system OpenSSL paths, which hold only public roots, and the
handshake fails with `unable to get local issuer certificate`. Docker creates a
**directory** at a missing bind source, so if the connector reports a TLS error
the first thing to check is that the bundle was generated.

The `WEBUI_AUTH` value here is `"False"`, left over from the migration off the
PC — so auth is **off**, whatever the comment above it said when this file was
written. Turn it on: the first account created at the sign-in page becomes the
admin, and the Metabase MCP connector stores its OAuth token per Open WebUI
user, so a real one is not optional. Chats made while auth was off belong to the
built-in anonymous user, so they may not appear under that account — the rows are
still in `webui.db`, and reassigning them is a deliberate SQL change against a
verified backup, not a default.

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

## Kokoro

`kokoro/` is text-to-speech: an OpenAI-compatible wrapper around the Kokoro-82M
model, for the chat front-end above. It runs on this host for the same reason
Open WebUI does — it needs no GPU, so the GPU stays on the PC with Ollama.

```bash
cd /opt/homelab/hosts/roadkill/kokoro
docker compose up -d
docker compose ps
```

It publishes no port. Open WebUI calls it from its own backend over `edge`, so
the Compose service name is the address, and there is nothing for Caddy to
route: no site block, no alias on `caddy` in `compose.yaml`, no Pi-hole record.
That is deliberate rather than unfinished — the wrapper authenticates nobody, so
a site block would put an open synthesis endpoint on the LAN. Nothing needs a
reload, because no Caddyfile changed.

Prove it from the network Open WebUI actually uses, not from the host:

```bash
docker run --rm --network edge curlimages/curl -sS http://kokoro:8880/health

docker run --rm --network edge curlimages/curl -sS \
  -o /dev/null -w '%{http_code} %{size_download}\n' \
  -X POST http://kokoro:8880/v1/audio/speech \
  -H 'Content-Type: application/json' \
  -d '{"model":"kokoro","voice":"af_heart","input":"roadkill is up.","response_format":"mp3"}'
```

Expect `200` and a few tens of kilobytes. The first request of a session loads
the model and is the slow one; after that it renders faster than it plays on this
class of CPU. The image is large — PyTorch plus the weights, baked in, so there
is no download at boot — and the first `up -d` pulls for a while.

Container logs are capped by the host's `local` driver, so a stack that misbehaves
cannot fill the disk; `docker compose logs -f` is still where a failed pull or a
model error shows up.

### Pointing Open WebUI at it

Settings → Admin → Audio:

| Field | Value |
|---|---|
| Text-to-Speech Engine | `OpenAI` |
| API Base URL | `http://kokoro:8880/v1` |
| API Key | `not-needed` |
| TTS Model | `kokoro` |
| TTS Voice | `af_heart` |

Voices are Kokoro names (`af_heart`, `af_bella`, `bm_george`, …) or the OpenAI
names the wrapper maps (`alloy`, `echo`, `nova`, `shimmer`, …). Save, and the
read-aloud control appears on messages.

These settings live in `webui.db`, not in `openwebui/compose.yaml`: environment
variables seed a fresh database and an admin's saved value wins afterwards. That
is why the change belongs in the UI, and why `openwebui-backup.timer` is what
makes it recoverable.

The container holds no state. `docker compose down` and `up -d` are free; the
only thing lost with the container is a voicepack saved through the tuner, which
is off by default anyway.
