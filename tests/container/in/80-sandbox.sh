#!/usr/bin/env bash
# The systemd sandbox drop-in (D-21, U-V27, U-V32): the broker has run under it for three boots
# (the earlier scenarios), and its exposure score is lower with it than without it. Both
# numbers are evidence (build/l2/evidence/).
set -euo pipefail
LIB_TAG=l2-sandbox
# shellcheck source=tests/container/in/lib-l2.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib-l2.sh"

dropin=/etc/systemd/system/rabbitmq-server.service.d/20-hardening.conf
[ -f "$dropin" ] || fail "no hardening drop-in at $dropin"
assert_unit_state rabbitmq-server active
assert_unit_property rabbitmq-server ProtectSystem full
assert_unit_property rabbitmq-server PrivateDevices yes

score() { # the "Overall exposure level" number
  local out
  out=$(systemd-analyze security --no-pager rabbitmq-server 2>&1)
  printf '%s\n' "$out" >"$EVIDENCE/systemd-security-$1.txt"
  sed -n 's/.*Overall exposure level for rabbitmq-server.service: \([0-9.]*\).*/\1/p' <<<"$out"
}
with=$(score with-dropin)
mv "$dropin" /root/hardening.conf.off
systemctl daemon-reload
without=$(score without-dropin)
mv /root/hardening.conf.off "$dropin"
systemctl daemon-reload
[ -n "$with" ] && [ -n "$without" ] || fail "no exposure score ($with / $without)"
printf 'with %s\nwithout %s\n' "$with" "$without" >"$EVIDENCE/systemd-security-scores.txt"
lower=$(python3 -c "import sys; print(float(sys.argv[1]) < float(sys.argv[2]))" "$with" "$without")
assert_eq True "$lower" "exposure with the drop-in ($with) lower than without ($without)"
ok "broker runs sandboxed; exposure $without -> $with with the drop-in (U-V27, U-V32)"
