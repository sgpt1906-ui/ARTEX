#!/usr/bin/env bash
# Host-side wrapper: run one encrypted backup now.
#
#   sudo ./deploy/backup-run.sh            # archive + upload + rotate
#   sudo ./deploy/backup-run.sh --no-upload
#
# Used by the artex-backup workflow and by hand. It refuses to start if the age
# recipient or the backup image pin is missing, so a misconfigured backup fails
# immediately instead of silently producing an unencrypted file.
set -Eeuo pipefail
cd "$(dirname "$0")"
set -a; . ./.env; set +a

: "${BACKUP_AGE_RECIPIENT:?BACKUP_AGE_RECIPIENT missing from .env (age public key)}"
: "${BACKUP_IMAGE:?BACKUP_IMAGE missing from .env (digest-pinned backup image)}"

if [ "${1:-}" = "--no-upload" ]; then
  export RCLONE_REMOTE=""
fi

exec docker compose -f upstream/docker-compose.yml -f compose.prod.yml --env-file .env \
  --profile ops run --rm --no-deps backup /bin/bash /scripts/backup.sh
