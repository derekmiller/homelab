# Caddy internal root CA

Two files are **generated here, not committed**:

| File             | What it is                                                     | Used by |
| ---------------- | -------------------------------------------------------------- | ------- |
| `caddy-root.crt` | the public root certificate of the Caddy that serves `edge`     | device trust stores (phone, Mac) |
| `bundle.pem`     | that root **plus** the public roots from the Open WebUI image   | Open WebUI (`AIOHTTP_CLIENT_SSL_CERT_FILE`), n8n and Hermes Agent (`NODE_EXTRA_CA_CERTS`, `SSL_CERT_FILE`, etc.) |

```bash
./make-bundle.sh
```

The script reads the root out of the running Caddy container, so it never has
to guess at the data volume's host path, and it asks the pinned Open WebUI
image where its `certifi` bundle lives instead of hardcoding a path that moves
with the Python version. It prints the root's subject, expiry, and SHA-256 —
that fingerprint is what a device's trust store is compared against.

Re-run it after an Open WebUI image bump (Renovate opens one whenever a release
lands): the public half of the bundle is copied out of that image, so a stale
copy only means older public roots — harmless until some service starts using a
CA the old bundle predates.

Both are `.gitignore`'d. Neither is a secret (the matching private key,
`…/pki/authorities/local/root.key` inside Caddy's data directory, must never be
committed — `.gitignore` covers `*.key`), but they describe one CA on one host.
A commit would go stale the moment the volume is rebuilt, and trusting a stale
copy is worse than not having one.

## Why containers need the bundle

Caddy issues with `tls internal`, so no public store trusts `*.roadkill.lan`.
A browser gets the root installed once; a container does not. Anything inside a
container that calls a `.lan` name — Open WebUI's Metabase MCP connector is the
first — fails with `unable to get local issuer certificate`.

Pointing Open WebUI's CA variable at `caddy-root.crt` **alone** would fix that
and break everything else: those variables replace the trust store rather than
adding to it, so every public HTTPS call (model providers included) would start
failing. That is what `bundle.pem` is for.

## If Caddy's data volume is recreated

`docker compose down -v` deletes `edge_caddy_data`. The CA is regenerated, every
leaf certificate becomes untrusted, and both files here are stale:

```bash
./make-bundle.sh
cd .. && docker compose up -d caddy
cd openwebui && docker compose up -d
cd ../n8n && docker compose up -d
cd ../hermes && docker compose up -d
```

Then reinstall `caddy-root.crt` on each device — every browser will show
`ERR_CERT_AUTHORITY_INVALID` until you do.
