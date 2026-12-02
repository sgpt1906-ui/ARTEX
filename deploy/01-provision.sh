#!/usr/bin/env bash
# ARTEX deploy step 1/6 — provision the host.
#
# Runs on the DEPLOYMENT RUNNER (the GitHub Actions job, see deploy.yml), against
# the target VM over SSH. Installs Docker Engine + Compose v2 + buildx from
# Docker's official apt repository, creates the harden user/group layout, and
# asserts the machine can host the stack.
#
# Idempotent: re-running is safe and changes nothing that is already correct.
#
# Required env: TARGET_HOST, TARGET_USER, SSH_KEY_FILE
# Optional env: ARTEX_ROOT (default /srv/artex), SWAP_GB (default 2, 0 disables)
set -Eeuo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=deploy/lib/common.sh
. deploy/lib/common.sh

need_env TARGET_HOST TARGET_USER SSH_KEY_FILE
ARTEX_ROOT="${ARTEX_ROOT:-/srv/artex}"
SWAP_GB="${SWAP_GB:-2}"

log "checking SSH to $TARGET_USER@$TARGET_HOST"
ssh_probe "uname -a; id -un; (command -v docker >/dev/null && docker --version) || echo 'docker: absent'"

log "installing Docker Engine, Compose v2 and buildx (official apt repo)"
remote_root <<EOF
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
if ! command -v docker >/dev/null 2>&1; then
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl gnupg
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  . /etc/os-release
  echo "deb [arch=\$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/\${ID} \${VERSION_CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -qq
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi
docker --version
docker compose version

# Build cache and images on a 1 GB VM are the first thing to run out of space.
# The panel image is ~6 GB; keep a ceiling and prune what is unused.
mkdir -p /etc/docker
cat >/etc/docker/daemon.json <<'JSON'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "50m", "max-file": "3" },
  "features": { "containerd-snapshotter": false }
}
JSON
systemctl enable --now docker
systemctl restart docker

# Swap: the frontend build used to be OOM-killed at ~2 GB. Builds now happen on a
# runner, but the panel still benefits from a small swap file on a tiny VM.
if [ "${SWAP_GB}" != "0" ] && ! swapon --show | grep -q .; then
  fallocate -l ${SWAP_GB}G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=\$(( ${SWAP_GB} * 1024 ))
  chmod 600 /swapfile; mkswap /swapfile; swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi
free -h
df -h /

# Layout: one root-owned tree for the deployment; data/keys/skills are bind
# mounted into the panel, which chowns them at start (isolation self-test).
install -d -m 0755 ${ARTEX_ROOT}
install -d -m 0700 ${ARTEX_ROOT}/keys ${ARTEX_ROOT}/secrets ${ARTEX_ROOT}/.env.d
install -d -m 0755 ${ARTEX_ROOT}/data ${ARTEX_ROOT}/skills ${ARTEX_ROOT}/backups ${ARTEX_ROOT}/deploy
EOF

log "checking kernel requirements (namespaces, cgroups) for the sandbox"
remote <<'EOF'
set -Eeuo pipefail
fail=0
for f in /proc/sys/kernel/unprivileged_userns_clone; do [ -e "$f" ] && echo "$f=$(cat $f)"; done
sysctl -n kernel.unprivileged_userns_clone 2>/dev/null | grep -qx 1 || echo "note: unprivileged userns clone off (fine: docker daemon runs as root)"
[ "$(sysctl -n fs.protected_hardlinks 2>/dev/null || echo 0)" = "1" ] || { echo "warning: fs.protected_hardlinks=0"; fail=1; }
[ -e /sys/fs/cgroup/cgroup.controllers ] || { echo "error: cgroups v2 not mounted; the worker limits need it"; fail=1; }
exit $fail
EOF

log "step 1 OK: Docker ready, ${ARTEX_ROOT} created on $TARGET_HOST"
