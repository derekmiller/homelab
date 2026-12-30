#!/usr/bin/env bash
# Validate every Compose file and every Caddyfile in this repo. Starts nothing,
# writes nothing, needs no network beyond pulling the images pinned here.
#
#   ./scripts/check.sh
#
# Per host directory:
#   0. A host is either a Compose host (has a top-level compose.yaml) or a
#      native host (no Docker; requires README.md and an executable install.sh,
#      and every *.sh in the directory must parse). The Compose checks below
#      apply only to Compose hosts.
#   1. Every compose*.yaml under it renders (docker compose config). App stacks
#      live in subdirectories of the host that runs them, so this is recursive.
#   2. Every compose file declares a top-level `name:` literally, and Compose
#      agrees with it. Compose derives a name from the directory when none is
#      given, which is why the file is read directly: the derived value would
#      make a missing pin invisible. The project name decides volume names, and
#      for the proxy that volume is the local CA — losing the explicit name
#      means a new CA and a new trust ceremony on every device.
#   3. No two projects in this repo claim the same name.
#   4. `caddy validate` accepts the host's Caddyfile, in the image the host
#      pins. A broken Caddyfile takes down every site on the host at once, so
#      this is the check worth having before `up -d`.
#   5. Every site in the Caddyfile is also a network alias on the caddy service,
#      so containers on `edge` reach the proxy instead of hanging on the host's
#      own LAN IP. That failure is silent at runtime, so it is checked here.
#   6. If a host has a monitoring/ stack, Prometheus config and rules,
#      Alertmanager config, and blackbox-exporter config are validated with the
#      pinned images, and the ntfy bridge and Grafana dashboards are parsed.
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
declare -A seen_names=()

json_field() {
  # json_field <python-expression over `d`> — read from stdin.
  python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"
}

for dir in hosts/*/; do
  dir=${dir%/}
  host=$(basename "$dir")

  caddyfile="$dir/caddy/Caddyfile"
  if [ -f "$dir/compose.yaml" ] && [ ! -f "$caddyfile" ]; then
    echo "FAIL $host: no caddy/Caddyfile"
    fail=1
  fi

  # Sorted so the output is stable across filesystems; nested stacks included.
  while IFS= read -r file; do
    if ! rendered=$(docker compose -f "$file" config --format json 2>&1); then
      echo "FAIL $file: does not render"
      echo "$rendered" | sed 's/^/    /'
      fail=1
      continue
    fi

    declared=$(sed -n "s/^name:[[:space:]]*//p" "$file" | head -n1 | sed "s/^[\"']//; s/[\"']\$//")
    effective=$(printf '%s' "$rendered" | json_field "d.get('name') or ''")

    if [ -z "$declared" ]; then
      echo "FAIL $file: no top-level 'name:' (Compose would derive '$effective' from the path)"
      fail=1
    elif [ "$declared" != "$effective" ]; then
      echo "FAIL $file: declared name '$declared' disagrees with '$effective'"
      fail=1
    elif [ -n "${seen_names[$declared]:-}" ]; then
      echo "FAIL $file: project name '$declared' already used by ${seen_names[$declared]}"
      fail=1
    else
      seen_names[$declared]=$file
    fi
  done < <(find "$dir" -name 'compose*.yaml' -type f | sort)

  if [ ! -f "$dir/compose.yaml" ]; then
    # Native host: no Docker. Documentation, an installer, and parseable
    # scripts are the contract; there is no Compose file or Caddyfile to fake.
    if [ ! -f "$dir/README.md" ]; then
      echo "FAIL $host: native host has no README.md"
      fail=1
    fi
    if [ ! -x "$dir/install.sh" ]; then
      echo "FAIL $host: native host has no executable install.sh"
      fail=1
    fi
    scripts_found=0
    while IFS= read -r script; do
      scripts_found=$((scripts_found + 1))
      if bash -n "$script"; then
        echo "ok   $host: ${script#"$dir"/} parses"
      else
        echo "FAIL $host: ${script#"$dir"/} has a syntax error"
        fail=1
      fi
    done < <(find "$dir" -name '*.sh' -type f | sort)
    if [ "$scripts_found" -eq 0 ]; then
      echo "FAIL $host: native host has no shell scripts to install"
      fail=1
    fi
  else
  # Validate the Caddyfile with the caddy image this host actually pins, so the
  # check cannot pass on a version the host does not run.
  caddy_image=$(printf '%s' "$(docker compose -f "$dir/compose.yaml" config --format json)" \
    | json_field "next(s['image'] for s in d['services'].values() if 'caddy' in s.get('image',''))" 2>/dev/null || true)
  if [ -z "$caddy_image" ]; then
    echo "FAIL $host: no service using a caddy image in compose.yaml"
    fail=1
  elif docker run --rm -v "$PWD/$caddyfile:/etc/caddy/Caddyfile:ro" "$caddy_image" \
      caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1; then
    echo "ok   $host: Caddyfile valid ($caddy_image)"
  else
    echo "FAIL $host: Caddyfile rejected by $caddy_image"
    docker run --rm -v "$PWD/$caddyfile:/etc/caddy/Caddyfile:ro" "$caddy_image" \
      caddy validate --config /etc/caddy/Caddyfile || true
    fail=1
  fi

  # Every site name is also a Caddy network alias, so a container on `edge`
  # reaches the proxy container instead of the host's own LAN IP — where the
  # hairpin is dropped and the request hangs rather than being refused. A
  # missing alias fails silently at runtime, which is what makes it worth a
  # static check: the Caddyfile and the alias list have to move together.
  aliases=$(docker compose -f "$dir/compose.yaml" config --format json \
    | python3 -c "
import json, sys
d = json.load(sys.stdin)
n = d['services']['caddy'].get('networks') or {}
print('\n'.join((n.get('edge') or {}).get('aliases') or []))
" 2>/dev/null || true)
  for site in $(awk '/^[a-z0-9][a-z0-9.-]*[ \t]*\{/ { print $1 }' "$caddyfile" | sort -u); do
    if ! grep -qxF "$site" <<<"$aliases"; then
      echo "FAIL $host: site '$site' has no network alias on caddy in compose.yaml"
      fail=1
    fi
  done
  fi

  # The monitoring stack's configs are validated with the exact images its
  # compose file pins. A Prometheus rule or Alertmanager config that the
  # running version rejects fails silently at runtime — alerts simply stop
  # firing — so this is worth catching before `up -d`.
  mon="$dir/monitoring"
  if [ -f "$mon/compose.yaml" ]; then
    mon_image() {
      docker compose -f "$mon/compose.yaml" config --format json \
        | json_field "next(s['image'] for s in d['services'].values() if s.get('image','').startswith('$1'))"
    }

    prom_image=$(mon_image "prom/prometheus" 2>/dev/null || true)
    if [ -z "$prom_image" ]; then
      echo "FAIL $host: monitoring/compose.yaml has no prom/prometheus image"
      fail=1
    elif docker run --rm --entrypoint promtool \
        -v "$PWD/$mon/prometheus:/etc/prometheus:ro" "$prom_image" \
        check config /etc/prometheus/prometheus.yml >/dev/null 2>&1; then
      echo "ok   $host: Prometheus config and rules valid ($prom_image)"
    else
      echo "FAIL $host: Prometheus config or rules rejected by $prom_image"
      docker run --rm --entrypoint promtool \
        -v "$PWD/$mon/prometheus:/etc/prometheus:ro" "$prom_image" \
        check config /etc/prometheus/prometheus.yml || true
      fail=1
    fi

    am_image=$(mon_image "prom/alertmanager" 2>/dev/null || true)
    if [ -z "$am_image" ]; then
      echo "FAIL $host: monitoring/compose.yaml has no prom/alertmanager image"
      fail=1
    elif docker run --rm --entrypoint amtool \
        -v "$PWD/$mon/alertmanager/alertmanager.yml:/etc/alertmanager/alertmanager.yml:ro" \
        "$am_image" check-config /etc/alertmanager/alertmanager.yml >/dev/null 2>&1; then
      echo "ok   $host: Alertmanager config valid ($am_image)"
    else
      echo "FAIL $host: Alertmanager config rejected by $am_image"
      docker run --rm --entrypoint amtool \
        -v "$PWD/$mon/alertmanager/alertmanager.yml:/etc/alertmanager/alertmanager.yml:ro" \
        "$am_image" check-config /etc/alertmanager/alertmanager.yml || true
      fail=1
    fi

    bb_image=$(mon_image "prom/blackbox-exporter" 2>/dev/null || true)
    if [ -z "$bb_image" ]; then
      echo "FAIL $host: monitoring/compose.yaml has no prom/blackbox-exporter image"
      fail=1
    elif docker run --rm \
        -v "$PWD/$mon/blackbox/blackbox.yml:/etc/blackbox_exporter/config.yml:ro" \
        "$bb_image" --config.file=/etc/blackbox_exporter/config.yml --config.check >/dev/null 2>&1; then
      echo "ok   $host: blackbox-exporter config valid ($bb_image)"
    else
      echo "FAIL $host: blackbox-exporter config rejected by $bb_image"
      docker run --rm \
        -v "$PWD/$mon/blackbox/blackbox.yml:/etc/blackbox_exporter/config.yml:ro" \
        "$bb_image" --config.file=/etc/blackbox_exporter/config.yml --config.check || true
      fail=1
    fi

    if python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' \
        "$mon/ntfy-bridge/server.py"; then
      echo "ok   $host: ntfy bridge script parses"
    else
      echo "FAIL $host: ntfy bridge script has a syntax error"
      fail=1
    fi

    for dashboard in "$mon"/grafana/dashboards/*.json; do
      [ -f "$dashboard" ] || continue
      if python3 -c 'import json, sys; json.load(open(sys.argv[1]))' "$dashboard"; then
        echo "ok   $host: $(basename "$dashboard") is valid JSON"
      else
        echo "FAIL $host: $(basename "$dashboard") is not valid JSON"
        fail=1
      fi
    done
  fi
done

if [ "$fail" -ne 0 ]; then
  echo
  echo "check failed"
  exit 1
fi
echo
echo "check passed"
