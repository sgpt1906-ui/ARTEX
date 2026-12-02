#!/usr/bin/env bash
# ARTEX deploy step 5/6 — put the console behind HTTPS.
#
# Route is chosen from what is configured, in this order:
#   tunnel   CLOUDFLARE_TUNNEL_TOKEN: Cloudflare named tunnel (needs a domain on
#            Cloudflare DNS; stable hostname; no inbound port).
#   caddy    DUCKDNS_TOKEN: DuckDNS name + Caddy with the ACME DNS-01 challenge
#            (no domain, no Cloudflare account, no inbound port).
#   cert     TLS_CERT_B64/TLS_KEY_B64: a certificate you already own.
#
# Authentication stays on for every route. None of these options disables
# ARTEX's login; Cloudflare Access is recommended on top of the tunnel route.
#
# Required env: TARGET_HOST, TARGET_USER, SSH_KEY_FILE, ARTEX_DOMAIN
set -Eeuo pipefail
STEP_NAME=expose
cd "$(dirname "$0")/.."
. deploy/lib/common.sh
need_env TARGET_HOST TARGET_USER SSH_KEY_FILE ARTEX_DOMAIN
ARTEX_ROOT="${ARTEX_ROOT:-/srv/artex}"
C="docker compose -f upstream/docker-compose.yml -f compose.prod.yml --env-file .env"

if [ -n "${CLOUDFLARE_TUNNEL_TOKEN:-}" ]; then
  log "route: Cloudflare named tunnel for $ARTEX_DOMAIN"
  remote_root <<EOF
set -Eeuo pipefail
cd $ARTEX_ROOT/deploy
cat > compose.tunnel.yml <<'YAML'
services:
  caddy:
    profiles: ["caddy-route"]
  artex:
    ports: !reset []
  cloudflared:
    image: \${CLOUDFLARED_IMAGE:?pin CLOUDFLARED_IMAGE in .env}
    restart: unless-stopped
    network_mode: service:artex
    command: ["tunnel", "--no-autoupdate", "--protocol", "http2", "run", "--token-file", "/run/secrets/tunnel-token"]
    volumes:
      - ./secrets:/run/secrets:ro
    depends_on:
      artex:
        condition: service_started
YAML
[ -s secrets/tunnel-token ] || { echo "secrets/tunnel-token missing (step 3 writes it)" >&2; exit 1; }
$C -f compose.tunnel.yml up -d artex cloudflared
sleep 8
echo '--- cloudflared log ---'
docker logs --tail=30 "\$($C -f compose.tunnel.yml ps -q cloudflared)" 2>&1 | sed 's/\(token[= ][^ ]*\)/[redacted]/g'
EOF
  cat <<EOF

  Next, in the Cloudflare dashboard (one-time, your account):
    1. Zero Trust -> Networks -> Tunnels: the tunnel should show CONNECTED.
    2. Public Hostname: ${ARTEX_DOMAIN} -> http://artex:8787
       (or http://localhost:8787: the tunnel shares the panel's network namespace)
    3. Zero Trust -> Access -> Applications -> Self-hosted: add ${ARTEX_DOMAIN},
       policy = email OTP for your address. Access is a second lock in front of
       ARTEX's own login; it is not a replacement for it.
    4. SSL/TLS mode must be Full (strict); WebSockets are enabled by default.
EOF

elif [ -n "${DUCKDNS_TOKEN:-}" ]; then
  log "route: Caddy + Let's Encrypt DNS-01 (DuckDNS) for $ARTEX_DOMAIN"
  [ -n "${ACME_EMAIL:-}" ] || die "ACME_EMAIL is required so expiry warnings reach you" 2
  log "rendering Caddyfile on the host (tokens stay on the host)"
  remote_root <<EOF
set -Eeuo pipefail
cd $ARTEX_ROOT/deploy
umask 077
printf '%s' "$DUCKDNS_TOKEN" > secrets/duckdns.token && chmod 600 secrets/duckdns.token
domain="$ARTEX_DOMAIN" email="$ACME_EMAIL" \
  sed -e "s|__ARTEX_DOMAIN__|\$domain|g" -e "s|__ACME_EMAIL__|\$email|g" \
  caddy/Caddyfile.tmpl > caddy/Caddyfile
chmod 644 caddy/Caddyfile
echo "domain resolves to: \$(getent hosts \$domain | awk '{print \$1}' | paste -sd, - || echo 'nothing yet')"
echo "host public ip:     \$(curl -fsS --max-time 8 https://api.ipify.org 2>/dev/null || echo unknown)"
$C build caddy
$C up -d caddy
sleep 10
echo '--- caddy log (certificate issuance) ---'
$C logs --tail=40 caddy
EOF

elif [ -n "${TLS_CERT_B64:-}" ]; then
  log "route: Caddy with a supplied certificate"
  # A supplied certificate uses the same Caddyfile with the tls block swapped.
  remote_root <<EOF
set -Eeuo pipefail
cd $ARTEX_ROOT/deploy
domain="$ARTEX_DOMAIN" email="$ACME_EMAIL" \
  sed -e "s|__ARTEX_DOMAIN__|\$domain|g" -e "s|__ACME_EMAIL__|\$email|g" \
  caddy/Caddyfile.tmpl \
  | sed 's|^\ttls {|\ttls /secrets/tls.crt /secrets/tls.key {|; /dns duckdns/d' \
  > caddy/Caddyfile
$C build caddy
$C up -d caddy
sleep 5
$C logs --tail=30 caddy
EOF

else
  die "no HTTPS route configured: set DUCKDNS_TOKEN (+ ACME_EMAIL), CLOUDFLARE_TUNNEL_TOKEN, or TLS_CERT_B64/TLS_KEY_B64" 2
fi

log "step 5 OK: HTTPS front configured; step 6 verifies it from outside"
