#!/usr/bin/env python3
"""Receive Alertmanager webhook POSTs and publish them to ntfy.

Alertmanager's generic webhook body is its own JSON schema; posting that
verbatim to ntfy would show a JSON blob on the phone. This bridge formats the
payload from the alert's labels and annotations and publishes title/message
with a priority and tags derived from severity and status.

Configuration (environment):
  NTFY_URL    ntfy server root, e.g. https://ntfy.sh or a self-hosted URL
  NTFY_TOPIC  topic name; on public ntfy.sh this is the secret protecting alerts
  NTFY_TOKEN  optional access token, sent as Authorization: Bearer
  LISTEN_ADDR listen address (default 0.0.0.0)
  LISTEN_PORT listen port (default 8080)
"""

import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

NTFY_URL = os.environ.get("NTFY_URL", "https://ntfy.sh").rstrip("/")
NTFY_TOPIC = os.environ.get("NTFY_TOPIC", "").strip()
NTFY_TOKEN = os.environ.get("NTFY_TOKEN", "").strip()
LISTEN_ADDR = os.environ.get("LISTEN_ADDR", "0.0.0.0")
LISTEN_PORT = int(os.environ.get("LISTEN_PORT", "8080"))

MAX_BODY = 1_000_000


def log(message):
    print(message, file=sys.stderr, flush=True)


def severity_of(payload):
    labels = payload.get("commonLabels") or {}
    severity = labels.get("severity")
    if severity:
        return severity
    for alert in payload.get("alerts") or []:
        severity = (alert.get("labels") or {}).get("severity")
        if severity:
            return severity
    return "warning"


def build_notification(payload):
    """Return (title, message, priority, tags) for one webhook payload."""
    status = payload.get("status", "firing")
    alerts = payload.get("alerts") or []
    common_labels = payload.get("commonLabels") or {}
    alertname = common_labels.get("alertname") or "Alert"
    severity = severity_of(payload)

    if status == "resolved":
        prefix, priority, tags = "RESOLVED", 2, "white_check_mark"
    elif severity == "critical":
        prefix, priority, tags = "FIRING", 5, "rotating_light"
    else:
        prefix, priority, tags = "FIRING", 3, "warning"

    title = f"[{prefix}] {alertname} ({severity})"
    # HTTP header values cannot carry newlines or non-Latin-1 text.
    title = " ".join(title.encode("ascii", "replace").decode().split())

    lines = []
    for alert in alerts:
        labels = alert.get("labels") or {}
        annotations = alert.get("annotations") or {}
        alert_status = alert.get("status", status)
        name = annotations.get("summary") or labels.get("alertname") or "Alert"
        lines.append(f"{alert_status.upper()}: {name}")
        if annotations.get("description"):
            lines.append(annotations["description"])
        for key in ("instance", "mountpoint", "job"):
            value = labels.get(key)
            if value and value not in name:
                lines.append(f"{key}: {value}")
        if alert.get("startsAt"):
            lines.append(f"started: {alert['startsAt']}")
        lines.append("")

    message = "\n".join(lines).strip() or alertname
    return title, message, priority, tags


def publish(title, message, priority, tags):
    if not NTFY_TOPIC:
        raise RuntimeError("NTFY_TOPIC is not set")
    url = f"{NTFY_URL}/{urllib.parse.quote(NTFY_TOPIC, safe='')}"
    headers = {
        "Title": title,
        "Priority": str(priority),
        "Tags": tags,
    }
    if NTFY_TOKEN:
        headers["Authorization"] = f"Bearer {NTFY_TOKEN}"
    request = urllib.request.Request(
        url,
        data=message.encode("utf-8"),
        headers=headers,
        method="POST",
    )
    with urllib.request.urlopen(request, timeout=10) as response:
        if not 200 <= response.status < 300:
            raise RuntimeError(f"ntfy returned HTTP {response.status}")


class Handler(BaseHTTPRequestHandler):
    server_version = "ntfy-bridge/1"

    def _respond(self, code, text):
        body = text.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/healthz":
            self._respond(200, "ok\n")
        else:
            self._respond(404, "not found\n")

    def do_POST(self):
        if self.path != "/alert":
            self._respond(404, "not found\n")
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            self._respond(400, "bad Content-Length\n")
            return
        if length <= 0 or length > MAX_BODY:
            self._respond(400, "bad body size\n")
            return
        try:
            payload = json.loads(self.rfile.read(length))
        except (json.JSONDecodeError, UnicodeDecodeError):
            self._respond(400, "invalid JSON\n")
            return
        if not isinstance(payload, dict):
            self._respond(400, "expected a JSON object\n")
            return
        try:
            title, message, priority, tags = build_notification(payload)
            publish(title, message, priority, tags)
        except Exception as exc:  # Report 5xx so Alertmanager retries.
            log(f"publish failed: {exc}")
            self._respond(502, "publish failed\n")
            return
        log(f"published: {title}")
        self._respond(200, "ok\n")

    def log_message(self, fmt, *args):
        # Access logs go to stderr with the rest of the container logs.
        log(f"{self.address_string()} {fmt % args}")


def main():
    server = ThreadingHTTPServer((LISTEN_ADDR, LISTEN_PORT), Handler)
    log(f"ntfy-bridge listening on {LISTEN_ADDR}:{LISTEN_PORT}, publishing to {NTFY_URL}/{NTFY_TOPIC or '<unset>'}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
