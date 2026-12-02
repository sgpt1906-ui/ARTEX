#!/usr/bin/env bash
# ARTEX deploy step 2/6 — install the pinned release on the host.
#
# Copies this deploy directory to the host, fetches the pinned upstream compose
# file (verbatim — the sandbox wiring is upstream's), writes .env from secrets
# over stdin, and pulls the four digest-pinned images. Nothing is built on the
# host: the panel is ~6 GB and a small VM must not compile the frontend.
#
# Required env: TARGET_HOST, TARGET_USER, SSH_KEY_FILE,
#   ARTEX_IMAGE, ARTEX_RUNNER_IMAGE, ARTEX_WORKER_IMAGE, ARTEX_EGRESS_PROXY_IMAGE, BACKUP_IMAGE,
#   POSTGRES_PASSWORD, ARTEX_RUNNER_TOKEN, ARTEX_SECRET_KEY, ARTEX_DOMAIN
# Optional env: ARTEX_ROOT, ARTEX_REVISION, DUCKDNS_TOKEN, ACME_EMAIL,
#   BACKUP_AGE_RECIPIENT, RCLONE_REMOTE, CLOUDFLARED_IMAGE
set -Eeuo pipefail
STEP_NAME=install
cd "$(dirname "$0")/.."
. deploy/lib/common.sh

need_env TARGET_HOST TARGET_USER SSH_KEY_FILE \
         ARTEX_IMAGE ARTEX_RUNNER_IMAGE ARTEX_WORKER_IMAGE ARTEX_EGRESS_PROXY_IMAGE BACKUP_IMAGE \
         POSTGRES_PASSWORD ARTEX_RUNNER_TOKEN ARTEX_SECRET_KEY ARTEX_DOMAIN
ARTEX_ROOT="${ARTEX_ROOT:-/srv/artex}"
ARTEX_REVISION="${ARTEX_REVISION:-8d05b6aff6c84680a4bbe7ded3c31ed10fa24fae}"

case "$ARTEX_IMAGE$ARTEX_RUNNER_IMAGE$ARTEX_WORKER_IMAGE$ARTEX_EGRESS_PROXY_IMAGE$BACKUP_IMAGE" in
  *@sha256:*) ;;
  *) die "every image reference must be digest-pinned (@sha256:...)" 2 ;;
esac

log "copying deploy/ to $ARTEX_ROOT/deploy"
tar -C . -cf - \
  --exclude='deploy/.env' --exclude='deploy/secrets' --exclude='deploy/backup-out' \
  --exclude='deploy/restore-staging' --exclude='deploy/upstream' \
  deploy \
  | remote_root "tar -C $ARTEX_ROOT -xf - && install -d -m 0700 $ARTEX_ROOT/deploy/secrets $ARTEX_ROOT/deploy/backup-out && chmod 0755 $ARTEX_ROOT/deploy/*.sh && echo unpacked"

log "fetching the pinned upstream compose file (verbatim)"
fetch_pinned_compose() {
  local url="https://raw.githubusercontent.com/BaaRai/ARTEX/${ARTEX_REVISION}/docker-compose.yml"
  local body
  body="$(curl -fsSL --max-time 60 "$url")" || die "could not fetch $url"
  # A truncated or error page would silently change the sandbox wiring; check for
  # the components this deployment depends on before installing it.
  for marker in 'artex-runner:' 'Dockerfile.worker' 'Dockerfile.egress-proxy' 'runner-net' 'ARTEX_RUNNER_TOKEN'; do
    case "$body" in *"$marker"*) ;; *) die "pinned compose file is missing '$marker'; refusing to install it" ;; esac
  done
  printf '%s\n' "$body"
}
fetch_pinned_compose | remote_root "install -d -m 0755 $ARTEX_ROOT/deploy/upstream && cat > $ARTEX_ROOT/deploy/upstream/docker-compose.yml && wc -l $ARTEX_ROOT/deploy/upstream/docker-compose.yml"

log "writing .env (mode 600, values over stdin)"
{
  printf 'POSTGRES_USER=artex\n'
  printf 'POSTGRES_PASSWORD=%s\n' "$POSTGRES_PASSWORD"
  printf 'POSTGRES_DB=artex\n'
  printf 'ARTEX_RUNNER_TOKEN=%s\n' "$ARTEX_RUNNER_TOKEN"
  printf 'ARTEX_SECRET_KEY=%s\n' "$ARTEX_SECRET_KEY"
  printf 'ARTEX_IMAGE=%s\n' "$ARTEX_IMAGE"
  printf 'ARTEX_RUNNER_IMAGE=%s\n' "$ARTEX_RUNNER_IMAGE"
  printf 'ARTEX_WORKER_IMAGE=%s\n' "$ARTEX_WORKER_IMAGE"
  printf 'ARTEX_EGRESS_PROXY_IMAGE=%s\n' "$ARTEX_EGRESS_PROXY_IMAGE"
  printf 'BACKUP_IMAGE=%s\n' "$BACKUP_IMAGE"
  printf 'ARTEX_REVISION=%s\n' "$ARTEX_REVISION"
  printf 'ARTEX_SANDBOX=required\n'
  printf 'ARTEX_TRUSTED_PROXIES=%s\n' "${ARTEX_TRUSTED_PROXIES:-172.28.10.0/28}"
  printf 'ARTEX_DOMAIN=%s\n' "$ARTEX_DOMAIN"
  printf 'ARTEX_DATA_DIR=%s\n' "$ARTEX_ROOT/data"
  printf 'ARTEX_KEYS_DIR=%s\n' "$ARTEX_ROOT/keys"
  printf 'ARTEX_SKILLS_DIR=%s\n' "$ARTEX_ROOT/skills"
  printf 'DUCKDNS_TOKEN=%s\n' "${DUCKDNS_TOKEN:-}"
  printf 'ACME_EMAIL=%s\n' "${ACME_EMAIL:-}"
  printf 'BACKUP_AGE_RECIPIENT=%s\n' "${BACKUP_AGE_RECIPIENT:-}"
  printf 'BACKUP_KEEP=%s\n' "${BACKUP_KEEP:-14}"
  printf 'RCLONE_REMOTE=%s\n' "${RCLONE_REMOTE:-}"
  printf 'CLOUDFLARED_IMAGE=%s\n' "${CLOUDFLARED_IMAGE:-}"
} | put_file "$ARTEX_ROOT/deploy/.env" 600

# The panel bind-mounts ./data, ./keys and ./skills from the checkout root, so
# the host-side directories must exist before the container starts. The panel's
# isolation self-test then refuses to run if they are writable by others.
remote_root <<EOF
set -Eeuo pipefail
install -d -m 0755 $ARTEX_ROOT/data $ARTEX_ROOT/skills
install -d -m 0700 $ARTEX_ROOT/keys
install -d -m 0755 $ARTEX_ROOT/backups
echo "host layout ready"
EOF

log "pulling digest-pinned images"
remote_root <<EOF
set -Eeuo pipefail
cd $ARTEX_ROOT/deploy
docker compose -f upstream/docker-compose.yml -f compose.prod.yml --env-file .env \
  --profile build-only pull artex artex-runner artex-worker artex-egress-proxy
docker pull "\$(grep -E '^BACKUP_IMAGE=' .env | cut -d= -f2-)"
echo '--- resolved digests ---'
for v in ARTEX_IMAGE ARTEX_RUNNER_IMAGE ARTEX_WORKER_IMAGE ARTEX_EGRESS_PROXY_IMAGE BACKUP_IMAGE; do
  ref="\$(grep -E "^\\\$v=" .env | cut -d= -f2-)"
  printf '%s -> %s\n' "\$v" "\$(docker image inspect --format '{{index .RepoDigests 0}}' "\$ref" 2>/dev/null || echo 'INSPECT FAILED')"
done
df -h / | tail -1
EOF

log "step 2 OK: release installed at $ARTEX_ROOT"
