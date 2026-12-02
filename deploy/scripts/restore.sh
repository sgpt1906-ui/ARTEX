#!/usr/bin/env bash
# ARTEX restore: decrypt an archive, put keys/, data/ and skills/ back, load the
# database, restart the panel, wait for /api/health.
#
# Two phases on purpose:
#   --extract-only   decrypt into the staging directory and stop. Nothing else is
#                    touched: inspect the manifest and the key files first.
#   --apply          stop the stack, move the current keys/ and data/ aside
#                    (never delete: a wrong archive must stay recoverable),
#                    restore, load the database, restart, wait for health.
#
# Runs in the backup image (it has age, tar, psql client) with the host's docker
# socket and the deployment directory mounted. Called by deploy/restore-run.sh.
#
# Exit: 0 ok — 1 a step failed — 2 configuration problem.
set -Eeuo pipefail
log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
die() { printf '%s ERROR: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; exit "${2:-1}"; }

MODE=""; ARCHIVE=""
STAGING="${RESTORE_STAGING:-/restore-staging}"
while [ $# -gt 0 ]; do
  case "$1" in
    --extract-only) MODE=extract; shift ;;
    --apply)        MODE=apply; shift ;;
    --archive)      ARCHIVE="${2:?}"; shift 2 ;;
    -h|--help)      sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1" 2 ;;
  esac
done
[ -n "$MODE" ] || die "pass --extract-only or --apply" 2
[ -n "$ARCHIVE" ] && [ -f "$ARCHIVE" ] || die "pass --archive <artex-*.tar.age>" 2
: "${BACKUP_AGE_IDENTITY_FILE:?set BACKUP_AGE_IDENTITY_FILE to the age private key}"
[ -s "$BACKUP_AGE_IDENTITY_FILE" ] || die "identity file missing or empty: $BACKUP_AGE_IDENTITY_FILE" 2

DEPLOY_DIR="${DEPLOY_DIR:-/deploy}"
DATA_DIR="${ARTEX_DATA_DIR:-/host-data}"
KEYS_DIR="${ARTEX_KEYS_DIR:-/host-keys}"
SKILLS_DIR="${ARTEX_SKILLS_DIR:-/host-skills}"
COMPOSE_FLAGS="-f upstream/docker-compose.yml -f compose.prod.yml --env-file .env"

rm -rf "$STAGING" && mkdir -p "$STAGING"
log "decrypting $ARCHIVE"
age -d -i "$BACKUP_AGE_IDENTITY_FILE" "$ARCHIVE" | tar -C "$STAGING" -xf - \
  || die "decrypt/extract failed (wrong identity key, or a truncated archive)"

for d in artex-keys artex-data; do
  [ -d "$STAGING/$d" ] || die "archive is missing $d — refusing a partial restore" 2
done
[ -s "$STAGING/db.sql.gz" ] || die "archive has no database dump" 2
gzip -t "$STAGING/db.sql.gz" || die "database dump in the archive is corrupt"
log "manifest: $(tr '\n' ' ' < "$STAGING/manifest.txt" 2>/dev/null || echo '(none)')"
[ -s "$STAGING/artex-keys/secret.key" ] || log "warning: no secret.key in the archive; stored secrets will be unreadable"

if [ "$MODE" = extract ]; then
  log "extract-only: nothing changed. Inspect $STAGING, then re-run with --apply"
  exit 0
fi

cd "$DEPLOY_DIR"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"

log "stopping the stack (volumes and directories are not deleted)"
# shellcheck disable=SC2086
docker compose $COMPOSE_FLAGS down --remove-orphans || log "warning: compose down returned non-zero"

restore_dir() { # <target-host-dir> <archive-subdir> <label>
  local target="$1" src="$2" label="$3"
  if [ -e "$target" ]; then
    mv "$target" "${target}.pre-restore-$STAMP"
    log "$label: moved current contents to ${target}.pre-restore-$STAMP"
  fi
  mkdir -p "$target"
  cp -a "$STAGING/$src/." "$target/"
  log "$label: restored"
}
restore_dir "$KEYS_DIR" artex-keys keys
restore_dir "$DATA_DIR" artex-data data
if [ -d "$STAGING/artex-skills" ]; then restore_dir "$SKILLS_DIR" artex-skills skills; fi

# keys/ must stay root-only: jwt.key and secret.key are the session and
# secrets-at-rest keys, and the isolation self-test refuses a writable keys dir.
chmod 700 "$KEYS_DIR"; chmod 600 "$KEYS_DIR"/* 2>/dev/null || true
chown -R root:root "$KEYS_DIR"

log "starting postgres only, to load the dump before the panel opens connections"
# shellcheck disable=SC2086
docker compose $COMPOSE_FLAGS up -d postgres
for i in $(seq 1 90); do
  # shellcheck disable=SC2086
  docker compose $COMPOSE_FLAGS exec -T postgres pg_isready -U "${POSTGRES_USER:-artex}" -d "${POSTGRES_DB:-artex}" >/dev/null 2>&1 && break
  sleep 2
  [ "$i" = 90 ] && die "postgres did not become ready"
done

log "loading the database (replaces current data)"
# shellcheck disable=SC2086
docker compose $COMPOSE_FLAGS exec -T postgres psql -q -v ON_ERROR_STOP=1 -U "${POSTGRES_USER:-artex}" -d "${POSTGRES_DB:-artex}" \
  -c 'DROP SCHEMA IF EXISTS public CASCADE; CREATE SCHEMA public;' >/dev/null
gunzip -c "$STAGING/db.sql.gz" | \
  # shellcheck disable=SC2086
  docker compose $COMPOSE_FLAGS exec -T postgres psql -q -v ON_ERROR_STOP=1 -U "${POSTGRES_USER:-artex}" -d "${POSTGRES_DB:-artex}" >/dev/null \
  || die "database load failed; current directories kept as *.pre-restore-$STAMP"

log "starting the panel"
# shellcheck disable=SC2086
docker compose $COMPOSE_FLAGS up -d
for i in $(seq 1 60); do
  # shellcheck disable=SC2086
  if docker compose $COMPOSE_FLAGS exec -T artex curl -fsS http://127.0.0.1:8787/api/health >/dev/null 2>&1; then
    log "restore applied; /api/health is answering"
    log "next: sign in and confirm your tasks and findings are the ones from the archive"
    exit 0
  fi
  sleep 3
done
die "stack started but /api/health never answered; check docker compose logs artex"
