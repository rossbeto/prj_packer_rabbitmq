#!/usr/bin/env bash
# Re-apply on a running node (D-45: the SSM document runs exactly this). The payload now has a
# new hash for userB (rmqdefs render with a new password; `rmqdefs diff` shows only
# "password rotated"). After --force the new password works and the old one does not.
set -euo pipefail
LIB_TAG=l2-reapply
# shellcheck source=tests/container/in/lib-l2.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib-l2.sh"
: "${USERB_PASSWORD:?}" "${USERB_PASSWORD_NEW:?}"

/usr/local/sbin/rmq-definitions-bootstrap.sh --force --source=file
rabbitmqctl -q authenticate_user userB "$USERB_PASSWORD_NEW" >/dev/null || fail "the new userB password is refused"
if rabbitmqctl -q authenticate_user userB "$USERB_PASSWORD" >/dev/null 2>&1; then
  fail "the old userB password still works"
fi
assert_eq "userA userB userC" "$(broker_users)" "users after the re-apply"
# The payload is a break-glass file: it must not stay on the node.
rm -f /etc/rmq-ami/definitions.json
ok "re-apply rotated userB; users unchanged; payload removed"
