#!/usr/bin/env bash
# ARTEX encrypted backup: Postgres dump + keys/ + data/ + skills/ + manifest,
# written as ONE age-encrypted tar, rotated locally, copied off-host by rclone.
#
# Runs inside the backup image (deploy/backup.Dockerfile) as the `backup` service
# of deploy/compose.prod.yml, normally via deploy/backup-run.sh on the host.
#
# Invariants:
#   - Nothing leaves the host unencrypted: tar is streamed through age straight
#     into the .tar.age file. No plaintext intermediate is written, and no
#     plaintext is ever uploaded.
#   - keys/ travels with the database dump. A dump without keys/secret.key cannot
#     decrypt the secrets stored in the database (LLM keys, proxies, MCP env,
#     task credentials, capture rewrite rules).
#   - Failures are loud: a failed pg_dump, tar or age exits non-zero and removes
#     the partial file, so a later run cannot rotate a broken archive into
#     "newest". goarchive is not kept.
#   - Rotation runs only after a successful archive AND upload, so a broken
#     remote never costs you the last good local copy.
#
# Exit: 0 ok — 1 a step failed — 2 configuration problem.
set -Eeuo pipefail

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
die() { printf '%s ERROR: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; exit "${2:-1}"; }

: "${BACKUP_AGE_RECIPIENT:?age recipient (public key) is required}"
case "$BACKUP_AGE_RECIPIENT" in age1*) ;; *) die "BACKUP_AGE_RECIPIENT must be an age1... public key" 2 ;; esac

OUT_DIR="${BACKUP_OUT_DIR:-/backup}"
KEEP="${BACKUP_KEEP:-14}"
REMOTE="${RCLONE_REMOTE:-}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
WORK="$(mktemp -d)"
ARCHIVE="$OUT_DIR/artex-$STAMP.tar.age"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$OUT_DIR"
[ -e "$ARCHIVE" ] && die "refusing to overwrite $ARCHIVE"

log "dumping database ${PGDATABASE:-artex}"
pg_dump --no-owner --no-privileges --clean --if-exists | gzip -1 > "$WORK/db.sql.gz" \
  || die "pg_dump failed (is postgres healthy?)"
gzip -t "$WORK/db.sql.gz" || die "database dump is corrupt"

log "writing manifest"
{
  echo "format=1"
  echo "created_at=$STAMP"
  echo "artex_revision=${ARTEX_REVISION:-unknown}"
  echo "artex_image=${ARTEX_IMAGE:-unknown}"
  echo "runner_image=${ARTEX_RUNNER_IMAGE:-unknown}"
  echo "worker_image=${ARTEX_WORKER_IMAGE:-unknown}"
  echo "egress_proxy_image=${ARTEX_EGRESS_PROXY_IMAGE:-unknown}"
  echo "postgres_image=${POSTGRES_IMAGE:-unknown}"
} > "$WORK/manifest.txt"

# Optional operator extras (custom skills kept outside the stack, notes). Read-only.
EXTRA=0
[ -d "${BACKUP_EXTRA_DIR:-/extra}" ] && [ -n "$(ls -A "${BACKUP_EXTRA_DIR:-/extra}" 2>/dev/null)" ] && EXTRA=1

log "archiving -> $ARCHIVE"
(
  cd "$WORK"
  # Two tar streams concatenated is not a valid tar; build one file list instead.
  set -- db.sql.gz manifest.txt
  [ -d /artex-keys ] && set -- "$@" -C / artex-keys
  [ -d /artex-data ] && set -- "$@" -C / artex-data
  [ -d /artex-skills ] && set -- "$@" -C / artex-skills
  [ "$EXTRA" = "1" ] && set -- "$@" -C "${BACKUP_EXTRA_DIR:-/extra}" extra
  # -C switches mid-list are honoured by GNU tar, so absolute mounts land as
  # artex-keys/, artex-data/, artex-skills/ inside the archive.
  tar -cf - "$@"
) | age -r "$BACKUP_AGE_RECIPIENT" -o "$ARCHIVE" \
  || { rm -f "$ARCHIVE"; die "archive failed"; }

size="$(wc -c < "$ARCHIVE")"
[ "$size" -gt 1024 ] || { rm -f "$ARCHIVE"; die "archive too small ($size bytes)"; }
log "archive written: $size bytes"

if [ -n "$REMOTE" ]; then
  [ -s "${RCLONE_CONFIG:-/secrets/rclone.conf}" ] || die "RCLONE_REMOTE set but ${RCLONE_CONFIG:-/secrets/rclone.conf} is missing" 2
  log "uploading to $REMOTE"
  rclone --config "$RCLONE_CONFIG" copyto "$ARCHIVE" "$REMOTE/$(basename "$ARCHIVE")" \
    || die "rclone upload failed; local archive kept, rotation skipped"
  log "upload ok"
else
  log "warning: RCLONE_REMOTE empty — backup is local to this host only"
fi

# Rotation, newest first, after a successful run.
mapfile -t archives < <(ls -1t "$OUT_DIR"/artex-*.tar.age 2>/dev/null || true)
if [ "${#archives[@]}" -gt "$KEEP" ]; then
  for old in "${archives[@]:$KEEP}"; do
    log "pruning $old"
    rm -f "$old"
    if [ -n "$REMOTE" ]; then
      rclone --config "${RCLONE_CONFIG:-/secrets/rclone.conf}" deletefile "$REMOTE/$(basename "$old")" 2>/dev/null || true
    fi
  done
fi

# Report only what is safe to report: no names of secrets, no contents.
log "backup complete: $(basename "$ARCHIVE")"
