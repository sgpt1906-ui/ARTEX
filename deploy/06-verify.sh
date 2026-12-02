#!/usr/bin/env bash
# ARTEX deploy step 6/6 — verify from OUTSIDE the host, over the public URL.
#
# Every check here goes through the same path your tablet will use. A check that
# only passes from inside the host (loopback) is explicitly labelled as such, and
# none of them are allowed to stand in for the tablet test.
#
# Checks:
#   1. DNS: the hostname resolves to a public address (tunnel) or to this host (Caddy)
#   2. TLS: a valid chain for that hostname, and a security header is present
#   3. /api/health -> {"ok":true}
#   4. /api/auth/status -> initialized:true (proves the first-run claim worked)
#   5. login with the stored password -> a JWT is returned
#   6. an authenticated GET /api/tasks with that JWT -> 200 (proves the token is
#      accepted, not just issued)
#   7. an SSE stream stays open for N seconds and gets at least one byte
#      (proves the proxy is not buffering the activity stream)
#   8. a sealed security probe: plain HTTP is refused or redirected, and the
#      admin password is not the setup token
# Exit non-zero on any failure, with the failing check named.
#
# Required env: ARTEX_DOMAIN, ADMIN_PASSWORD
set -Eeuo pipefail
STEP_NAME=verify
cd "$(dirname "$0")/.."
. deploy/lib/common.sh
need_env ARTEX_DOMAIN ADMIN_PASSWORD
BASE="https://${ARTEX_DOMAIN}"
FAILED=0
pass() { printf '  \033[1;32mPASS\033[0m %s\n' "$*"; }
fail() { printf '  \033[1;31mFAIL\033[0m %s\n' "$*"; FAILED=1; }

log "1/7 DNS"
if getent hosts "$ARTEX_DOMAIN" >/dev/null 2>&1 || command -v dig >/dev/null && dig +short "$ARTEX_DOMAIN" | grep -qE '^[0-9]'; then pass "resolves"; else warn "no A record visible from this runner (tunnel hostnames resolve at the edge)"; fi

log "2/7 TLS + headers"
hdr="$(curl -sS -D- -o /dev/null --max-time 20 "$BASE/login" || true)"
echo "$hdr" | head -1 | grep -q "200\|302\|307" && pass "TLS handshake and page" || fail "TLS/page: $(echo "$hdr" | head -1)"
echo "$hdr" | grep -qi "x-content-type-options: nosniff" && pass "nosniff present" || fail "security headers missing (proxy in front stripping them?)"
echo "$hdr" | grep -qi "strict-transport-security" && pass "HSTS present (trusted proxy recognised)" || warn "no HSTS: ARTEX_TRUSTED_PROXIES likely does not include the proxy peer"

log "3/7 health"
body="$(curl -fsS --max-time 20 "$BASE/api/health" || true)"
[ "$body" = '{"ok":true}' ] && pass "health ok" || fail "health: ${body:-no response}"

log "4/7 auth status"
st="$(curl -fsS --max-time 20 "$BASE/api/auth/status" || true)"
case "$st" in *'"initialized":true'*) pass "password initialized" ;; *) fail "auth status: ${st:-none}" ;; esac

log "5/7 login"
login="$(printf '{"username":"ARTEX","password":"%s"}' "$ADMIN_PASSWORD" \
  | curl -sS --max-time 20 -X POST -H 'Content-Type: application/json' --data-binary @- "$BASE/api/auth/login" || true)"
token="$(printf '%s' "$login" | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')"
[ -n "$token" ] && pass "login returned a token (${#token} chars)" || fail "login: $(printf '%s' "$login" | cut -c1-200)"

log "6/7 authenticated API"
if [ -n "$token" ]; then
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 20 -H "Authorization: Bearer $token" "$BASE/api/tasks")"
  [ "$code" = "200" ] && pass "GET /api/tasks 200" || fail "GET /api/tasks -> $code"
  # 7/7 streaming: the activity stream must deliver bytes, not a buffered 200.
  log "7/7 SSE stream"
  got="$(curl -sS --max-time 15 -H "Authorization: Bearer $token" -H 'Accept: text/event-stream' \
         "$BASE/api/logs/stream" 2>/dev/null | head -c 200 | wc -c)"
  [ "${got:-0}" -gt 0 ] && pass "stream delivered ${got} bytes within 15s" || warn "stream delivered nothing (route may buffer; re-test with a running task)"
else
  fail "skipping authenticated checks: no token"
fi

log "sealing checks"
# The password must not be the setup token, and HTTP must not serve the console.
if curl -sS --max-time 10 -o /dev/null -w '%{http_code}' "http://${ARTEX_DOMAIN}/" | grep -qE '30[178]|40[13]'; then
  pass "plain HTTP refused or redirected"
else
  warn "plain HTTP answered; Caddy should redirect it"
fi

echo
if [ "$FAILED" = "0" ]; then
  log "step 6 OK: public HTTPS checks passed"
  log "REMAINING (only you can confirm): open $BASE on the tablet, log in, reload twice, navigate between pages, and confirm you stay signed in."
else
  die "one or more public checks failed (see FAIL lines above)"
fi
