#!/usr/bin/env bash
# Format-if-blank and mount the RabbitMQ data volume at /var/lib/rabbitmq (rmq-data-volume.service).
#
#   rmq-data-volume.sh [candidate-device...]
#
# Order (D-31):
#   1. Already a mountpoint                  -> nothing to do.
#   2. A filesystem with LABEL=$RMQ_DATA_LABEL -> mount it (every boot after the first).
#   3. Candidates: the arguments, or $RMQ_DATA_DEVICE (/dev/sdf, the amazon-ec2-utils link) and
#      the NVMe EBS by-id links, then the single unused non-root disk. Waits up to
#      $RMQ_DATA_WAIT_SECONDS for one to appear (a volume attached after boot).
#   4. EVERY candidate is refused if it is the root disk or carries a mount (L-14).
#   5. blkid guards mkfs: a reboot never reformats a populated volume (L-16).
# Idempotent. No volume: exit 0 and the broker runs on the root disk (L-27), unless
# RMQ_DATA_VOLUME_REQUIRED=true (exit 1, fail closed).
#
# Candidates as arguments are the test seam: the smoke test passes the root disk to prove the
# refusal, which a builder (it always has a real data volume) would never reach on its own.
# Adapted from the reference RabbitMQ image; the root-disk logic is kept as it was.
set -euo pipefail

DEFAULTS_FILE=${RMQ_DATA_DEFAULTS_FILE:-/etc/default/rmq-data-volume}

# stderr: functions whose stdout is captured (find_device) log too; journald keeps both streams.
log() { echo "rmq-data-volume: $*" >&2; }
die() {
  echo "rmq-data-volume: ERROR: $*" >&2
  exit 1
}

# A function, so unit tests can stand in for real block devices.
is_block_device() { [ -b "$1" ]; }

# The root disk. findmnt gives the root PARTITION (e.g. /dev/nvme0n1p1); PKNAME walks up to the
# parent disk. For an unpartitioned root, PKNAME is empty and the device itself is the disk.
resolve_root_disk() {
  local root_src root_dev pk
  root_src=$(findmnt -no SOURCE /)
  root_src=${root_src%%\[*}
  root_dev=$(readlink -f "$root_src")
  pk=$(lsblk -no PKNAME "$root_dev" 2>/dev/null || true)
  pk=$(sed -n '1{/./p}' <<<"$pk") # first line, from a here-string (L-01: never pipe into head)
  if [ -n "$pk" ]; then
    ROOT_DISK="/dev/$pk"
  else
    ROOT_DISK="$root_dev"
  fi
}

# True for the root disk and for any partition of it (both naming forms: xvda1, nvme0n1p1). On
# Nitro the by-id glob matches the ROOT volume too (it is an EBS volume like any other): mkfs
# on it would be unrecoverable.
is_root_disk() {
  local resolved
  resolved=$(readlink -f "$1")
  [ "$resolved" = "$ROOT_DISK" ] && return 0
  case "$resolved" in
    "$ROOT_DISK"[0-9]* | "${ROOT_DISK}p"[0-9]*) return 0 ;;
  esac
  return 1
}

# Refuse anything that already carries a mount, even if it is not the root disk.
is_in_use() {
  local mps
  mps=$(lsblk -no MOUNTPOINTS "$(readlink -f "$1")" 2>/dev/null || true)
  [ -n "$(tr -d '[:space:]' <<<"$mps")" ]
}

usable() {
  local cand=$1
  is_block_device "$cand" || return 1
  if is_root_disk "$cand"; then
    log "skipping $cand ($(readlink -f "$cand")): it is the root disk"
    return 1
  fi
  if is_in_use "$cand"; then
    log "skipping $cand ($(readlink -f "$cand")): already mounted"
    return 1
  fi
  return 0
}

# Prints the first usable candidate, or nothing.
find_device() {
  local cand disks
  for cand in "${CANDIDATES[@]}"; do
    if usable "$cand"; then
      printf '%s' "$cand"
      return
    fi
  done
  # Elimination only for the built-in list: with explicit candidates, falling through to the
  # builder's real data volume would make the refusal test prove nothing.
  if ! $EXPLICIT; then
    disks=$(lsblk -dnpo NAME,TYPE | awk '$2 == "disk" {print $1}')
    for cand in $disks; do
      if usable "$cand"; then
        printf '%s' "$cand"
        return
      fi
    done
  fi
}

main() {
  if [ -f "$DEFAULTS_FILE" ]; then
    # shellcheck source=/dev/null
    . "$DEFAULTS_FILE"
  fi
  local mnt=${RMQ_DATA_MOUNTPOINT:-/var/lib/rabbitmq}
  local label=${RMQ_DATA_LABEL:-rabbitmq-data}
  local wait=${RMQ_DATA_WAIT_SECONDS:-30}
  local required=${RMQ_DATA_VOLUME_REQUIRED:-false}
  local opts=defaults,noatime,nodev,nosuid,noexec

  if mountpoint -q "$mnt"; then
    log "$mnt is already a mountpoint; nothing to do"
    return 0
  fi

  resolve_root_disk
  log "root disk is $ROOT_DISK"

  EXPLICIT=false
  if [ "$#" -gt 0 ]; then
    EXPLICIT=true
    CANDIDATES=("$@")
  else
    CANDIDATES=("${RMQ_DATA_DEVICE:-/dev/sdf}" /dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_vol*)
  fi

  local dev="" by_label i
  for ((i = 0; i <= wait; i++)); do
    by_label=$(blkid -L "$label" 2>/dev/null || true)
    if [ -n "$by_label" ]; then
      if is_root_disk "$by_label"; then
        die "LABEL=$label is on the root disk ($by_label); refusing to use it"
      fi
      dev=$by_label
      log "found LABEL=$label on $dev"
      break
    fi
    dev=$(find_device)
    [ -n "$dev" ] && break
    [ "$i" -lt "$wait" ] && sleep 1
  done

  if [ -z "$dev" ]; then
    if [ "$required" = true ]; then
      die "no data volume found after ${wait}s and RMQ_DATA_VOLUME_REQUIRED=true"
    fi
    log "WARNING: no data volume found after ${wait}s; leaving $mnt on the root disk"
    return 0
  fi

  # Belt and braces: re-check right before use, whichever branch chose the device.
  if is_root_disk "$dev"; then
    die "refusing to use $dev ($(readlink -f "$dev")): it is the root disk"
  fi
  log "using $dev ($(readlink -f "$dev"))"

  # THE GUARD. Without it, every reboot destroys the broker's data.
  if blkid "$dev" >/dev/null 2>&1; then
    log "$dev already has a filesystem; not formatting"
  else
    log "$dev is blank; creating ext4 labelled $label"
    mkfs.ext4 -q -L "$label" "$dev"
  fi

  mkdir -p "$mnt"
  # nodev,nosuid,noexec: broker data is data (D-31; verify U-V06 that Erlang needs no exec here).
  mount -o "$opts" "$dev" "$mnt"
  chown rabbitmq:rabbitmq "$mnt"
  chmod 0750 "$mnt"
  log "mounted $dev at $mnt ($opts)"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
