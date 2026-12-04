#!/usr/bin/env bash
# In-bake security checks: run as root ON THE BUILDER after the smoke test. Every check is a
# hard failure. Values worth keeping (the systemd exposure score) go to the evidence directory,
# which the build downloads to build/evidence/<ami name>/.
#
#   sudo env SSH_USERNAME=admin SSH_ALLOWED_CIDRS=10.0.0.0/8,... SSH_PROBE_ALLOWED_ADDR=10.0.0.0 \
#        ./security-checks.sh
#
# SSH_ALLOWED_CIDRS empty means no sshd Match rules (security groups only): the Match probe is
# skipped. SSH_PROBE_DENIED_ADDR defaults to 203.0.113.9 (TEST-NET-3, RFC 5737): an address no
# real allow-list contains.
set -euo pipefail
LIB_TAG=security-checks
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

: "${SSH_USERNAME:?}"
EVIDENCE_DIR=${EVIDENCE_DIR:-/tmp/rmq-evidence}
IMDS=${IMDS:-http://169.254.169.254}
mkdir -p "$EVIDENCE_DIR"

# ── sshd: the effective configuration, as sshd itself computes it ───────────────────────────
check_sshd() {
  local eff
  eff=$(sshd_effective)
  assert_has_line "passwordauthentication no" "$eff" "sshd -T"
  assert_has_line "permitrootlogin no" "$eff" "sshd -T"
  assert_has_line "kbdinteractiveauthentication no" "$eff" "sshd -T"
  assert_has_line "x11forwarding no" "$eff" "sshd -T"
  assert_has_line "maxauthtries 6" "$eff" "sshd -T"
  ok "sshd: no passwords, no root, no keyboard-interactive, no X11, maxauthtries 6"
}

# The Match rules (D-12) behave: the build user's group from an allowed address, nobody from
# anywhere else. Probed with sshd's own matcher (-C), so no real connection is needed.
check_sshd_match() {
  if [ -z "${SSH_ALLOWED_CIDRS:-}" ]; then
    log "SSH_ALLOWED_CIDRS is empty: no Match rules to probe (security groups only)"
    return 0
  fi
  : "${SSH_PROBE_ALLOWED_ADDR:?set from the first allowed CIDR by the build}"
  local denied=${SSH_PROBE_DENIED_ADDR:-203.0.113.9} eff
  eff=$(sshd_effective "user=$SSH_USERNAME,host=probe.invalid,addr=$SSH_PROBE_ALLOWED_ADDR")
  assert_has_line "allowgroups ssh-users" "$eff" "sshd Match from $SSH_PROBE_ALLOWED_ADDR"
  refute_match '^denyusers ' "$eff" "sshd Match from $SSH_PROBE_ALLOWED_ADDR"
  eff=$(sshd_effective "user=$SSH_USERNAME,host=probe.invalid,addr=$denied")
  assert_has_line "denyusers *" "$eff" "sshd Match from $denied"
  ok "sshd Match: ssh-users allowed from $SSH_PROBE_ALLOWED_ADDR, everyone denied from $denied"
}

check_build_user_group() {
  local groups
  groups=$(id -nG "$SSH_USERNAME")
  [[ " $groups " == *" ssh-users "* ]] || fail "$SSH_USERNAME is not in ssh-users ($groups)"
  ok "$SSH_USERNAME is in ssh-users"
}

# ── Nothing secret or per-node is baked ──────────────────────────────────────────────────────
check_no_secrets() {
  local f found
  for f in /etc/rmq-ami/*.json; do
    if [ -e "$f" ]; then
      fail "a definitions payload is baked: $f"
    fi
  done
  assert_file_absent /var/lib/rabbitmq/.erlang.cookie "each node generates its own cookie (D-22)"
  assert_file_absent /root/.erlang.cookie "the CLI's cookie copy"
  assert_file_absent /var/lib/rabbitmq/.rmq-bootstrap-done "the first boot must run the bootstrap"
  # Private keys and certificates outside the CA bundle. authorized_keys and the host keys are
  # removed by final-cleanup (they are needed until then).
  found=$(find /root /home /etc -xdev \( -path /etc/ssl -o -path /etc/ca-certificates \) -prune -o \
    -type f \( -name '*.pem' -o -name '*.key' -o -name 'id_rsa*' -o -name 'id_ecdsa*' -o -name 'id_ed25519*' \) \
    -print)
  if [ -n "$found" ]; then
    fail "key material baked: ${found//$'\n'/, }"
  fi
  ok "no payload, cookie, marker or private key in the image"
}

# ── The broker: enabled, stopped, sandboxed, management on loopback ──────────────────────────
check_units() {
  local unit
  for unit in rabbitmq-server rmq-data-volume rmq-definitions-bootstrap; do
    "${SYSTEMCTL:-systemctl}" is-enabled --quiet "$unit" || fail "$unit is not enabled"
  done
  if "${SYSTEMCTL:-systemctl}" is-active --quiet rabbitmq-server; then
    fail "rabbitmq-server is running; the image must have it stopped"
  fi
  assert_unit_property rabbitmq-server NoNewPrivileges yes
  assert_unit_property rabbitmq-server ProtectSystem full
  assert_unit_property rabbitmq-server PrivateTmp yes
  assert_unit_property rabbitmq-server PrivateDevices yes
  # The exposure score is evidence, not a gate: record it (D-21; the number is compared in L2/L3).
  "${SYSTEMD_ANALYZE:-systemd-analyze}" security --no-pager rabbitmq-server >"$EVIDENCE_DIR/systemd-security.txt" 2>&1 || true
  ok "units enabled; broker stopped; sandbox drop-in in effect"
}

check_management_loopback() {
  local conf
  conf=$(cat "${RABBITMQ_CONF:-/etc/rabbitmq/rabbitmq.conf}")
  assert_has_line "management.tcp.ip = 127.0.0.1" "$conf" "rabbitmq.conf"
  refute_match '^management\.(tcp|ssl)\.ip *= *(0\.0\.0\.0|::)' "$conf" "rabbitmq.conf"
  ok "management bound to loopback (the listener itself was checked by the smoke test)"
}

# ── Package policy (immutable image: no self-updating, no mail, no scheduler) ────────────────
check_packages() {
  local pat
  for pat in 'exim4*' 'postfix*' unattended-upgrades at; do
    if pkg_installed "$pat"; then
      fail "package $pat is installed"
    fi
  done
  # No compiler toolchain (D-17). Exact names and gcc-NN only: gcc-NN-base is a runtime library
  # every Debian system has, and must not match.
  for pat in gcc 'gcc-[0-9][0-9]' g++ 'g++-[0-9][0-9]' clang build-essential; do
    if pkg_installed "$pat"; then
      fail "compiler package $pat is installed"
    fi
  done
  ok "no MTA, no unattended-upgrades, no at, no compilers"
}

# ── IMDSv2 only (the launch template enforces it; the builder must show the same) ───────────
check_imdsv2() {
  local token code
  token=$("${CURL:-curl}" -fsS --max-time 2 -X PUT "$IMDS/latest/api/token" \
    -H 'X-aws-ec2-metadata-token-ttl-seconds: 60') || fail "no IMDSv2 token"
  [ -n "$token" ] || fail "empty IMDSv2 token"
  code=$("${CURL:-curl}" -sS --max-time 2 -o /dev/null -w '%{http_code}' "$IMDS/latest/meta-data/instance-id" || true)
  assert_eq 401 "$code" "token-less IMDS request (IMDSv1 must be off)"
  ok "IMDSv2 required"
}

main() {
  check_sshd
  check_sshd_match
  check_build_user_group
  check_no_secrets
  check_units
  check_management_loopback
  check_packages
  check_imdsv2
  echo "=== security checks passed ==="
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
