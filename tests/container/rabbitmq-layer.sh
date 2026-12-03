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

# Real hashes, computed the way RabbitMQ does: base64(salt4 + sha256(salt4 + password)).
hash() {
  python3 -c 'import base64,hashlib,os,sys; s=os.urandom(4); print(base64.b64encode(s+hashlib.sha256(s+sys.argv[1].encode()).digest()).decode())' "$1"
}
mkdir -p /etc/rmq-ami
jq --arg a "$(hash pwA)" --arg b "$(hash pwB)" \
  '.users[0].password_hash = $a | .users[1].password_hash = $b' \
  /w/tests/bats/fixtures/definitions-demo.json >/etc/rmq-ami/definitions.json
sed -i 's/^RMQ_IMPORT_TIMEOUT=.*/RMQ_IMPORT_TIMEOUT=60/' /etc/default/rmq-ami

if ! out=$(/usr/local/sbin/rmq-definitions-bootstrap.sh --source=file 2>&1); then
  printf '%s\n' "$out"
  fail "the bootstrap failed"
fi
printf '%s\n' "$out" | sed 's/^/  /'
echo "== after the bootstrap"

users=$(rabbitmqctl -s list_users --formatter json)
jq -e '[.[].user] | sort == ["userA", "userB"]' <<<"$users" >/dev/null || fail "users: $users"
echo "users: userA userB (guest deleted)"
perms=$(rabbitmqctl -s list_permissions -p demo)
if grep -q '\.\*' <<<"$perms"; then
  fail "a wide-open permission: $perms"
fi
echo "permissions scoped (no .*)"
bindings=$(rabbitmqctl -s list_bindings -p demo source_name destination_name routing_key)
grep -q $'^orders.events\torders.audit\t#$' <<<"$bindings" || fail "the binding is missing: $bindings"
echo "binding orders.events -> orders.audit present"
test -f /var/lib/rabbitmq/.rmq-bootstrap-done || fail "no done marker"
rabbitmqctl -q authenticate_user userA pwA >/dev/null || fail "userA cannot authenticate"
if rabbitmqctl -q authenticate_user userA wrong >/dev/null 2>&1; then
  fail "a wrong password was accepted"
fi
echo "userA authenticates with its password; a wrong one is refused"

out=$(/usr/local/sbin/rmq-definitions-bootstrap.sh --source=file 2>&1)
grep -q "nothing to do" <<<"$out" || fail "the second run was not a no-op"
echo "second run: no-op (marker)"
echo "PASS rabbitmq layer (L2, no systemd)"
