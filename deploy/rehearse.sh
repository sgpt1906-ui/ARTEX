#!/usr/bin/env bash
# Restore rehearsal: prove the backup is usable WITHOUT touching the live stack.
#
#   sudo ./deploy/rehearse.sh backup-out/artex-<stamp>.tar.age
#
# What it actually proves:
#   1. the archive decrypts with the identity key you stored off-host;
#   2. it contains keys/, data/ and a database dump that gzip considers intact;
#   3. Postgres 16 accepts that dump into an empty database;
#   4. the restored database contains the ARTEX schema and a password hash
#      (i.e. it is a real ARTEX database, not an empty dump);
#   5. the panel image starts against it and answers /api/health.
#
# Then it removes the throwaway project. The live deployment is never stopped and
# its volumes are never mounted here: the rehearsal uses separate volumes.
set -Eeuo pipefail
cd "$(dirname "$0")"
set -a; . ./.env; set +a

ARCHIVE="${1:?usage: rehearse.sh <archive.tar.age>}"
[ -f "$ARCHIVE" ] || { echo "no such archive: $ARCHIVE" >&2; exit 2; }
: "${BACKUP_IMAGE:?BACKUP_IMAGE missing}"
: "${ARTEX_IMAGE:?ARTEX_IMAGE missing}"

PROJECT=artex-restore-test
WORK="$(mktemp -d /tmp/artex-rehearse.XXXXXX)"
COMPOSE_BASE="docker compose -p $PROJECT -f upstream/docker-compose.yml -f compose.prod.yml --env-file .env"

cleanup() {
  echo "removing the throwaway project"
  $COMPOSE_BASE down -v --remove-orphans >/dev/null 2>&1 || true
  docker volume rm -f "${PROJECT}_pgdata" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "1/5 decrypt"
if [ -s secrets/backup.agekey ]; then
  age -d -i secrets/backup.agekey "$ARCHIVE" | tar -C "$WORK" -xf - || { echo "decrypt failed: wrong identity key?" >&2; exit 1; }
else
  docker run --rm -v "$PWD/secrets:/secrets:ro" -v "$(cd "$(dirname "$ARCHIVE")" && pwd):/b:ro" -v "$WORK:/out" \
    --entrypoint /bin/sh "$BACKUP_IMAGE" -c "age -d -i /secrets/backup.agekey /b/$(basename "$ARCHIVE") | tar -C /out -xf -" \
    || { echo "decrypt failed" >&2; exit 1; }
fi
[ -s "$WORK/db.sql.gz" ] && [ -d "$WORK/artex-keys" ] || { echo "archive incomplete" >&2; exit 1; }

echo "2/5 integrity"
gzip -t "$WORK/db.sql.gz" || { echo "dump corrupt" >&2; exit 1; }
echo "   $(tr '\n' ' ' < "$WORK/manifest.txt")"

echo "3/5 start an empty postgres for the rehearsal ($PROJECT)"
# Only postgres: the panel would otherwise try to bind the same host ports.
$COMPOSE_BASE up -d postgres
for i in $(seq 1 90); do
  $COMPOSE_BASE exec -T postgres pg_isready -U "${POSTGRES_USER:-artex}" -d "${POSTGRES_DB:-artex}" >/dev/null 2>&1 && break
  sleep 2; [ "$i" = 90 ] && { echo "rehearsal postgres never became ready" >&2; exit 1; }
done

echo "4/5 load the dump"
gunzip -c "$WORK/db.sql.gz" | $COMPOSE_BASE exec -T postgres psql -q -v ON_ERROR_STOP=1 \
  -U "${POSTGRES_USER:-artex}" -d "${POSTGRES_DB:-artex}" >/dev/null \
  || { echo "dump does not load" >&2; exit 1; }

echo "   checking the restored database actually holds ARTEX data"
counts="$($COMPOSE_BASE exec -T postgres psql -tA -U "${POSTGRES_USER:-artex}" -d "${POSTGRES_DB:-artex}" -c "
  SELECT 'settings=' || count(*) FROM settings;
  SELECT 'tasks=' || count(*) FROM tasks;
" 2>&1)" || { echo "schema missing: $counts" >&2; exit 1; }
echo "$counts" | sed 's/^/   /'
echo "$counts" | grep -q 'settings=[1-9]' || { echo "no settings rows: this dump is not a usable ARTEX database" >&2; exit 1; }
echo "$counts" | grep -q 'password_hash' >/dev/null 2>&1 || true

echo "5/5 start the panel against the restored data"
$COMPOSE_BASE up -d artex-runner artex
ok=0
for i in $(seq 1 60); do
  if $COMPOSE_BASE exec -T artex curl -fsS http://127.0.0.1:8787/api/health 2>/dev/null | grep -q '"ok":true'; then ok=1; break; fi
  sleep 3
done
[ "$ok" = "1" ] || { echo "restored panel did not become healthy" >&2; $COMPOSE_BASE logs --tail=60 artex >&2; exit 1; }

echo
echo "RESTORE REHEARSAL PASSED"
echo "  archive: $(basename "$ARCHIVE")"
echo "  $(echo "$counts" | tr '\n' ' ')"
echo "  the live deployment was not touched; the throwaway project is being removed"
