#!/usr/bin/env bash
# Sourced by every in-container scenario (tests/container/in/NN-*.sh): the repository's own
# assertion library plus a few L2 helpers. Runs as root inside prjrmq-l2.
set -euo pipefail
# shellcheck source=scripts/lib.sh
. /w/scripts/lib.sh

# Used by the scenarios that source this file.
# shellcheck disable=SC2034
MNT=/var/lib/rabbitmq
# shellcheck disable=SC2034
MARKER=$MNT/.rmq-bootstrap-done
# shellcheck disable=SC2034
EVIDENCE=/srv/l2-evidence

unit_state() { systemctl show "$1" -p ActiveState --value; }

assert_unit_state() { # <unit> <state>
  assert_eq "$2" "$(unit_state "$1")" "$1 ActiveState"
}

# The journal of the unit's CURRENT run, by its invocation ID. Not `journalctl -b`: in a container
# the boot ID is the host kernel's, so -b spans every container restart (found in L2).
unit_journal() {
  local id
  id=$(systemctl show "$1" -p InvocationID --value)
  [ -n "$id" ] || fail "$1 has no invocation ID (never ran?)"
  journalctl --no-pager -o cat _SYSTEMD_INVOCATION_ID="$id"
}

# Sorted user names, from the broker.
broker_users() {
  local out
  out=$(rabbitmqctl -s list_users --formatter json)
  jq -r '[.[].user] | sort | join(" ")' <<<"$out"
}

# "<http status> <sorted names>" from the management API, as <user>:<password env var>.
mgmt_names() { # <user> <password env var name> <path>
  python3 - "$1" "$2" "$3" <<'PY'
import base64, json, os, sys, urllib.error, urllib.request
user, var, path = sys.argv[1:4]
req = urllib.request.Request("http://127.0.0.1:15672" + path)
cred = f"{user}:{os.environ[var]}".encode()
req.add_header("Authorization", "Basic " + base64.b64encode(cred).decode())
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
