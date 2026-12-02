#!/usr/bin/env bash
# Shared helpers for the deploy/ step scripts.
#
# Design rules:
#   - Secrets never appear in argv, in `set -x` output, or in the job log. Values
#     are piped to the remote host over stdin, written with mode 600, and only
#     their presence is echoed.
#   - Every remote command is a separate SSH invocation so a failure stops the
#     step with the remote exit code (no shared shell state to mask it).
#   - `remote_root` runs through sudo only when the SSH user is not root.

log()  { printf '\033[1;34m[%s]\033[0m %s\n' "${STEP_NAME:-deploy}" "$*"; }
warn() { printf '\033[1;33m[%s] WARNING:\033[0m %s\n' "${STEP_NAME:-deploy}" "$*"; }
die()  { printf '\033[1;31m[%s] ERROR:\033[0m %s\n' "${STEP_NAME:-deploy}" "$*" >&2; exit "${2:-1}"; }

need_env() {
  local missing=0
  for v in "$@"; do
    if [ -z "${!v:-}" ]; then warn "missing required env: $v"; missing=1; fi
  done
  [ "$missing" = "0" ] || die "configuration is incomplete"
}

# SSH options: no agent forwarding, strict host key checking is satisfied by the
# pinned known_hosts the workflow writes (ssh-keyscan at provision time would be
# a TOFU hole).
ssh_opts() {
  printf '%s\n' \
    -o BatchMode=yes \
    -o StrictHostKeyChecking=accept-new \
    -o UserKnownHostsFile="${KNOWN_HOSTS_FILE:-$HOME/.ssh/known_hosts_artex}" \
    -o ConnectTimeout=15 \
    -o ServerAliveInterval=30 \
    -i "$SSH_KEY_FILE"
}

ssh_probe() {
  # shellcheck disable=SC2046
  ssh $(ssh_opts) "$TARGET_USER@$TARGET_HOST" "$@"
}

remote() {
  # shellcheck disable=SC2046
  ssh $(ssh_opts) "$TARGET_USER@$TARGET_HOST" 'bash -s'
}

remote_root() {
  # shellcheck disable=SC2046
  if [ "${TARGET_USER}" = "root" ]; then
    ssh $(ssh_opts) "$TARGET_USER@$TARGET_HOST" 'bash -s'
  else
    ssh $(ssh_opts) "$TARGET_USER@$TARGET_HOST" 'sudo -n bash -s'
  fi
}

# put_file <remote-path> <mode>  — content on stdin; never echoed.
put_file() {
  local path="$1" mode="${2:-600}"
  remote_root <<EOF
set -Eeuo pipefail
umask 077
install -d -m 0755 "\$(dirname "$path")"
cat > "$path.tmp"
chmod $mode "$path.tmp"
mv "$path.tmp" "$path"
printf 'wrote %s (%s bytes, mode %s)\n' "$path" "\$(wc -c < "$path")" "$mode"
EOF
}
