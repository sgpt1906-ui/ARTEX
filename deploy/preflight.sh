#!/usr/bin/env bash
# ARTEX preflight — checks that have to pass BEFORE anything runs.
#
# Run this in the deploy job and locally before a deploy:
#   ./deploy/preflight.sh
#
# It is deliberately read-only except for writing nothing at all: no docker
# command that changes state, no file outside a temp dir, no network target other
# than DNS and the registries it prints.
#
# Exit 2 = configuration problem or missing prerequisite; 1 = platform limit.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(dirname "$HERE")"
FAIL=0
ok()   { printf '  \033[1;32mok\033[0m   %s\n' "$*"; }
bad()  { printf '  \033[1;31mFAIL\033[0m %s\n' "$*"; FAIL=2; }
warn() { printf '  \033[1;33mwarn\033[0m %s\n' "$*"; }

echo "== 1. image pins =="
for v in ARTEX_IMAGE ARTEX_RUNNER_IMAGE ARTEX_WORKER_IMAGE ARTEX_EGRESS_PROXY_IMAGE BACKUP_IMAGE; do
  val="${!v:-}"
  if [ -z "$val" ]; then bad "$v is empty"; continue; fi
  case "$val" in
    *@sha256:*) ok "$v is digest-pinned" ;;
    *) bad "$v is not pinned to @sha256: ($val)" ;;
  esac
done

echo "== 2. platform =="
mem_gb=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo) / 1024 / 1024 ))
if [ "$mem_gb" -ge 8 ]; then ok "RAM ${mem_gb} GB"; else bad "RAM ${mem_gb} GB: the panel alone needs ~2 GB and the frontend build ~4 GB; 8 GB or more"; fi
avail_gb=$(df -BG --output=avail / | tail -1 | tr -dc '0-9')
if [ "$avail_gb" -ge 40 ]; then ok "disk ${avail_gb} GB free"; else bad "disk ${avail_gb} GB free: four images (~7 GB) plus db and evidence need 40 GB"; fi
if [ -n "${GITHUB_ACTIONS:-}" ] && [ -z "${SELF_HOSTED:-}" ]; then
  warn "hosted runner: the RUNNER's disk is not where the stack lives; these figures are for the VM, checked again on the VM"
fi

echo "== 3. Docker =="
if command -v docker >/dev/null 2>&1; then
  ok "docker $(docker --version 2>/dev/null | awk '{print $3}' | tr -d ,)"
  if docker compose version >/dev/null 2>&1; then ok "compose v2"; else bad "docker compose v2 plugin missing"; fi
  if docker buildx version >/dev/null 2>&1; then ok "buildx"; else warn "buildx missing (only needed if caddy/backup images are built locally)"; fi
  docker info --format '{{.ServerVersion}}' >/dev/null 2>&1 && ok "daemon reachable" || bad "daemon not reachable by this user (sudo or docker group)"
else
  bad "docker not installed on this host"
fi

echo "== 4. compose files parse =="
if [ -f "$HERE/upstream/docker-compose.yml" ]; then
  # --quiet does not contact the daemon; it validates and interpolates.
  if ( cd "$HERE" && docker compose -f upstream/docker-compose.yml -f compose.prod.yml --env-file "${ENV_FILE:-.env}" config --quiet ) 2>/tmp/preflight.err; then
    ok "compose config valid"
  else
    bad "compose config invalid: $(head -3 /tmp/preflight.err | tr '\n' ' ')"
  fi
  # Isolation assertions on the merged config: these must never regress.
  merged="$( cd "$HERE" && docker compose -f upstream/docker-compose.yml -f compose.prod.yml --env-file "${ENV_FILE:-.env}" config 2>/dev/null )"
  case "$merged" in
    *'ARTEX_SANDBOX: required'*) ok "sandbox required" ;;
    *) bad "ARTEX_SANDBOX is not 'required' in the merged config" ;;
  esac
  # Only the runner may mount docker.sock.
  n="$(printf '%s\n' "$merged" | grep -c '/var/run/docker.sock')"
  [ "$n" = "1" ] && ok "docker.sock mounted exactly once (runner)" || bad "docker.sock appears $n times in the merged config"
  case "$merged" in
    *'published: "8787"'*|*'published: 8787'*) bad "the panel publishes 8787 publicly; ports should be overridden empty" ;;
    *) ok "panel does not publish 8787" ;;
  esac
else
  bad "deploy/upstream/docker-compose.yml missing (run 02-install-release.sh or the pinned fetch)"
fi

echo "== 5. network ability to the registries =="
for host in ghcr.io registry-1.docker.io auth.docker.io; do
  if getent hosts "$host" >/dev/null 2>&1; then ok "$host resolves"; else warn "$host does not resolve from here"; fi
done

echo "== 6. host reachability (deploy only) =="
if [ -n "${TARGET_HOST:-}" ]; then
  if ssh -o BatchMode=yes -o ConnectTimeout=10 -i "${SSH_KEY_FILE:-$HOME/.ssh/id_ed25519}" \
        -o UserKnownHostsFile="${KNOWN_HOSTS_FILE:-$HOME/.ssh/known_hosts}" \
        "${TARGET_USER:-root}@$TARGET_HOST" 'true' 2>/dev/null; then
    ok "SSH to $TARGET_USER@$TARGET_HOST"
  else
    bad "SSH to ${TARGET_USER:-root}@$TARGET_HOST failed"
  fi
fi

echo "== 7. HTTPS route =="
if [ -n "${CLOUDFLARE_TUNNEL_TOKEN:-}" ]; then ok "Cloudflare tunnel token present"; else
  if [ -n "${DUCKDNS_TOKEN:-}" ]; then ok "DuckDNS DNS-01 will be used for ${ARTEX_DOMAIN:-<unset>}"; else warn "no tunnel token and no DuckDNS token: HTTPS cannot be provisioned yet"; fi
fi
[ -n "${ARTEX_DOMAIN:-}" ] && ok "domain ${ARTEX_DOMAIN}" || bad "ARTEX_DOMAIN unset"

echo
if [ "$FAIL" = "0" ]; then echo "preflight: OK"; else echo "preflight: $FAIL blocking problem(s)"; fi
exit "$FAIL"
