#!/usr/bin/env bats
# scripts/security-checks.sh, sourced: each check against stubbed sshd, systemctl, dpkg-query,
# id and curl. check_no_secrets reads the real /root, /home and /etc: it runs in L2 (phase 007).

# Stub bodies are single-quoted on purpose: they expand when the stub runs, not here.
# shellcheck disable=SC2016
load test_helper

GOOD_SSHD='passwordauthentication no
permitrootlogin no
kbdinteractiveauthentication no
x11forwarding no
maxauthtries 6'

setup() {
  init_stubs
  export SSH_USERNAME=admin EVIDENCE_DIR="$BATS_TEST_TMPDIR/evidence"
  export FAKE_SSHD="$GOOD_SSHD"
  # sshd -T -C ...addr=X: the Match result for X, as the hardening role renders it.
  make_stub SSHD sshd '
printf "%s\n" "$FAKE_SSHD"
case "${3:-}" in
  *addr=10.*) echo "allowgroups ssh-users" ;;
  *addr=*) echo "denyusers *" ;;
esac'
  # shellcheck source=/dev/null
  . "$REPO_ROOT/scripts/security-checks.sh"
}

@test "sshd: the hardened effective config passes" {
  run check_sshd
  assert_success
}

@test "sshd: each weakened setting fails on its own" {
  for bad in "passwordauthentication yes" "permitrootlogin prohibit-password" \
    "kbdinteractiveauthentication yes" "x11forwarding yes" "maxauthtries 10"; do
    key=${bad%% *}
    FAKE_SSHD="$(grep -v "^$key " <<<"$GOOD_SSHD")
$bad"
    export FAKE_SSHD
    run check_sshd
    assert_failure
    assert_output --partial "no line '$key "
  done
}

@test "sshd Match: allowed from the allowed range, denied from TEST-NET-3" {
  SSH_ALLOWED_CIDRS=10.0.0.0/8 SSH_PROBE_ALLOWED_ADDR=10.0.0.0 run check_sshd_match
  assert_success
  run cat "$STUB_BIN/sshd.calls"
  assert_output $'-T -C user=admin,host=probe.invalid,addr=10.0.0.0\n-T -C user=admin,host=probe.invalid,addr=203.0.113.9'
}

@test "sshd Match: fails when the allowed address is denied too" {
  SSH_ALLOWED_CIDRS=172.16.0.0/12 SSH_PROBE_ALLOWED_ADDR=172.16.0.0 run check_sshd_match
  assert_failure
  assert_output --partial "allowgroups ssh-users"
}

@test "sshd Match: fails when the outside address is not denied" {
  make_stub SSHD sshd 'echo "allowgroups ssh-users"'
  SSH_ALLOWED_CIDRS=10.0.0.0/8 SSH_PROBE_ALLOWED_ADDR=10.0.0.0 run check_sshd_match
  assert_failure
  assert_output --partial "denyusers *"
}

@test "sshd Match: skipped without allowed ranges (security groups only)" {
  SSH_ALLOWED_CIDRS="" run check_sshd_match
  assert_success
  assert_output --partial "no Match rules"
  assert_file_not_exists "$STUB_BIN/sshd.calls"
}

@test "the build user must be in ssh-users" {
  make_stub _ id 'echo "admin adm sudo ssh-users"'
  export PATH="$STUB_BIN:$PATH"
  run check_build_user_group
  assert_success
  make_stub _ id 'echo "admin adm sudo ssh-users-old"'
  run check_build_user_group
  assert_failure
}

@test "units: enabled, stopped and sandboxed passes; the exposure score is recorded" {
  mkdir -p "$EVIDENCE_DIR"
  make_stub SYSTEMCTL systemctl '
case "$1" in
  is-enabled) exit 0 ;;
  is-active) exit 3 ;;
  show) case "$4" in NoNewPrivileges | PrivateTmp | PrivateDevices) echo yes ;; ProtectSystem) echo full ;; esac ;;
esac'
  make_stub SYSTEMD_ANALYZE systemd-analyze 'echo "Overall exposure level for rabbitmq-server.service: 4.2 OK"'
  run check_units
  assert_success
  run cat "$EVIDENCE_DIR/systemd-security.txt"
  assert_output --partial "exposure level"
}

@test "units: a running broker fails" {
  make_stub SYSTEMCTL systemctl 'case "$1" in is-enabled | is-active) exit 0 ;; esac'
  run check_units
  assert_failure
  assert_output --partial "is running"
}

@test "units: a missing sandbox directive fails" {
  make_stub SYSTEMCTL systemctl '
case "$1" in
  is-enabled) exit 0 ;;
  is-active) exit 3 ;;
  show) case "$4" in ProtectSystem) echo no ;; *) echo yes ;; esac ;;
esac'
  run check_units
  assert_failure
  assert_output --partial "rabbitmq-server ProtectSystem: expected 'full', got 'no'"
}

@test "management: loopback passes; a wildcard bind fails" {
  export RABBITMQ_CONF="$BATS_TEST_TMPDIR/rabbitmq.conf"
  printf 'management.tcp.ip = 127.0.0.1\nmanagement.tcp.port = 15672\n' >"$RABBITMQ_CONF"
  run check_management_loopback
  assert_success
  printf 'management.tcp.ip = 0.0.0.0\n' >"$RABBITMQ_CONF"
  run check_management_loopback
  assert_failure
}

@test "packages: an installed MTA fails; removed-with-config does not" {
  make_stub DPKG_QUERY dpkg-query 'case ${*: -1} in exim4*) printf "exim4-base rc \n" ;; *) exit 1 ;; esac'
  run check_packages
  assert_success
  make_stub DPKG_QUERY dpkg-query 'case ${*: -1} in postfix*) printf "postfix ii \n" ;; *) exit 1 ;; esac'
  run check_packages
  assert_failure
  assert_output --partial "postfix* is installed"
}

@test "packages: a compiler fails; the gcc runtime base library does not" {
  # dpkg-query globs itself; the stub answers for the pattern it was given.
  make_stub DPKG_QUERY dpkg-query 'case ${*: -1} in "gcc-[0-9][0-9]") exit 1 ;; gcc-14-base) printf "gcc-14-base ii \n" ;; *) exit 1 ;; esac'
  run check_packages
  assert_success
  make_stub DPKG_QUERY dpkg-query 'case ${*: -1} in "gcc-[0-9][0-9]") printf "gcc-14 ii \n" ;; *) exit 1 ;; esac'
  run check_packages
  assert_failure
  assert_output --partial "compiler package gcc-[0-9][0-9] is installed"
}

@test "IMDS: a token and a 401 without it passes; IMDSv1 answering fails" {
  export FAKE_V1=401
  make_stub CURL curl 'if [[ " $* " == *" PUT "* ]]; then echo tok; else echo "$FAKE_V1"; fi'
  run check_imdsv2
  assert_success
  export FAKE_V1=200
  run check_imdsv2
  assert_failure
  assert_output --partial "IMDSv1 must be off"
}

@test "IMDS: no token at all fails" {
  make_stub CURL curl 'exit 7'
  run check_imdsv2
  assert_failure
  assert_output --partial "no IMDSv2 token"
}
