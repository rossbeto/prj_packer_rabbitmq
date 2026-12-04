#!/usr/bin/env bash
# Boot 3: the first boot of a node, from the cleaned image. A blank data volume (loop B, named in
# /etc/default/rmq-data-volume, as /dev/sdf would be on EC2) and the demo definitions rendered by
# rmqdefs. Everything runs from systemd, in boot order, with nothing started by hand.
set -euo pipefail
LIB_TAG=l2-first-boot
# shellcheck source=tests/container/in/lib-l2.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib-l2.sh"
: "${LOOP_B:?}" "${USERA_PASSWORD:?}" "${USERB_PASSWORD:?}" "${USERC_PASSWORD:?}"

# ── Data volume ────────────────────────────────────────────────────────────────────────────
for u in rmq-data-volume rabbitmq-server rmq-definitions-bootstrap; do
  assert_unit_state "$u" active
done
mountpoint -q "$MNT" || fail "$MNT is not a mountpoint"
assert_eq "$LOOP_B" "$(findmnt -no SOURCE "$MNT")" "the device mounted at $MNT"
assert_eq "$LOOP_B" "$(blkid -L rabbitmq-data)" "LABEL=rabbitmq-data"
opts=$(findmnt -no OPTIONS "$MNT")
for o in nodev nosuid noexec noatime; do
  [[ ",$opts," == *",$o,"* ]] || fail "the data mount lacks $o: $opts"
done
assert_eq "rabbitmq:rabbitmq 750" "$(stat -c '%U:%G %a' "$MNT")" "$MNT owner and mode"
dv=$(unit_journal rmq-data-volume)
[[ $dv == *"is blank; creating ext4"* ]] || fail "the volume was not formatted on first boot: $dv"
ok "blank volume formatted, labelled and mounted ($opts); broker state on it"
# U-V06: the broker runs with its data directory mounted noexec.
cookie_mode=$(stat -c '%U %a' "$MNT/.erlang.cookie")
assert_eq "rabbitmq 400" "$cookie_mode" "a fresh per-node cookie"
ok "noexec on the data mount does not stop RabbitMQ 4.0 / Erlang 27 (U-V06)"

# ── Definitions ────────────────────────────────────────────────────────────────────────────
assert_eq "userA userB userC" "$(broker_users)" "users (guest deleted, userAdmin not rendered)"
[ -f "$MARKER" ] || fail "no done marker"
perms=$(rabbitmqctl -s list_permissions -p demo)
assert_has_line $'userA\t^$\t^orders\\.events$\t^$' "$perms" "userA permissions"
assert_has_line $'userB\t^$\t^$\t^orders\\.(audit|billing)$' "$perms" "userB permissions"
assert_has_line $'userC\t^$\t^$\t^$' "$perms" "userC permissions"
qtypes=$(rabbitmqctl -s list_queues -p demo name type arguments)
grep -q $'^orders.billing\tquorum' <<<"$qtypes" || fail "orders.billing is not quorum: $qtypes"
grep -q $'^orders.audit\tclassic' <<<"$qtypes" || fail "orders.audit is not classic: $qtypes"
bindings=$(rabbitmqctl -s list_bindings -p demo source_name destination_name routing_key)
assert_has_line $'orders.events\torders.audit\torders.#' "$bindings" "bindings"
assert_has_line $'orders.events\torders.billing\torders.*.paid' "$bindings" "bindings"
assert_has_line $'orders.dlx\torders.dead-letter\t' "$bindings" "bindings"
# list_policies takes no column list; its JSON "definition" is an object (or a JSON string).
policies=$(rabbitmqctl -s list_policies -p demo --formatter json)
jq -e 'any(.[]; .name == "orders-length-limit" and .pattern == "^orders\\.audit$"
  and ((.definition | if type == "string" then fromjson else . end)["max-length"] == 100000))' \
  <<<"$policies" >/dev/null || fail "policy orders-length-limit: $policies"
for u in A B C; do
  var=USER${u}_PASSWORD
  rabbitmqctl -q authenticate_user "user$u" "${!var}" >/dev/null || fail "user$u cannot authenticate"
done
if rabbitmqctl -q authenticate_user userA wrong-password >/dev/null 2>&1; then
  fail "a wrong password was accepted"
fi
ok "definitions imported at boot: users, permissions, topology, policy; hashes authenticate"

# ── Over the wire: AMQP (pika) and the management API ──────────────────────────────────────
# An alarm blocks publishers (they hang): fail here, with the reason, instead.
rabbitmq-diagnostics -q check_local_alarms || fail "broker alarm (disk_free_limit 2GB vs the data volume size?)"
python3 "$(dirname "${BASH_SOURCE[0]}")/amqp_checks.py"
# The message published with expiration=1 went to orders.audit only, expired at the head and was
# dead-lettered through orders.dlx (x-dead-letter-exchange + the fanout binding).
dlq_has_one() {
  local q
  q=$(rabbitmqctl -s list_queues -p demo name messages)
  grep -qx $'orders.dead-letter\t1' <<<"$q"
}
wait_until 20 1 dlq_has_one || fail "the expired message was not dead-lettered: $(rabbitmqctl -s list_queues -p demo name messages)"
ok "expired message dead-lettered to orders.dead-letter"
# The L3 client helper (scripts/client-roundtrip.py), against this broker with the Debian pika.
python3 /w/scripts/client-roundtrip.py --host 127.0.0.1 || fail "scripts/client-roundtrip.py"
ok "client round trip: userA -> orders.events -> orders.audit + orders.billing -> userB"
want="200 orders.audit,orders.billing,orders.dead-letter"
names_ok() { [ "$(mgmt_names userC USERC_PASSWORD /api/queues/demo)" = "$want" ]; }
wait_until 30 1 names_ok || fail "userC (monitoring) via the API: $(mgmt_names userC USERC_PASSWORD /api/queues/demo)"
got=$(mgmt_names userA USERA_PASSWORD /api/queues/demo)
assert_eq 401 "${got%% *}" "userA (no tags) on the management API"
ok "management API: userC (monitoring, ^\$ only) lists the queues; userA gets 401"
