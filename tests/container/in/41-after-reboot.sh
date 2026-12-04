#!/usr/bin/env bash
# Boot 4: the reboot is a no-op for the data and the definitions.
#   - the same filesystem (UUID) is mounted, found by LABEL this time, and not reformatted;
#   - the canary survived;
#   - the bootstrap was skipped by its ConditionPathExists (the marker), and changed nothing.
set -euo pipefail
LIB_TAG=l2-after-reboot
# shellcheck source=tests/container/in/lib-l2.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib-l2.sh"
: "${USERA_PASSWORD:?}"

assert_unit_state rmq-data-volume active
assert_unit_state rabbitmq-server active
uuid=$(blkid -s UUID -o value "$(findmnt -no SOURCE "$MNT")")
assert_eq "$(cat /srv/l2-uuid)" "$uuid" "filesystem UUID after the reboot"
assert_eq "$(cat /srv/l2-canary)" "$(cat "$MNT/.l2-canary")" "canary after the reboot"
dv=$(unit_journal rmq-data-volume)
[[ $dv == *"found LABEL=rabbitmq-data"* ]] || fail "the volume was not found by its label: $dv"
[[ $dv == *"already has a filesystem; not formatting"* ]] || fail "no blkid guard message: $dv"
if [[ $dv == *"creating ext4"* ]]; then
  fail "the volume was formatted again"
fi
ok "same filesystem ($uuid) found by label, canary intact, not reformatted"

assert_eq no "$(systemctl show rmq-definitions-bootstrap -p ConditionResult --value)" "bootstrap condition"
assert_eq "$(cat /srv/l2-marker-mtime)" "$(stat -c %Y "$MARKER")" "marker untouched"
assert_eq "$(cat /srv/l2-users)" "$(broker_users)" "users after the reboot"
rabbitmqctl -q authenticate_user userA "$USERA_PASSWORD" >/dev/null || fail "userA after the reboot"
rm -f "$MNT/.l2-canary"
ok "bootstrap skipped by its marker; users and credentials unchanged"
