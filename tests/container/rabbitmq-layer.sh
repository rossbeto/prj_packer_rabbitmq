#!/usr/bin/env bash
# L2 check of the RabbitMQ layer, INSIDE a debian:trixie container (root, no systemd), with the
# repository mounted read-only at /w. Real packages, real broker, real bootstrap:
#   - the installer pins and holds the packages and leaves the broker stopped, with no baked
#     state and the image's own policy-rc.d restored;
#   - the broker accepts the configuration (management on loopback only);
#   - the bootstrap imports a definitions document with REAL sha256 hashes into a non-default
#     vhost, waits for the asynchronous import, deletes guest, and is a no-op the second time.
# Run by `make test-container` (needs network for apt). Not part of `make ci`.
set -euo pipefail
: "${RABBITMQ_VERSION:?}" "${ERLANG_VERSION:?}"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

cp -r /w/installers /tmp/installers
cd /tmp/installers/rabbitmq
apt-get update -qq >/dev/null
if ! SYSTEMCTL=true ./install >/tmp/install.log 2>&1; then
  tail -30 /tmp/install.log
  fail "the installer failed"
fi
echo "== install ok"
cat /etc/rmq-ami/versions
versions=$(cat /etc/rmq-ami/versions)
grep -qxF "rabbitmq-server $RABBITMQ_VERSION" <<<"$versions" || fail "rabbitmq-server is not $RABBITMQ_VERSION"
grep -qxF "erlang-base $ERLANG_VERSION" <<<"$versions" || fail "erlang-base is not $ERLANG_VERSION"
held=$(apt-mark showhold)
grep -qx rabbitmq-server <<<"$held" || fail "rabbitmq-server is not held"
grep -qx erlang-base <<<"$held" || fail "erlang-base is not held"
echo "pinned and held"
hook=$(cat /usr/sbin/policy-rc.d)
grep -qx 'exit 101' <<<"$hook" || fail "the container's own policy-rc.d was not restored"
test ! -e /usr/sbin/policy-rc.d.rmq-saved || fail "policy-rc.d backup left behind"
test ! -e /var/lib/rabbitmq/.erlang.cookie || fail "an Erlang cookie is baked"
test ! -e /etc/rabbitmq/rabbitmq.config || fail "the classic config exists"
if pgrep -f beam.smp >/dev/null; then
  fail "the broker is running after the install"
fi
echo "no broker running, no cookie, no classic config"

# Start the broker by hand (no systemd here) as the rabbitmq user, as the unit does.
runuser -u rabbitmq -- /usr/lib/rabbitmq/bin/rabbitmq-server >/tmp/broker.log 2>&1 &
for _ in $(seq 1 60); do
  if rabbitmq-diagnostics -q check_running >/dev/null 2>&1; then break; fi
  sleep 2
done
rabbitmq-diagnostics -q check_running >/dev/null || fail "the broker did not start: $(tail -5 /tmp/broker.log)"
echo "== broker running (configuration accepted)"
test -e /var/lib/rabbitmq/.erlang.cookie || fail "no cookie generated at first start"
echo "fresh Erlang cookie generated at first start"

listen=$(ss -ltnH)
grep -q '127.0.0.1:15672 ' <<<"$listen" || fail "management is not on 127.0.0.1:15672"
if grep -Eq '(0\.0\.0\.0|\*|\[::\]):15672 ' <<<"$listen"; then
  fail "management listens on a wildcard address"
fi
grep -Eq ':5672 ' <<<"$listen" || fail "no AMQP listener on 5672"
echo "management on 127.0.0.1:15672 only; AMQP on 5672"

# The shipped template, rendered by rmqdefs (phase 005): its hashes are the cross-check of
# rmqdefs.hashing against the real broker (authenticate_user below). No dependencies, so the
# image's python3 runs it from the read-only checkout.
mkdir -p /etc/rmq-ami
rmqdefs() { PYTHONPATH=/w/tools/rmqdefs/src PYTHONDONTWRITEBYTECODE=1 python3 -m rmqdefs.cli "$@"; }
USERA_PASSWORD=pwA USERB_PASSWORD=pwB USERC_PASSWORD=pwC \
  rmqdefs render /w/definitions/definitions.template.json -o /etc/rmq-ami/definitions.json
rmqdefs validate --strict /etc/rmq-ami/definitions.json
sed -i 's/^RMQ_IMPORT_TIMEOUT=.*/RMQ_IMPORT_TIMEOUT=60/' /etc/default/rmq-ami

if ! out=$(/usr/local/sbin/rmq-definitions-bootstrap.sh --source=file 2>&1); then
  printf '%s\n' "$out"
  fail "the bootstrap failed"
fi
printf '%s\n' "$out" | sed 's/^/  /'
echo "== after the bootstrap"

users=$(rabbitmqctl -s list_users --formatter json)
jq -e '[.[].user] | sort == ["userA", "userB", "userC"]' <<<"$users" >/dev/null || fail "users: $users"
echo "users: userA userB userC (guest deleted; the optional userAdmin not rendered)"
perms=$(rabbitmqctl -s list_permissions -p demo)
if grep -q '\.\*' <<<"$perms"; then
  fail "a wide-open permission: $perms"
fi
echo "permissions scoped (no .*)"
bindings=$(rabbitmqctl -s list_bindings -p demo source_name destination_name routing_key)
for b in $'orders.events\torders.audit\torders.#' $'orders.events\torders.billing\torders.*.paid' \
  $'orders.dlx\torders.dead-letter\t'; do
  grep -qxF "$b" <<<"$bindings" || fail "binding missing: ${b//$'\t'/ | } in: $bindings"
done
echo "bindings: 3 present (topic x2, dead-letter fanout)"
qtypes=$(rabbitmqctl -s list_queues -p demo name type)
grep -qx $'orders.billing\tquorum' <<<"$qtypes" || fail "orders.billing is not a quorum queue: $qtypes"
grep -qx $'orders.audit\tclassic' <<<"$qtypes" || fail "orders.audit is not classic: $qtypes"
echo "queue types: orders.billing quorum, orders.audit classic"
pols=$(rabbitmqctl -s list_policies -p demo --formatter json)
jq -e 'any(.[]; .name == "orders-length-limit" and (.definition | fromjson? // .)["max-length"] == 100000)' \
  <<<"$pols" >/dev/null || fail "policy orders-length-limit missing: $pols"
echo "policy orders-length-limit present"
test -f /var/lib/rabbitmq/.rmq-bootstrap-done || fail "no done marker"
for u in A B C; do
  rabbitmqctl -q authenticate_user "user$u" "pw$u" >/dev/null || fail "user$u cannot authenticate (rmqdefs hash)"
done
if rabbitmqctl -q authenticate_user userA wrong >/dev/null 2>&1; then
  fail "a wrong password was accepted"
fi
echo "userA/B/C authenticate with the rmqdefs hashes; a wrong password is refused"

# userC: tag monitoring, ^$ on configure/write/read of demo. The management API must show it the
# demo queues (monitoring needs a permission ENTRY on the vhost, not any match: with no entry the
# same call is a 401, probed in phase 005). userA has no management tag: 401.
# Prints "<http status> <sorted names, comma-separated>"; 000 when the listener is not up yet.
mgmt() {
  python3 - "$@" <<'PY'
import base64, json, sys, urllib.error, urllib.request
user, pw, path = sys.argv[1:4]
req = urllib.request.Request("http://127.0.0.1:15672" + path)
req.add_header("Authorization", "Basic " + base64.b64encode(f"{user}:{pw}".encode()).decode())
try:
    with urllib.request.urlopen(req, timeout=10) as r:
        body = json.loads(r.read())
        names = sorted(x.get("name", "") for x in body) if isinstance(body, list) else []
        print(r.status, ",".join(names))
except urllib.error.HTTPError as e:
    print(e.code, "")
except OSError:
    print("000", "")
PY
}
want="200 orders.audit,orders.billing,orders.dead-letter"
# The listing comes from the stats DB: it can be empty for a few seconds after the import.
for _ in $(seq 1 30); do
  got=$(mgmt userC pwC /api/queues/demo)
  if [ "$got" = "$want" ]; then break; fi
  sleep 1
done
[ "$got" = "$want" ] || fail "userC (monitoring) via the management API: got '$got', want '$want'"
got=$(mgmt userA pwA /api/queues/demo)
[ "${got%% *}" = 401 ] || fail "userA (no tags) reached the management API: $got"
echo "management API: userC (monitoring, ^\$ only) lists the demo queues; userA (no tags) gets 401"

out=$(/usr/local/sbin/rmq-definitions-bootstrap.sh --source=file 2>&1)
grep -q "nothing to do" <<<"$out" || fail "the second run was not a no-op"
echo "second run: no-op (marker)"
echo "PASS rabbitmq layer (L2, no systemd)"
