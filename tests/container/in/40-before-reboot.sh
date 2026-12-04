#!/usr/bin/env bash
# Before boot 4: remember what must survive a reboot (L-16: a reboot never reformats).
set -euo pipefail
LIB_TAG=l2-before-reboot
# shellcheck source=tests/container/in/lib-l2.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib-l2.sh"

blkid -s UUID -o value "$(findmnt -no SOURCE "$MNT")" >/srv/l2-uuid
echo "canary-$(date +%s)" >"$MNT/.l2-canary"
cp "$MNT/.l2-canary" /srv/l2-canary
broker_users >/srv/l2-users
stat -c %Y "$MARKER" >/srv/l2-marker-mtime
ok "recorded: UUID $(cat /srv/l2-uuid), canary, users, marker time"
