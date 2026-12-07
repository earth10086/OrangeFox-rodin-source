#!/usr/bin/env bash
set -euo pipefail

SWAPSIZE="${SWAPSIZE:-12G}"

# Convert any supported size (e.g. 12G, 4096M) to megabytes for dd fallback.
size_mb() {
  local size="$1"
  if [[ "$size" =~ ^([0-9]+)G$ ]]; then
    echo "$(( ${BASH_REMATCH[1]} * 1024 ))"
  elif [[ "$size" =~ ^([0-9]+)M$ ]]; then
    echo "${BASH_REMATCH[1]}"
  else
    echo "Unsupported SWAPSIZE format: $size (expected NNNG or NNNM)" >&2
    exit 1
  fi
}

SWAP_SIZE_MB="$(size_mb "$SWAPSIZE")"

# Try a few locations. Some CI runners restrict /swapfile, so fall back to
# paths that are more likely to permit swap.
try_paths=(
  /swapfile
  /swap-build.img
  /var/swapfile
  /tmp/swapfile
)

need_mb() {
  awk '/^MemTotal:/ { print int($2 / 1024) }' /proc/meminfo
}

# Make sure we have enough RAM+swap headroom; Android builds need at least
# as much swap as physical RAM, preferably more.
MIN_SWAP_MB="$(need_mb)"
if [ "$SWAP_SIZE_MB" -lt "$MIN_SWAP_MB" ]; then
  echo "WARNING: requested swap (${SWAPSIZE} = ${SWAP_SIZE_MB} MB) is smaller than physical RAM (${MIN_SWAP_MB} MB)."
  echo "         This build will likely OOM. Increase SWAPSIZE if possible."
fi

create_swap_at() {
  local path="$1"
  echo "Attempting to create swap at $path (${SWAPSIZE})"

  # Deactivate and remove any stale file at this path.
  if [ -f "$path" ]; then
    sudo swapoff "$path" >/dev/null 2>&1 || true
    sudo rm -f "$path"
  fi

  # Try fast fallocate first.
  if sudo fallocate -l "$SWAPSIZE" "$path" 2>/dev/null; then
    echo "  fallocate succeeded"
  else
    echo "  fallocate failed, falling back to dd (slower)..."
    sudo dd if=/dev/zero of="$path" bs=1M count="$SWAP_SIZE_MB" status=progress
  fi

  sudo chmod 600 "$path"
  sudo mkswap "$path"

  if sudo swapon "$path"; then
    echo "  swap enabled at $path"
    return 0
  else
    local rc=$?
    echo "  swapon failed for $path (exit $rc)"
    echo "  recent dmesg swap messages:"
    sudo dmesg -T 2>/dev/null | grep -i swap | tail -n 5 || true
    sudo rm -f "$path"
    return 1
  fi
}

# If the requested total swap is already active, nothing to do.
active_mb() {
  awk '/^SwapTotal:/ { print int($2 / 1024) }' /proc/meminfo
}

if [ "$(active_mb)" -ge "$SWAP_SIZE_MB" ]; then
  echo "Active swap ($(active_mb) MB) already meets or exceeds requested ${SWAP_SIZE_MB} MB."
  free -h
  exit 0
fi

# Try each candidate path until one works.
success=false
for path in "${try_paths[@]}"; do
  if create_swap_at "$path"; then
    success=true
    break
  fi
done

if [ "$success" = false ]; then
  echo "ERROR: failed to enable swap at any candidate location." >&2
  echo "=== swap diagnostics ===" >&2
  echo "/proc/swaps:" >&2
  cat /proc/swaps >&2 || true
  echo "swapon --show:" >&2
  sudo swapon --show >&2 || true
  echo "vm.swappiness: $(cat /proc/sys/kernel/swappiness 2>/dev/null || echo 'N/A')" >&2
  echo "vm.overcommit_memory: $(cat /proc/sys/vm/overcommit_memory 2>/dev/null || echo 'N/A')" >&2
  echo "mount:" >&2
  mount | grep -E 'swap|overlay|tmpfs|btrfs|zfs' >&2 || true
  echo "filesystem attributes for candidates:" >&2
  for p in "${try_paths[@]}"; do
    lsattr -d "$(dirname "$p")" 2>/dev/null || true
  done
  echo "selinux status: $(getenforce 2>/dev/null || echo 'N/A')" >&2
  echo "dmesg swap lines:" >&2
  sudo dmesg -T 2>/dev/null | grep -i swap | tail -n 20 >&2 || true
  echo "free -h:" >&2
  free -h >&2
  exit 1
fi

echo "Swap enabled:"
sudo swapon --show
free -h

# Final sanity check.
if [ "$(active_mb)" -eq 0 ]; then
  echo "ERROR: swap still reports 0 MB after successful swapon." >&2
  exit 1
fi

echo "OK: $(active_mb) MB swap available."
