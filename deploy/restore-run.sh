#!/usr/bin/env bash
# Host-side wrapper: restore an archive, or rehearse a restore.
#
#   sudo ./deploy/restore-run.sh --archive backup-out/artex-<stamp>.tar.age --extract-only
#   sudo ./deploy/restore-run.sh --archive ... --apply
#   sudo ./deploy/restore-run.sh --rehearse        # newest archive, throwaway project
#
# The restore runs inside the pinned BACKUP_IMAGE (age, psql client, docker CLI),
# with the docker socket and the deployment directory mounted. It is a separate
# container from the stack, so a restore can run while nothing else works.
set -Eeuo pipefail
cd "$(dirname "$0")"
set -a; . ./.env; set +a

: "${BACKUP_IMAGE:?BACKUP_IMAGE missing from .env (deploy/pins.env)}"

MODE=restore; ARCHIVE=""; passthru=()
while [ $# -gt 0 ]; do
  case "$1" in
    --rehearse) MODE=rehearse; shift ;;
    --archive)  ARCHIVE="${2:?--archive needs a file}"; shift 2 ;;
    *)          passthru+=("$1"); shift ;;
  esac
done

if [ "$MODE" = "rehearse" ]; then
  exec ./rehearse.sh ${ARCHIVE:+"$ARCHIVE"}
fi

[ -n "$ARCHIVE" ] || { echo "usage: restore-run.sh --archive <artex-*.tar.age> [--extract-only|--apply]" >&2; exit 2; }
[ -f "$ARCHIVE" ] || { echo "no such archive: $ARCHIVE" >&2; exit 2; }
[ "${#passthru[@]}" -gt 0 ] || { echo "pass --extract-only or --apply" >&2; exit 2; }

ARCHIVE_ABS="$(cd "$(dirname "$ARCHIVE")" && pwd)/$(basename "$ARCHIVE")"
NET="$(docker network ls --format '{{.Name}}' | grep -E '_default$' | head -1)"

exec docker run --rm -i \
  ${NET:+--network "$NET"} \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v "$PWD:/deploy" \
  -v "${ARTEX_KEYS_DIR:-/srv/artex/keys}:/host-keys" \
  -v "${ARTEX_DATA_DIR:-/srv/artex/data}:/host-data" \
  -v "${ARTEX_SKILLS_DIR:-/srv/artex/skills}:/host-skills" \
  -v "$(dirname "$ARCHIVE_ABS"):/backups:ro" \
  -v "$PWD/restore-staging:/restore-staging" \
  -v "$PWD/secrets:/secrets:ro" \
  -e POSTGRES_USER="${POSTGRES_USER:-artex}" -e POSTGRES_DB="${POSTGRES_DB:-artex}" \
  -e PGPASSWORD="${POSTGRES_PASSWORD:-}" \
  -e BACKUP_AGE_IDENTITY_FILE=/secrets/backup.agekey \
  -e DEPLOY_DIR=/deploy -e ARTEX_KEYS_DIR=/host-keys -e ARTEX_DATA_DIR=/host-data \
  -e ARTEX_SKILLS_DIR=/host-skills \
  --entrypoint /bin/bash "$BACKUP_IMAGE" /scripts/restore.sh \
  --archive "/backups/$(basename "$ARCHIVE_ABS")" "${passthru[@]}"
