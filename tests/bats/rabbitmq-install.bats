#!/usr/bin/env bats
# installers/rabbitmq/install into a scratch root (RMQ_ROOT), with apt, dpkg and systemctl stubbed.

# Stub bodies are single-quoted on purpose: they expand when the stub runs, not here.
# shellcheck disable=SC2016
load test_helper


setup() {
  init_stubs
  INSTALL="$REPO_ROOT/installers/rabbitmq/install"
  export RMQ_ROOT="$BATS_TEST_TMPDIR/root"
  mkdir -p "$RMQ_ROOT/etc/rabbitmq" "$RMQ_ROOT/var/lib/rabbitmq/mnesia" "$RMQ_ROOT/var/log/rabbitmq" "$RMQ_ROOT/var/lib/apt/lists"
  echo "secret-cookie" >"$RMQ_ROOT/var/lib/rabbitmq/.erlang.cookie"
  echo "[]." >"$RMQ_ROOT/etc/rabbitmq/rabbitmq.config"
  touch "$RMQ_ROOT/var/log/rabbitmq/rabbit@builder.log" "$RMQ_ROOT/var/lib/apt/lists/x_Packages"
  # The install step checks that policy-rc.d is in place WHILE apt installs.
  make_stub APT_GET apt-get '[ "$1" = install ] && cp "$RMQ_ROOT/usr/sbin/policy-rc.d" "$STUB_BIN/policy-rc.d.seen"; :'
  make_stub APT_CACHE apt-cache 'echo "rabbitmq-server: Candidate: 4.0.5-6+deb13u2"'
  make_stub APT_MARK apt-mark ':'
  make_stub DPKG_QUERY dpkg-query 'printf "rabbitmq-server 4.0.5-6+deb13u2\nerlang-base 1:27.3.4.1+dfsg-1+deb13u4\n"'
  make_stub SYSTEMCTL systemctl ':'
  export SYSTEMD_RUN_DIR="$BATS_TEST_TMPDIR/no-systemd"
  export RABBITMQ_VERSION=4.0.5-6+deb13u2 ERLANG_VERSION=1:27.3.4.1+dfsg-1+deb13u4
}

calls() { cat "$STUB_BIN/$1.calls" 2>/dev/null || true; }

@test "pinned versions are installed as pkg=version and held" {
  run "$INSTALL"
  assert_success
  run calls apt-get
  assert_line "install -y --no-install-recommends locales-all jq rabbitmq-server=4.0.5-6+deb13u2 erlang-base=1:27.3.4.1+dfsg-1+deb13u4"
  assert_equal "$(calls apt-mark)" "hold rabbitmq-server erlang-base"
}

@test "apt-cache policy is printed for the build log" {
  run "$INSTALL"
  assert_output --partial "rabbitmq-server: Candidate: 4.0.5-6+deb13u2"
}

@test "empty versions: a discovery bake, with a warning and no pins" {
  RABBITMQ_VERSION="" ERLANG_VERSION="" run "$INSTALL"
  assert_success
  assert_output --partial "discovery bake"
  run calls apt-get
  assert_line "install -y --no-install-recommends locales-all jq rabbitmq-server"
}

@test "the broker cannot start during the install (policy-rc.d 101), and the hook is removed" {
  run "$INSTALL"
  assert_success
  run cat "$STUB_BIN/policy-rc.d.seen"
  assert_line "exit 101"
  assert_file_not_exist "$RMQ_ROOT/usr/sbin/policy-rc.d"
}

@test "the policy hook is removed even when apt fails" {
  make_stub APT_GET apt-get '[ "$1" = install ] && exit 100; :'
  run "$INSTALL"
  assert_failure 100
  assert_file_not_exist "$RMQ_ROOT/usr/sbin/policy-rc.d"
}

@test "an existing policy-rc.d is restored exactly, also after a failure" {
  mkdir -p "$RMQ_ROOT/usr/sbin"
  printf '#!/bin/sh\nexit 0\n' >"$RMQ_ROOT/usr/sbin/policy-rc.d"
  run "$INSTALL"
  assert_success
  run cat "$STUB_BIN/policy-rc.d.seen"
  assert_line "exit 101"
  run cat "$RMQ_ROOT/usr/sbin/policy-rc.d"
  assert_line "exit 0"
  make_stub APT_GET apt-get '[ "$1" = install ] && exit 100; :'
  run "$INSTALL"
  assert_failure 100
  run cat "$RMQ_ROOT/usr/sbin/policy-rc.d"
  assert_line "exit 0"
  assert_file_not_exist "$RMQ_ROOT/usr/sbin/policy-rc.d.rmq-saved"
}

@test "versions file, configuration, units and drop-ins land where systemd and the broker look" {
  run "$INSTALL"
  assert_success
  for f in etc/rmq-ami/versions etc/rmq-ami/build-info etc/rabbitmq/rabbitmq.conf etc/rabbitmq/enabled_plugins \
    etc/logrotate.d/rabbitmq-server etc/default/rmq-data-volume etc/default/rmq-ami \
    etc/systemd/system/rmq-data-volume.service etc/systemd/system/rmq-definitions-bootstrap.service \
    etc/systemd/system/rabbitmq-server.service.d/10-data-volume.conf \
    etc/systemd/system/rabbitmq-server.service.d/20-hardening.conf; do
    assert_file_exist "$RMQ_ROOT/$f"
  done
  assert_file_executable "$RMQ_ROOT/usr/local/sbin/rmq-data-volume.sh"
  assert_file_executable "$RMQ_ROOT/usr/local/sbin/rmq-definitions-bootstrap.sh"
  run cat "$RMQ_ROOT/etc/rmq-ami/versions"
  assert_line "erlang-base 1:27.3.4.1+dfsg-1+deb13u4"
}

@test "the classic rabbitmq.config is removed" {
  run "$INSTALL"
  assert_file_not_exist "$RMQ_ROOT/etc/rabbitmq/rabbitmq.config"
}

@test "no broker state is left: cookie, mnesia, logs, apt lists" {
  run "$INSTALL"
  assert_success
  assert_file_not_exist "$RMQ_ROOT/var/lib/rabbitmq/.erlang.cookie"
  assert_dir_not_exist "$RMQ_ROOT/var/lib/rabbitmq/mnesia"
  assert_file_not_exist "$RMQ_ROOT/var/log/rabbitmq/rabbit@builder.log"
  assert_file_not_exist "$RMQ_ROOT/var/lib/apt/lists/x_Packages"
}

@test "units are enabled, not started; daemon-reload skipped without a running systemd" {
  run "$INSTALL"
  assert_success
  run calls systemctl
  refute_line daemon-reload
  assert_line "enable rmq-data-volume.service rmq-definitions-bootstrap.service rabbitmq-server.service"
  refute_line --regexp '^(start|restart) '
}

@test "daemon-reload runs when systemd is running" {
  mkdir -p "$SYSTEMD_RUN_DIR"
  run "$INSTALL"
  assert_success
  run calls systemctl
  assert_line --index 0 daemon-reload
}
