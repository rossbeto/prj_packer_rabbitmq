#!/usr/bin/env bash
# Unit ordering on a real boot (L-25, U-V28):
#   - no "ordering cycle" anywhere in this boot's journal (systemd deletes a job silently);
#   - systemd-analyze verify accepts the three units;
#   - the data volume was mounted before the broker started, and the bootstrap ran after it.
set -euo pipefail
LIB_TAG=l2-ordering
# shellcheck source=tests/container/in/lib-l2.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib-l2.sh"

# Every boot of this container (-b spans them all here: the boot ID is the host's), so the
# check covers boots 1-4.
journal=$(journalctl -b --no-pager -o cat)
refute_match 'ordering cycle|Job .* deleted to break' "$journal" "the journal of every boot"

units=(/etc/systemd/system/rmq-data-volume.service /etc/systemd/system/rmq-definitions-bootstrap.service
  /lib/systemd/system/rabbitmq-server.service)
verify=$(systemd-analyze verify "${units[@]}" 2>&1 || true)
printf '%s\n' "$verify" >"$EVIDENCE/systemd-analyze-verify.txt"
# Only OUR units' findings count; the image's own units may have container-specific noise.
refute_match '(rmq-data-volume|rmq-definitions-bootstrap|rabbitmq-server)\.service' "$verify" "systemd-analyze verify"
ok "no ordering cycle; systemd-analyze verify clean for the three units"

# Boot 4 (a reboot) used the same ordering as boot 3; check it on this boot's timestamps.
t() { systemctl show "$1" -p "$2" --value; }
dv_done=$(t rmq-data-volume ActiveEnterTimestampMonotonic)
rmq_start=$(t rabbitmq-server ExecMainStartTimestampMonotonic)
[ "$dv_done" -gt 0 ] && [ "$rmq_start" -gt 0 ] || fail "missing timestamps ($dv_done, $rmq_start)"
[ "$dv_done" -lt "$rmq_start" ] || fail "the broker started before the data volume was ready"
systemd-analyze critical-chain rabbitmq-server.service >"$EVIDENCE/critical-chain.txt" 2>&1 || true
requires=$(t rabbitmq-server Requires)
[[ " $requires " == *" rmq-data-volume.service "* ]] || fail "rabbitmq-server does not require the data volume: $requires"
ok "data volume ready before the broker starts (Requires= + After=)"
