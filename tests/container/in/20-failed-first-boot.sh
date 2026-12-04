#!/usr/bin/env bash
# Boot 2: a first boot that must FAIL SAFELY. No data volume is attached, and the payload has a
# binding whose source exchange exists nowhere.
#   - rmq-data-volume: warns and leaves the broker on the root disk (REQUIRED=false);
#   - the broker runs;
#   - the bootstrap refuses the whole document: unit failed, no marker, guest NOT deleted (the
#     node is never left without any account), nothing imported.
# Then the root-disk broker state is removed: the next boot stands for a NEW node.
set -euo pipefail
LIB_TAG=l2-failed-first-boot
# shellcheck source=tests/container/in/lib-l2.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib-l2.sh"

assert_unit_state rmq-data-volume active
dv=$(unit_journal rmq-data-volume)
[[ $dv == *"WARNING: no data volume found"* ]] || fail "no warning in the data-volume journal: $dv"
if mountpoint -q "$MNT"; then
  fail "$MNT is a mountpoint without a data volume"
fi
ok "no data volume: warning in the journal, $MNT on the root disk"

assert_unit_state rabbitmq-server active
assert_unit_state rmq-definitions-bootstrap failed
bs=$(unit_journal rmq-definitions-bootstrap)
[[ $bs == *orders.missing* ]] || fail "the bootstrap journal does not name the dangling source: $bs"
assert_file_absent "$MARKER" "a failed import must be retried on the next boot"
assert_eq guest "$(broker_users)" "users after a refused payload"
vhosts=$(rabbitmqctl -s list_vhosts)
refute_match '^demo$' "$vhosts" "vhosts after a refused payload"
ok "dangling binding: bootstrap failed, nothing imported, no marker, guest kept"

systemctl stop rabbitmq-server
rm -rf "${MNT:?}/mnesia" "$MNT/.erlang.cookie"
ok "root-disk broker state removed (the next boot is a new node)"
