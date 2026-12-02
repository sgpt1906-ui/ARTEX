#!/usr/bin/env bash
# ARTEX deploy step 3/6 — install secret material and report what is missing.
#
# Writes, over stdin with mode 600, and never echoes a value:
#   $ARTEX_ROOT/bootstrap/admin-password.txt   console password (first-run claim)
#   $ARTEX_ROOT/deploy/secrets/rclone.conf     Drive remote (if supplied)
#   $ARTEX_ROOT/deploy/secrets/backup.agekey   age identity for restores (if supplied)
#   $ARTEX_ROOT/deploy/secrets/tunnel-token    Cloudflare tunnel token (if supplied)
#   $ARTEX_ROOT/deploy/secrets/tls.crt|tls.key supplied certificate (if supplied)
# Then prints a table of what HTTPS and backups still need from the operator.
#
# Why a generated console password and not the setup token: the setup token is
# printed to the container log, and on this deployment the workflow log is public
# on a public repository. The password is generated in the workflow, stored only
# on the host, and used by step 4 to claim the instance over loopback.
#
# Required env: TARGET_HOST, TARGET_USER, SSH_KEY_FILE, ADMIN_PASSWORD
# Optional env: RCLONE_CONF_B64, BACKUP_AGE_IDENTITY_B64, BACKUP_AGE_RECIPIENT,
#               CLOUDFLARE_TUNNEL_TOKEN, TLS_CERT_B64, TLS_KEY_B64
set -Eeuo pipefail
STEP_NAME=configure
cd "$(dirname "$0")/.."
. deploy/lib/common.sh
need_env TARGET_HOST TARGET_USER SSH_KEY_FILE ADMIN_PASSWORD
ARTEX_ROOT="${ARTEX_ROOT:-/srv/artex}"

log "storing the console password on the host only"
remote_root "umask 077; install -d -m 0700 $ARTEX_ROOT/bootstrap; cat > $ARTEX_ROOT/bootstrap/admin-password.txt; chmod 600 $ARTEX_ROOT/bootstrap/admin-password.txt; echo 'stored, mode 600, not printed'" <<<"$ADMIN_PASSWORD"

install_b64() { # <env-var> <remote-path> <label>
  local var="$1" path="$2" label="$3"
  if [ -n "${!var:-}" ]; then
    log "installing $label"
    printf '%s' "${!var}" | base64 -d | put_file "$path" 600
  else
    warn "$var not set: $label not installed"
  fi
}
install_b64 RCLONE_CONF_B64        "$ARTEX_ROOT/deploy/secrets/rclone.conf"  "rclone Drive remote"
install_b64 BACKUP_AGE_IDENTITY_B64 "$ARTEX_ROOT/deploy/secrets/backup.agekey" "age identity (needed to restore)"
install_b64 TLS_CERT_B64           "$ARTEX_ROOT/deploy/secrets/tls.crt"       "supplied certificate"
install_b64 TLS_KEY_B64            "$ARTEX_ROOT/deploy/secrets/tls.key"       "supplied certificate key"

if [ -n "${CLOUDFLARE_TUNNEL_TOKEN:-}" ]; then
  log "installing Cloudflare tunnel token"
  printf '%s' "$CLOUDFLARE_TUNNEL_TOKEN" | put_file "$ARTEX_ROOT/deploy/secrets/tunnel-token" 600
fi

if [ -n "${BACKUP_AGE_RECIPIENT:-}" ]; then
  case "$BACKUP_AGE_RECIPIENT" in
    age1*) log "age recipient recorded (public key)" ;;
    *) die "BACKUP_AGE_RECIPIENT is not an age1... public key" 2 ;;
  esac
fi

log "readiness on the host"
remote_root <<EOF
set -uo pipefail
cd $ARTEX_ROOT/deploy
state() { if eval "\$1" >/dev/null 2>&1; then echo present; else echo MISSING; fi; }
printf '%-30s %s\n' "ARTEX_DOMAIN"        "\$(grep -qE '^ARTEX_DOMAIN=.+' .env && echo present || echo MISSING)"
printf '%-30s %s\n' "DUCKDNS_TOKEN"       "\$(grep -qE '^DUCKDNS_TOKEN=.+' .env && echo present || echo MISSING)"
printf '%-30s %s\n' "ACME_EMAIL"          "\$(grep -qE '^ACME_EMAIL=.+' .env && echo present || echo MISSING)"
printf '%-30s %s\n' "BACKUP_AGE_RECIPIENT" "\$(grep -qE '^BACKUP_AGE_RECIPIENT=age1' .env && echo present || echo MISSING)"
printf '%-30s %s\n' "rclone.conf"         "\$( [ -s secrets/rclone.conf ] && echo present || echo MISSING )"
printf '%-30s %s\n' "backup.agekey"       "\$( [ -s secrets/backup.agekey ] && echo present || echo MISSING )"
printf '%-30s %s\n' "tunnel-token"        "\$( [ -s secrets/tunnel-token ] && echo present || echo MISSING )"
domain="\$(grep -E '^ARTEX_DOMAIN=' .env | cut -d= -f2-)"
if [ -n "\$domain" ]; then
  printf '%-30s %s\n' "domain resolves to" "\$(getent hosts "\$domain" | awk '{print \$1}' | paste -sd, - || echo 'nothing yet')"
fi
printf '%-30s %s\n' "host public ip"      "\$(curl -fsS --max-time 8 https://api.ipify.org 2>/dev/null || echo unknown)"
EOF

log "step 3 OK"
