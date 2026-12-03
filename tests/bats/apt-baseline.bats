#!/usr/bin/env bats
# installers/apt-baseline/install with stubbed apt-get, debconf and cloud-init.

load test_helper

# Stub bodies are single-quoted on purpose: they expand when the stub runs, not here.
# shellcheck disable=SC2016

setup() {
  init_stubs
  INSTALL="$REPO_ROOT/installers/apt-baseline/install"
  make_stub APT_GET apt-get ':'
  make_stub DEBCONF_SET_SELECTIONS debconf 'cat >>"$STUB_BIN/debconf.stdin"'
  make_stub CLOUD_INIT cloud-init '[ "$1 $2" = "status --wait" ] && exit "${CLOUD_INIT_RC:-0}"; echo "long status"'
  export APT_CONF_DIR="$BATS_TEST_TMPDIR/apt.conf.d"
}

@test "sets the dpkg lock timeout, the debconf frontend, and installs the bootstrap packages" {
  run "$INSTALL"
  assert_success
  run cat "$APT_CONF_DIR/99lock-timeout"
  assert_output 'DPkg::Lock::Timeout "300";'
  run cat "$STUB_BIN/debconf.stdin"
  assert_output 'debconf debconf/frontend select Noninteractive'
  run cat "$STUB_BIN/apt-get.calls"
  assert_line --index 0 "update"
  assert_line --index 1 "install -y --no-install-recommends ca-certificates curl gnupg python3-apt"
}

@test "waits for cloud-init first" {
  run "$INSTALL"
  assert_success
  run cat "$STUB_BIN/cloud-init.calls"
  assert_line --index 0 "status --wait"
}

@test "cloud-init finishing with recoverable errors (2) is not fatal" {
  CLOUD_INIT_RC=2 run "$INSTALL"
  assert_success
}

@test "cloud-init failing (1) stops the bake before apt, and shows the long status (exit 3)" {
  CLOUD_INIT_RC=1 run "$INSTALL"
  assert_failure 3
  assert_output --partial "long status"
  assert_file_not_exist "$STUB_BIN/apt-get.calls"
}

@test "no cloud-init on the host: carry on" {
  CLOUD_INIT=/nonexistent/cloud-init run "$INSTALL"
  assert_success
}

@test "an apt failure fails the installer" {
  make_stub APT_GET apt-get 'exit 100'
  run "$INSTALL"
  assert_failure 100
}
