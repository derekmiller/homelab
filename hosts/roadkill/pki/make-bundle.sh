#!/usr/bin/env bash
# Generate pki/caddy-root.crt and pki/bundle.pem.
#
#   ./make-bundle.sh
#
# Both files are public certificates, and both are .gitignore'd anyway: they
# describe one CA on one host, and a commit would go stale the moment Caddy's
# data volume is rebuilt. Generating them is two commands, so a fresh clone
# runs this instead of inheriting a copy.
#
#   caddy-root.crt  the root CA of the Caddy that serves the `edge` stack, for
#                   installing in device trust stores.
#   bundle.pem      the public roots that ship in the Open WebUI image, plus
#                   caddy-root.crt. Mounted into Open WebUI as
#                   AIOHTTP_CLIENT_SSL_CERT_FILE, so the container can call
#                   `https://*.roadkill.lan` without dropping public trust.
#
# Requires the `edge` Caddy to be running (it reads the root out of the live
# container, so there is no guessing at the data volume's host path).
set -euo pipefail
cd "$(dirname "$0")"

host_dir=$(cd .. && pwd)

image=$(docker compose -f "$host_dir/openwebui/compose.yaml" config --format json \
  | python3 -c 'import json, sys; print(json.load(sys.stdin)["services"]["openwebui"]["image"])')

# Where certifi lives inside that image. Asking the image beats pinning the
# path here: it moves with the Python version on every base-image bump, and a
# wrong path produces a bundle with no public roots in it.
certifi=$(docker run --rm --entrypoint python "$image" \
  -c 'import certifi; print(certifi.where())')

echo "image:   $image"
echo "certifi: $certifi"

# Read the root through the container rather than `docker cp`: the copy comes
# out root-owned and mode 0400, which then needs sudo to read or diff.
if ! docker compose -f "$host_dir/compose.yaml" exec -T caddy \
    cat /data/caddy/pki/authorities/local/root.crt > caddy-root.crt; then
  echo "FAIL: could not read the root CA — is the edge Caddy running?" >&2
  echo "      cd $host_dir && docker compose up -d caddy" >&2
  exit 1
fi

docker run --rm --entrypoint cat "$image" "$certifi" > public.pem
cat public.pem caddy-root.crt > bundle.pem
rm -f public.pem
chmod 644 caddy-root.crt bundle.pem

roots=$(grep -c 'BEGIN CERTIFICATE' bundle.pem)
if [ "$roots" -lt 100 ]; then
  echo "FAIL: bundle.pem holds $roots certificates; the public roots are missing" >&2
  exit 1
fi

echo
echo "caddy-root.crt"
openssl x509 -in caddy-root.crt -noout -subject -enddate
echo "SHA-256: $(openssl x509 -in caddy-root.crt -noout -fingerprint -sha256 | cut -d= -f2)"
echo
echo "bundle.pem: $roots certificates"
