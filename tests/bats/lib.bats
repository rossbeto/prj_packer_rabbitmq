#!/usr/bin/env bats
# scripts/lib.sh: the shared assertions of the in-bake checks.

# Stub bodies are single-quoted on purpose: they expand when the stub runs, not here.
# shellcheck disable=SC2016
load test_helper

setup() {
  init_stubs
  export LIB_TAG=t
  # shellcheck source=/dev/null
  . "$REPO_ROOT/scripts/lib.sh"
}

@test "assert_eq passes on equal values and names both on a mismatch" {
  assert_eq a a "x"
  run assert_eq a b "the thing"
  assert_failure
  assert_output "t: FAIL: the thing: expected 'a', got 'b'"
}

@test "assert_file_absent fails for a file and for a dangling link" {
  assert_file_absent "$BATS_TEST_TMPDIR/none" "why"
  touch "$BATS_TEST_TMPDIR/f"
  run assert_file_absent "$BATS_TEST_TMPDIR/f" "baked"
  assert_failure
  assert_output --partial "must not exist: baked"
  ln -s "$BATS_TEST_TMPDIR/nowhere" "$BATS_TEST_TMPDIR/l"
  run assert_file_absent "$BATS_TEST_TMPDIR/l" "link"
  assert_failure
}

@test "assert_has_line matches whole lines literally" {
  text=$'permitrootlogin no\nmaxauthtries 6'
  assert_has_line "maxauthtries 6" "$text" w
  run assert_has_line "maxauthtries" "$text" w # a prefix is not the line
  assert_failure
  run assert_has_line "permitrootlogin .*" "$text" w # no regex
  assert_failure
}

@test "refute_match reports the offending line" {
  refute_match '^guest' $'userA\nuserB' users
  run refute_match '^guest' $'userA\nguest\t[administrator]' users
  assert_failure
  assert_output --partial "unexpected 'guest"
}

@test "assert_unit_property reads systemd's merged value" {
  make_stub SYSTEMCTL systemctl 'echo full'
  assert_unit_property rabbitmq-server ProtectSystem full
  run cat "$STUB_BIN/systemctl.calls"
  assert_output "show rabbitmq-server -p ProtectSystem --value"
  run assert_unit_property rabbitmq-server ProtectSystem strict
  assert_failure
}

@test "sshd_effective passes the connection spec to sshd -T -C" {
  make_stub SSHD sshd 'echo "allowgroups ssh-users"'
  run sshd_effective "user=admin,host=h,addr=10.0.0.1"
  assert_success
  assert_output "allowgroups ssh-users"
  sshd_effective >/dev/null
  run cat "$STUB_BIN/sshd.calls"
  assert_output $'-T -C user=admin,host=h,addr=10.0.0.1\n-T'
}

@test "sshd_effective fails when sshd does (no false pass on a broken config)" {
  make_stub SSHD sshd 'echo "bad config" >&2; exit 255'
  run sshd_effective
  assert_failure
  # The way the checks use it: captured inside a strict-mode script. Must stop the script.
  run bash -c '. "$REPO_ROOT/scripts/lib.sh"; eff=$(sshd_effective); echo "reached with [$eff]"'
  assert_failure
  refute_output --partial reached
}

@test "pkg_installed counts installed packages only, not removed ones with config left" {
  make_stub DPKG_QUERY dpkg-query 'case ${*: -1} in
    exim4*) printf "exim4-base rc\nexim4-config rc\n" ;;
    at) printf "at ii\n" ;;
    *) exit 1 ;;
  esac'
  run pkg_installed 'exim4*'
  assert_failure
  pkg_installed at
  run pkg_installed unattended-upgrades # unknown to dpkg: exit 1, no output
  assert_failure
}

@test "wait_until retries a bounded number of times" {
  make_stub _ sleep ':'
  export PATH="$STUB_BIN:$PATH"
  n=0
  third() { n=$((n + 1)); [ "$n" -ge 3 ]; }
  wait_until 5 1 third
  [ "$n" -eq 3 ]
  run wait_until 4 1 false
  assert_failure
  run cat "$STUB_BIN/sleep.calls"
  assert_output $'1\n1\n1\n1\n1' # 2 from the first call, 3 from the failing one: no sleep after the last try
}

@test "lib.sh turns on inherit_errexit: a failure inside \$(func) stops the caller" {
  run bash -c '. "$REPO_ROOT/scripts/lib.sh"; f() { false; echo partial; }; x=$(f); echo "reached [$x]"'
  assert_failure
  refute_output --partial reached
}
