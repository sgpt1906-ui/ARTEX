#!/usr/bin/env bash
# Add swap without replacing existing swap or changing /etc/fstab.
set -euo pipefail
export PATH="$PATH:/usr/sbin:/sbin"
size_gib=${1:-8}
swap_file=${2:-/mnt/artex.swap}
if [[ ! "$size_gib" =~ ^[1-9][0-9]*$ ]] || (( size_gib > 64 )); then
  echo 'Swap size must be an integer from 1 to 64 GiB' >&2
  exit 1
fi
if [[ "$swap_file" != /* ]]; then
  echo 'Swap file must be an absolute path' >&2
  exit 1
fi
if (( EUID != 0 )); then
  exec sudo -n bash "$0" "$size_gib" "$swap_file"
fi
required_kib=$((size_gib * 1024 * 1024))
active_kib=$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo)
if (( active_kib >= required_kib )); then
  echo "Already have at least ${size_gib} GiB of active swap"
  swapon --show
  exit 0
fi
# Never truncate someone else's file, including a dangling symlink.
if [[ -e "$swap_file" || -L "$swap_file" ]]; then
  echo "Refusing to overwrite $swap_file; choose a new path" >&2
  exit 1
fi
umask 077
# noclobber makes the existence check safe against a concurrent invocation.
(set -o noclobber; : > "$swap_file")
cleanup() { rm -f -- "$swap_file"; }
trap cleanup EXIT
# dd avoids sparse files/unsupported fallocate extents on swap filesystems.
# mkswap reserves a header page; add 1 MiB so usable swap meets the target.
dd if=/dev/zero of="$swap_file" bs=1M count="$((size_gib * 1024 + 1))" status=none
chmod 600 "$swap_file"
mkswap "$swap_file"
swapon "$swap_file"
# Once active, leave cleanup to the operator/ephemeral runner, not the EXIT trap.
trap - EXIT
active_kib=$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo)
if (( active_kib < required_kib )); then
  echo 'Swap activation did not provide the requested capacity' >&2
  exit 1
fi
swapon --show
free -h
