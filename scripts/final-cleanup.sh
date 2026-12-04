#!/usr/bin/env bash
# The LAST provisioner of the bake (tests/policy/test_build_order.py enforces it). Removes every
# per-build identity, so two nodes from this AMI share none (L-12): the builder's SSH key, the
# host keys, cloud-init's state, the machine-id, shell history, logs, apt lists and temp files.
#
#   sudo env SSH_USERNAME=admin SSH_BUILD_CIDRS=198.51.100.7/32,... ./final-cleanup.sh
#
# It runs over the SSH session it is about to orphan: removing authorized_keys and host keys
# does not drop an established connection, and nothing after it needs a new one (Packer only
# stops the instance through the EC2 API). Nothing here may fail half-way silently: strict mode.
#
# CLEANUP_ROOT is the test seam (bats runs the whole script inside a temp dir): every path is
# prefixed with it. Production leaves it empty.
set -euo pipefail
LIB_TAG=final-cleanup
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

: "${SSH_USERNAME:?}"
R=${CLEANUP_ROOT:-}
CLOUD_INIT=${CLOUD_INIT:-cloud-init}
JOURNALCTL=${JOURNALCTL:-journalctl}
SSHD=${SSHD:-sshd}

# Remove the build-only source ranges (D-12 fallback 1) from every "Match Address" line of the
# given sshd_config, in both forms the hardening role renders: "cidr" in the allow block and
# "!cidr" in the deny block. Literal comparison (awk, no regex), so dots and slashes are safe.
strip_build_cidrs() { # <sshd_config> <comma-separated cidrs>
  local cfg=$1 cidrs=$2 tmp
  tmp=$(mktemp "$cfg.XXXXXX")
  awk -v drop="$cidrs" '
    BEGIN { n = split(drop, d, ","); for (i = 1; i <= n; i++) if (d[i] != "") { gone[d[i]] = 1; gone["!" d[i]] = 1 } }
    $1 == "Match" && $2 == "Address" {
      m = split($3, a, ","); out = ""
      for (i = 1; i <= m; i++) if (!(a[i] in gone)) out = out (out == "" ? "" : ",") a[i]
      sub(/[^[:space:]]+$/, out)
    }
    { print }
  ' "$cfg" >"$tmp"
  chmod --reference="$cfg" "$tmp"
  mv "$tmp" "$cfg"
}

# Assert that no build CIDR is left anywhere in the file (captured, then counted: L-01).
assert_build_cidrs_gone() { # <sshd_config> <comma-separated cidrs>
  local cfg=$1 cidr text n
  text=$(cat "$cfg")
  IFS=, read -ra list <<<"$2"
  for cidr in "${list[@]}"; do
    [ -n "$cidr" ] || continue
    n=$(grep -cF -- "$cidr" <<<"$text" || true)
    assert_eq 0 "$n" "build CIDR $cidr left in $cfg"
  done
}

reset_identity() {
  # cloud-init state, its logs and the seed: the node's first boot runs cloud-init again (new
  # host keys, the default user's key from the launch key pair). --machine-id where supported
  # (cloud-init >= 23.x): /etc/machine-id becomes "uninitialized", systemd's first-boot marker.
  local help
  help=$("$CLOUD_INIT" clean --help 2>&1 || true)
  if [[ $help == *--machine-id* ]]; then
    "$CLOUD_INIT" clean --logs --seed --machine-id
  else
    "$CLOUD_INIT" clean --logs --seed
    : >"$R/etc/machine-id"
  fi
  # A separate D-Bus copy only if it is a real file (on Debian it is usually a link to it).
  if [ -f "$R/var/lib/dbus/machine-id" ] && [ ! -L "$R/var/lib/dbus/machine-id" ]; then
    rm -f "$R/var/lib/dbus/machine-id"
  fi
  rm -rf "$R/home/$SSH_USERNAME/.ssh" "$R/root/.ssh"
  rm -f "$R"/etc/ssh/ssh_host_*
  log "cloud-init state, machine-id, SSH keys and host keys removed"
}

drop_build_cidrs() {
  local cfg=$R/etc/ssh/sshd_config
  if [ -z "${SSH_BUILD_CIDRS:-}" ]; then
    return 0
  fi
  strip_build_cidrs "$cfg" "$SSH_BUILD_CIDRS"
  assert_build_cidrs_gone "$cfg" "$SSH_BUILD_CIDRS"
  # The file must still parse. -t needs host keys, which are gone by now: point it at a
  # throw-away one (OpenSSH checks the syntax, not this key's identity).
  local k
  k=$(mktemp -d)
  ssh-keygen -q -t ed25519 -N '' -f "$k/hk" >/dev/null
  "$SSHD" -t -f "$cfg" -h "$k/hk"
  rm -rf "$k"
  log "build-only SSH source ranges removed from sshd_config: $SSH_BUILD_CIDRS"
}

scrub_files() {
  rm -rf "$R"/tmp/* "$R"/tmp/.[!.]* "$R"/var/tmp/* "$R"/var/lib/apt/lists/*
  rm -f "$R/root/.bash_history" "$R/home/$SSH_USERNAME/.bash_history"
  # Logs: rotated copies go, the live files are emptied (wtmp/btmp/lastlog hold the build logins).
  find "$R/var/log" -path "$R/var/log/journal" -prune -o -type f \
    \( -name '*.gz' -o -name '*.[0-9]' -o -name '*.old' \) -print0 | xargs -0r rm -f
  find "$R/var/log" -path "$R/var/log/journal" -prune -o -type f -print0 | xargs -0r truncate -s0
  "$JOURNALCTL" --rotate
  "$JOURNALCTL" --vacuum-time=1s
  log "temp files, apt lists, history and logs removed"
}

main() {
  # Build CIDRs first: drop_build_cidrs needs a working ssh-keygen and /tmp.
  drop_build_cidrs
  reset_identity
  scrub_files
  sync
  echo "=== final cleanup done ==="
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
