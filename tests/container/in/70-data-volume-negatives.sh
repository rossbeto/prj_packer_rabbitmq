#!/usr/bin/env bash
# The data-volume script's refusals, on real block devices (loop C):
#   - a device that is mounted elsewhere is never used (L-14);
#   - RMQ_DATA_VOLUME_REQUIRED=true with no usable device fails closed.
# The root-disk refusal cannot be exercised here (the container's root is an overlay, not a
# disk): bats covers the logic, and the bake's smoke test runs it on the real root disk.
set -euo pipefail
LIB_TAG=l2-dv-negatives
# shellcheck source=tests/container/in/lib-l2.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib-l2.sh"
: "${LOOP_C:?}"

defaults=$(mktemp)
target=$(mktemp -d)
printf 'RMQ_DATA_MOUNTPOINT=%s\nRMQ_DATA_LABEL=l2-negative\nRMQ_DATA_WAIT_SECONDS=0\n' "$target" >"$defaults"

losetup "$LOOP_C" /srv/prjrmq-disks/c.img
mkfs.ext4 -q -L elsewhere "$LOOP_C"
mkdir -p /mnt/elsewhere
mount "$LOOP_C" /mnt/elsewhere
out=$(RMQ_DATA_DEFAULTS_FILE=$defaults /usr/local/sbin/rmq-data-volume.sh "$LOOP_C" 2>&1)
[[ $out == *"already mounted"* ]] || fail "expected an in-use refusal: $out"
if mountpoint -q "$target"; then
  fail "a device that is mounted elsewhere was mounted again"
fi
ok "a device mounted elsewhere is refused"
umount /mnt/elsewhere

printf 'RMQ_DATA_VOLUME_REQUIRED=true\n' >>"$defaults"
wipefs -aq "$LOOP_C"
rc=0
out=$(RMQ_DATA_DEFAULTS_FILE=$defaults /usr/local/sbin/rmq-data-volume.sh /dev/l2-no-such-device 2>&1) || rc=$?
assert_eq 1 "$rc" "exit code with REQUIRED=true and no device"
[[ $out == *"RMQ_DATA_VOLUME_REQUIRED=true"* ]] || fail "no fail-closed message: $out"
ok "REQUIRED=true and no device: exit 1 (the broker would not start)"

losetup -d "$LOOP_C"
rm -rf "$defaults" "$target"
