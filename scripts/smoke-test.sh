#!/usr/bin/env bash
# In-bake smoke test: runs as root ON THE BUILDER, after the RabbitMQ layer, so a broken image
# fails the build instead of the fleet. Ported from the reference RabbitMQ image's smoke test
# (sections 1-5, 8, 9; its app-specific topology replaced by a generic one) plus the base
# image's OS checks.
#
#   sudo env RABBITMQ_VERSION=... ERLANG_VERSION=... ./smoke-test.sh
#
# SKIP_AWS_CHECKS=1 skips the AWS CLI and SSM agent checks: for the L2 container only
# (tests/container), which has neither. The bake never sets it.
#
# Uses curl against the management HTTP API (rabbitmqadmin is not installed on Debian). guest
# still exists during the bake (loopback only); the bootstrap in section 8 deletes it, so
# nothing after section 8 may use guest.
# Leaves the image as it found it: broker stopped, no mnesia, cookie, marker, payload or logs.
set -euo pipefail
LIB_TAG=smoke-test
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

API=http://127.0.0.1:15672/api
AUTH=(-u guest:guest) # an array: two curl arguments, safe if a credential ever has a space
SBIN=/usr/local/sbin
MNT=/var/lib/rabbitmq
PAYLOAD=/etc/rmq-ami/definitions.json

api() { # <method> <path> [json body]
  local args=(-fsS "${AUTH[@]}" -X "$1" "$API$2")
  if [ "$#" -gt 2 ]; then
    args+=(-H 'content-type: application/json' -d "$3")
  fi
  curl "${args[@]}"
}

# ── 1. Versions are what was asked for ───────────────────────────────────────────────────────
versions=$(cat /etc/rmq-ami/versions)
log "versions: ${versions//$'\n'/; }"
if [ -n "${RABBITMQ_VERSION:-}" ]; then
  assert_has_line "rabbitmq-server $RABBITMQ_VERSION" "$versions" "/etc/rmq-ami/versions"
fi
if [ -n "${ERLANG_VERSION:-}" ]; then
  assert_has_line "erlang-base $ERLANG_VERSION" "$versions" "/etc/rmq-ami/versions"
fi
held=$(apt-mark showhold)
assert_has_line rabbitmq-server "$held" "held packages"
assert_has_line erlang-base "$held" "held packages"
cli_version=$(rabbitmqctl version)
[[ $cli_version == 4.* ]] || fail "expected RabbitMQ 4.x, got '$cli_version'"
ok "versions pinned and held (RabbitMQ $cli_version)"

# ── 2. Enabled but not running; no ordering against cloud-init; no payload baked ────────────
for unit in rabbitmq-server rmq-data-volume rmq-definitions-bootstrap; do
  systemctl is-enabled --quiet "$unit" || fail "$unit is not enabled"
done
# NOT `! systemctl is-active`: a `!`-inverted command is exempt from errexit (L-03).
if systemctl is-active --quiet rabbitmq-server; then
  fail "rabbitmq-server is running in the image; it must be enabled but stopped"
fi
# The DIRECTIVES only: the unit explains both failure modes in comments, and a grep over the
# whole file would match its own explanation (a false pass seen in the reference).
directives=$(grep -vE '^[[:space:]]*(#|;|$)' /etc/systemd/system/rmq-definitions-bootstrap.service)
# After=cloud-final.service: cloud-final is After=multi-user.target, which this unit is
# WantedBy, so the three form an ordering cycle and systemd silently deletes this job at boot.
refute_match 'After=.*cloud-(final|init|config)' "$directives" "bootstrap unit ordering (L-25)"
# Waiting for cloud-init inside the unit turns that cycle into a boot-time deadlock instead.
refute_match 'cloud-init status --wait' "$directives" "bootstrap unit waits for cloud-init"
tss=$(sed -n 's/^TimeoutStartSec=\([0-9]\+\)$/\1/p' <<<"$directives")
if [ -z "$tss" ] || [ "$tss" -gt 300 ]; then
  fail "bootstrap TimeoutStartSec=${tss:-unset}; must be set and <= 300 s"
fi
assert_file_absent "$PAYLOAD" "a definitions payload is never baked (it carries password hashes)"
ok "units enabled and stopped; no cloud-init ordering; TimeoutStartSec=${tss}s; no payload"

# ── 3. Config sanity: the modern file, no classic file ──────────────────────────────────────
conf=$(cat /etc/rabbitmq/rabbitmq.conf)
assert_has_line 'disk_free_limit.absolute = 2GB' "$conf" rabbitmq.conf
assert_has_line 'management.tcp.ip = 127.0.0.1' "$conf" rabbitmq.conf
assert_file_absent /etc/rabbitmq/rabbitmq.config "the classic config would be read too"
plugins=$(cat /etc/rabbitmq/enabled_plugins)
[[ $plugins == *rabbitmq_management* ]] || fail "rabbitmq_management is not enabled"
ok "rabbitmq.conf as shipped"

# ── 4. The OS works (from the base image's smoke test) ──────────────────────────────────────
# apt end to end: sources, signatures and dpkg. The lists are removed again by final-cleanup.
apt-get update -qq
apt-get install -y -qq --no-install-recommends hello >/dev/null
apt-get purge -y -qq hello >/dev/null
if [ "${SKIP_AWS_CHECKS:-0}" = 1 ]; then
  log "SKIP_AWS_CHECKS=1: AWS CLI and SSM agent not checked (L2 container)"
else
  aws --version
  systemctl is-enabled --quiet amazon-ssm-agent || fail "amazon-ssm-agent is not enabled"
fi
# `mount -a` must not double-mount /dev: if /dev's fstab source does not match mountinfo, mount -a
# adds a second devtmpfs over /dev, shadows /dev/pts and leaves the host unable to allocate a
# pty (no SSH sessions, no SSM shell). Safe here: /dev is not captured in the AMI.
mount -a
dev_mounts=$(awk '$5 == "/dev"' /proc/self/mountinfo)
assert_eq 1 "$(grep -c . <<<"$dev_mounts")" "mounts on /dev after mount -a"
assert_eq devpts "$(findmnt -no FSTYPE /dev/pts)" "/dev/pts filesystem"
python3 -c 'import os; m, s = os.openpty(); print("pty ok:", os.ttyname(s))'
ok "apt, mount -a and pty (AWS CLI and SSM agent unless skipped)"

# ── 5. Data volume: format, mount, never reformat, never the root disk ──────────────────────
# The builder has a second volume (launch_block_device_mappings at data_device_name; not part
# of the AMI), so this exercises the real format-and-mount path.
"$SBIN/rmq-data-volume.sh"
lsblk
if mountpoint -q "$MNT"; then
  findmnt "$MNT"
  label=$(blkid -L rabbitmq-data) || fail "no filesystem labelled rabbitmq-data"
  log "data volume: $label"
  opts=$(findmnt -no OPTIONS "$MNT")
  for o in nodev nosuid noexec; do
    [[ ",$opts," == *",$o,"* ]] || fail "data mount lacks $o: $opts"
  done
  # THE GUARD (L-16): a second run must not reformat. Canary, re-run, read back.
  echo canary >"$MNT/.canary"
  "$SBIN/rmq-data-volume.sh"
  assert_eq canary "$(cat "$MNT/.canary")" "canary after a re-run"
  rm -f "$MNT/.canary"
  ok "data volume mounted ($opts); a re-run did not reformat"
else
  log "WARNING: no data volume on the builder; the mount path is not exercised"
fi

# The root disk must NEVER be chosen (L-14). On Nitro the by-id glob matches the root volume
# too; the builder always has a data volume, so that branch is unreachable here: hand the script
# the root disk explicitly. Its own resolve_root_disk is the one under test, sourced.
root_disk=$(
  # shellcheck source=/dev/null
  . "$SBIN/rmq-data-volume.sh"
  resolve_root_disk
  # shellcheck disable=SC2153 # set by resolve_root_disk, from the sourced script
  echo "$ROOT_DISK"
)
if [ ! -b "$root_disk" ]; then
  # Only in a container (overlay root): there is no root DISK to hand over. Never on EC2.
  log "the root filesystem is not on a block device ($root_disk): root-disk refusal not exercised"
else
  log "negative test: handing the data-volume script the root disk $root_disk"
  was_mounted=false
  if mountpoint -q "$MNT"; then
    was_mounted=true
    umount "$MNT" # nothing holds it yet: the broker starts in section 6
  fi
  refusal=$(RMQ_DATA_DEFAULTS_FILE=/dev/null RMQ_DATA_WAIT_SECONDS=0 "$SBIN/rmq-data-volume.sh" "$root_disk" 2>&1)
  printf '%s\n' "$refusal"
  if mountpoint -q "$MNT"; then
    fail "the script mounted something after being handed the root disk"
  fi
  [[ $refusal == *"root disk"* ]] || fail "expected a root-disk refusal"
  if $was_mounted; then
    "$SBIN/rmq-data-volume.sh"
    mountpoint -q "$MNT" || fail "the data volume did not remount"
  fi
  ok "the root disk was refused"
fi

# ── 6. The broker serves (management on loopback only) ──────────────────────────────────────
systemctl start rabbitmq-server
timeout 120 rabbitmq-diagnostics -q check_running
# NOT check_port_connectivity: it connects to every listener through the node's HOSTNAME, and
# management is bound to 127.0.0.1 on purpose, so it always fails (found in L2, phase 007). A
# listener check per port, plus the bind-address check below.
rabbitmq-diagnostics -q check_port_listener 5672
rabbitmq-diagnostics -q check_port_listener 15672
# A disk or memory alarm blocks every publisher: the round trip below would hang, not fail.
rabbitmq-diagnostics -q check_local_alarms || fail "the broker is in an alarm (disk_free_limit 2GB: is the data volume big enough?)"
enabled=$(rabbitmq-plugins -s list -e)
[[ $enabled == *rabbitmq_management* ]] || fail "management plugin not running: $enabled"
api_up() { api GET /overview >/dev/null 2>&1; }
wait_until 30 2 api_up || fail "the management API did not answer"
overview=$(api GET /overview)
[[ $overview == *'"rabbitmq_version":"4'* ]] || fail "the API reports no 4.x version"
listen=$(ss -ltnH)
[[ $listen == *"127.0.0.1:15672 "* ]] || fail "management is not on 127.0.0.1:15672"
refute_match '(0\.0\.0\.0|\*|\[::\]):15672 ' "$listen" "management listener"
ok "broker running; management API on 127.0.0.1:15672 only"

# ── 7. Round trip through a topology like the demo one ──────────────────────────────────────
# A durable topic exchange, a durable queue with x-message-ttl, a binding, a persistent publish
# and a get. A mismatch would otherwise surface only when the first client connects.
api PUT /exchanges/%2F/smoke.events '{"type":"topic","durable":true}'
api PUT /queues/%2F/smoke.audit '{"durable":true,"arguments":{"x-message-ttl":7200000}}'
api POST /bindings/%2F/e/smoke.events/q/smoke.audit '{"routing_key":"orders.#"}'
published=$(api POST /exchanges/%2F/smoke.events/publish \
  '{"properties":{"delivery_mode":2},"routing_key":"orders.created","payload":"smoke-hello","payload_encoding":"string"}')
[[ $published == *'"routed":true'* ]] || fail "the message was not routed: $published"
got=$(api POST /queues/%2F/smoke.audit/get '{"count":1,"ackmode":"ack_requeue_false","encoding":"auto"}')
[[ $got == *smoke-hello* ]] || fail "the message did not come back: $got"
qdef=$(api GET /queues/%2F/smoke.audit)
[[ $qdef == *'"x-message-ttl":7200000'* ]] || fail "the queue lost its TTL argument"
api DELETE /queues/%2F/smoke.audit
api DELETE /exchanges/%2F/smoke.events
ok "topic exchange -> TTL queue round trip"

# ── 8. The bootstrap imports a BARE definitions document (L-29) ──────────────────────────────
# The `rabbitmqctl export_definitions` shape, into a NON-default vhost: the reference waited
# for the import by name in vhost / only and timed out for any other (found in phase 004).
# A real sha256 hash, generated here: the account exists only on this throwaway builder.
probe_hash=$(python3 - <<'PY'
import base64, hashlib, os
salt = os.urandom(4)
print(base64.b64encode(salt + hashlib.sha256(salt + b"probe-not-a-credential").digest()).decode())
PY
)
mkdir -p /etc/rmq-ami
umask 077
cat >"$PAYLOAD" <<JSON
{
  "vhosts": [{"name": "probe-vh"}],
  "users": [{"name": "bootstrap-probe", "password_hash": "$probe_hash",
             "hashing_algorithm": "rabbit_password_hashing_sha256", "tags": []}],
  "permissions": [{"user": "bootstrap-probe", "vhost": "probe-vh",
                   "configure": "probe-.*", "write": "probe-.*", "read": "probe-.*"}],
  "exchanges": [{"name": "probe-x", "vhost": "probe-vh", "type": "topic",
                 "durable": true, "auto_delete": false, "internal": false, "arguments": {}}],
  "queues": [{"name": "probe-q", "vhost": "probe-vh", "durable": true,
              "auto_delete": false, "arguments": {"x-message-ttl": 7200000}}],
  "bindings": [{"source": "probe-x", "vhost": "probe-vh", "destination": "probe-q",
                "destination_type": "queue", "routing_key": "probe.#", "arguments": {}}]
}
JSON
umask 022
"$SBIN/rmq-definitions-bootstrap.sh" --source=file --force
rm -f "$PAYLOAD" # on the ROOT volume: it would be baked otherwise

exchanges=$(rabbitmqctl -s list_exchanges -p probe-vh name)
assert_has_line probe-x "$exchanges" "imported exchanges"
queues=$(rabbitmqctl -s list_queues -p probe-vh name)
assert_has_line probe-q "$queues" "imported queues"
bindings=$(rabbitmqctl -s list_bindings -p probe-vh source_name destination_name routing_key)
assert_has_line $'probe-x\tprobe-q\tprobe.#' "$bindings" "imported bindings"
# Permissions from permissions[], never wide-open defaults: the privilege-escalation half.
perms=$(rabbitmqctl -s list_permissions -p probe-vh)
assert_has_line $'bootstrap-probe\tprobe-.*\tprobe-.*\tprobe-.*' "$perms" "imported permissions"
refute_match $'(^|\t)\\.\\*(\t|$)' "$perms" "wide-open permissions"
users=$(rabbitmqctl -s list_users)
refute_match '^guest([[:space:]]|$)' "$users" "guest must be deleted once another account exists"
grep -q '^bootstrap-probe' <<<"$users" || fail "user bootstrap-probe was not imported"
ok "bare definitions imported into probe-vh: topology, user, scoped permissions; guest deleted"

# ── 9. Leave the image pristine ──────────────────────────────────────────────────────────────
systemctl stop rabbitmq-server
if mountpoint -q "$MNT"; then
  umount "$MNT"
fi
# The broker wrote to the data volume (now unmounted), but anything that reached the root disk
# goes: mnesia, the node's cookie (and root's, written by the CLI), the bootstrap marker, logs.
rm -rf "${MNT:?}/mnesia" "$MNT/.erlang.cookie" "$MNT/.rmq-bootstrap-done" /root/.erlang.cookie
find /var/log/rabbitmq -mindepth 1 -delete
assert_file_absent "$PAYLOAD" "payload removed"
ok "image left pristine"
echo "=== smoke test passed ==="
