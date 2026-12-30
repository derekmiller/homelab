# android-sms-gateway

The server half of SMS Gateway for Android: a REST API that sends and receives
SMS/MMS through the Android app running on a phone on this LAN. It is a Compose
stack of its own — the server, a background worker, and MariaDB — using the
external `edge` network and publishing no ports. Reachable at
`https://android-sms-gateway.roadkill.lan`.

The phone is configured **SSE-only**: it holds an open Server-Sent Events
stream to this server and registers no push token, so no message or metadata
goes to `api.sms-gate.app` or Google FCM. The tradeoff is that the phone must
be on the LAN or a VPN into it.

## First start

```bash
cd /opt/homelab/hosts/roadkill/android-sms-gateway
cp .env.example .env
# Edit .env: generate each value with `openssl rand -hex 32`:
#   ANDROID_SMS_GATEWAY_PRIVATE_TOKEN       new-device registration secret
#   ANDROID_SMS_GATEWAY_JWT_SECRET          signs API bearer tokens (>= 32 bytes)
#   ANDROID_SMS_GATEWAY_DB_PASSWORD         MariaDB app-user password
#   ANDROID_SMS_GATEWAY_DB_ROOT_PASSWORD    MariaDB root password
chmod 600 .env
docker compose up -d
docker compose ps
```

`.env` is gitignored and must never be committed. Without it Compose still
renders (so CI's `check.sh` works), but the database and private-mode
registration are unusable — generate the values before starting. Leaving
`ANDROID_SMS_GATEWAY_JWT_SECRET` empty disables JWT and allows Basic auth only.

State lives in the `android-sms-gateway-db` volume, declared with that exact
name rather than the project-prefixed default, so a project rename cannot
orphan it.

The record `android-sms-gateway.roadkill.lan` → `192.168.0.231` is tracked in
[`../../pihole/config/dns-hosts.txt`](../../pihole/config/dns-hosts.txt) and
applied by `hosts/pihole/install.sh`. After editing `../caddy/Caddyfile` in the
host directory, reload Caddy (it does not watch the file):

```bash
cd /opt/homelab/hosts/roadkill
docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile
```

## The phone: SSE only

The server supports two ways to notify the phone: push through FCM (directly,
or relayed by `api.sms-gate.app` in private mode) or a Server-Sent Events
stream. **This deployment is SSE-only.**

1. Install the secure (release) build of SMS Gateway for Android on the phone
   and install Caddy's root CA there (see the repository README) — the secure
   build allows cleartext only to loopback, so HTTPS to this host must verify.
2. In the app, set the server URL to
   `https://android-sms-gateway.roadkill.lan/mobile/v1` and the private token
   to `ANDROID_SMS_GATEWAY_PRIVATE_TOKEN` from `.env`.
3. Set the app's notification channel to **SSE only**, then start the gateway
   and register/sign in as a device. The app skips FCM registration, registers
   with no push token, and opens a foreground SSE connection.

With no push token on the device, the server sends events over that stream and
**never calls `GATEWAY__UPSTREAM_URL`**, so nothing goes to api.sms-gate.app or
Google FCM. Message content is pulled by the phone from this server, and
incoming SMS is uploaded here.

If you ever switch the phone back to FCM/AUTO, private mode starts relaying
push through `api.sms-gate.app` again — that is the default
`GATEWAY__UPSTREAM_URL`, not disabled in config.

### Caveats of SSE-only

- **The phone must be on the LAN or a VPN into it.** Off-network the stream
  drops; pending messages stay in MariaDB and are pulled when the phone
  reconnects or on its next periodic poll. Delivery is delayed, not lost.
- The app runs a persistent foreground service ("Listening to the server
  events") holding a wake lock, so it costs battery and shows a notification.
  Exempt it from Android battery optimization on aggressive OEM builds; a
  force-stop stops the connection until the app is reopened.
- Connections live in the server's memory, so run one server replica. Scaling
  out would need Redis-backed pub/sub.
- The phone must resolve `android-sms-gateway.roadkill.lan` through Pi-hole.

## Upgrading

The server migrates its MariaDB schema on start, and a MariaDB major bump can
migrate the datastore itself. Renovate PRs for
`ghcr.io/android-sms-gateway/server` and `mariadb` carry `needs-backup` and
`manual-upgrade`. Take a fresh backup first (install the unit from
[Backups](#backups) if needed):

```bash
sudo systemctl start android-sms-gateway-backup
systemctl status android-sms-gateway-backup --no-pager
```

Then merge the PR, pull, and deploy from the stack's own directory:

```bash
cd /opt/homelab
git pull
cd hosts/roadkill/android-sms-gateway
docker compose pull
docker compose up -d
docker compose ps
docker compose logs --tail=100 android-sms-gateway
```

For a MariaDB **major** upgrade, treat it as a dump and restore into a fresh
`android-sms-gateway-db` volume rather than an in-place bump; the verified
nightly dump is the recovery source after the old container is stopped.
`renovate.json` pins MariaDB updates to 11.8.x, and `MARIADB_AUTO_UPGRADE` is
left unset, so an accidental move to another major line refuses to start
instead of migrating the volume in place.

## Backups

`android-sms-gateway-backup.timer` runs a `mariadb-dump --single-transaction`
nightly at 04:00. It is online — nothing is stopped — then verifies the dump
has table definitions and the completion marker, and rotates archives older
than 14 days. Credentials come from the db container's environment, not the
host command line.

```bash
sudo cp /opt/homelab/hosts/roadkill/android-sms-gateway/android-sms-gateway-backup.service \
        /opt/homelab/hosts/roadkill/android-sms-gateway/android-sms-gateway-backup.timer \
        /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now android-sms-gateway-backup.timer
systemctl list-timers android-sms-gateway-backup.timer
sudo systemctl start android-sms-gateway-backup     # once, now
```

Run backups with `sudo systemctl start android-sms-gateway-backup`, or as root
with `sudo ./backup.sh`. Archives land in `/var/lib/android-sms-gateway-backup`,
root-owned and mode 0700: every message and phone number is in there. A failed
run never rotates away the last good copy.

To restore from the stack directory, pick the newest archive and feed it to
`mariadb` inside the db container:

```bash
cd /opt/homelab/hosts/roadkill/android-sms-gateway
archive="$(sudo find /var/lib/android-sms-gateway-backup -maxdepth 1 \
  -name 'android-sms-gateway-db-*.sql.gz' \
  -printf '%T@ %p\n' | sort -nr | head -n1 | cut -d' ' -f2-)"
echo "$archive"

sudo gzip -dc "$archive" | docker compose exec -T db sh -c \
  'exec mariadb --user=root --password="$MARIADB_ROOT_PASSWORD" "$MARIADB_DATABASE"'
```

`.env` is not in the dump; keep a copy of it off the host so a restore does not
lock the phone out.
