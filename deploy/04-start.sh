#!/usr/bin/env bash
# ARTEX deploy step 4/6 — start the stack and claim the instance.
#
# Order: postgres -> artex-runner (must be healthy, or the panel refuses tasks)
# -> artex -> caddy. Then the first-run claim is done over loopback INSIDE the
# container, using the setup token from the container's own log and the password
# from the host-only file. Neither value crosses the SSH connection or appears in
# the Actions log.
#
# Required env: TARGET_HOST, TARGET_USER, SSH_KEY_FILE
set -Eeuo pipefail
STEP_NAME=start
cd "$(dirname "$0")/.."
. deploy/lib/common.sh
need_env TARGET_HOST TARGET_USER SSH_KEY_FILE
ARTEX_ROOT="${ARTEX_ROOT:-/srv/artex}"

log "starting postgres, runner, panel, caddy"
remote_root <<'EOF'
set -Eeuo pipefail
cd /srv/artex/deploy
C="docker compose -f upstream/docker-compose.yml -f compose.prod.yml --env-file .env"

$C up -d postgres
for i in $(seq 1 90); do
  $C exec -T postgres pg_isready -U "${POSTGRES_USER:-artex}" -d "${POSTGRES_DB:-artex}" >/dev/null 2>&1 && break
  sleep 2
done
$C exec -T postgres pg_isready -U artex -d artex >/dev/null || { echo "postgres not ready" >&2; $C logs --tail=50 postgres; exit 1; }
echo "postgres: ready"

$C up -d artex-runner
health=""
for i in $(seq 1 45); do
  cid="$($C ps -q artex-runner)"
  health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$cid" 2>/dev/null || echo unknown)"
  [ "$health" = "healthy" ] && break
  sleep 2
done
echo "runner health: $health"
if [ "$health" != "healthy" ]; then $C logs --tail=80 artex-runner; exit 1; fi

$C up -d artex
for i in $(seq 1 120); do
  $C exec -T artex curl -fsS --max-time 5 http://127.0.0.1:8787/api/health >/dev/null 2>&1 && break
  sleep 2
done
$C exec -T artex curl -fsS http://127.0.0.1:8787/api/health || { echo "panel unhealthy" >&2; $C logs --tail=100 artex; exit 1; }
echo
$C ps
EOF

log "first-run claim over loopback inside the panel container"
remote_root <<'EOF'
set -Eeuo pipefail
cd /srv/artex/deploy
status="$(docker exec artex curl -fsS http://127.0.0.1:8787/api/auth/status || true)"
case "$status" in
  *'"initialized":true'*)
    echo "already initialized; the console password is the one stored on the host"
    exit 0 ;;
esac

token="$(docker logs artex 2>&1 | sed -n 's/.*Setup token for the \/setup page: \([A-Za-z0-9_-]*\).*/\1/p' | tail -1)"
[ -n "$token" ] || { echo "no setup token in the panel log; refusing to guess" >&2; exit 1; }

# JSON-escape the password (base64url alphabet only, but be defensive).
pw="$(cat /srv/artex/bootstrap/admin-password.txt)"
esc_pw="$(printf '%s' "$pw" | sed 's/\\/\\\\/g; s/"/\\"/g')"
body="$(printf '{"password":"%s","setup_token":"%s"}' "$esc_pw" "$token")"

resp="$(docker exec -i artex curl -sS -X POST -H 'Content-Type: application/json' --data-binary @- \
        http://127.0.0.1:8787/api/auth/init <<<"$body")"
case "$resp" in
  *'"token"'*) echo "claim complete: password set, session token issued" ;;
  *) echo "claim failed: $(printf '%s' "$resp" | cut -c1-200)" >&2; exit 1 ;;
esac
unset token body resp
EOF

log "step 4 OK: stack running on loopback, instance claimed"
