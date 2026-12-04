#!/usr/bin/env bats
# scripts/final-cleanup.sh, run whole inside a fake root (CLEANUP_ROOT), with cloud-init,
# journalctl, sshd, ssh-keygen and sync stubbed.

# Stub bodies are single-quoted on purpose: they expand when the stub runs, not here.
# shellcheck disable=SC2016
load test_helper

SCRIPT_REL=scripts/final-cleanup.sh

setup() {
  init_stubs
  SCRIPT="$REPO_ROOT/$SCRIPT_REL"
  export CLEANUP_ROOT="$BATS_TEST_TMPDIR/root"
  export SSH_USERNAME=admin
  R=$CLEANUP_ROOT
  mkdir -p "$R"/{home/admin/.ssh,root/.ssh,etc/ssh,var/lib/dbus,tmp,var/tmp,var/lib/apt/lists} \
    "$R"/var/log/{apt,journal/abc}
  echo key >"$R/home/admin/.ssh/authorized_keys"
  echo key >"$R/root/.ssh/authorized_keys"
  for k in ssh_host_ed25519_key ssh_host_ed25519_key.pub ssh_host_rsa_key; do echo k >"$R/etc/ssh/$k"; done
  echo "Port 22" >"$R/etc/ssh/sshd_config"
  echo 0123456789abcdef >"$R/etc/machine-id"
  echo 0123456789abcdef >"$R/var/lib/dbus/machine-id"
  touch "$R/tmp/x" "$R/tmp/.hidden" "$R/var/tmp/y" "$R/var/lib/apt/lists/z"
  echo "build login" >"$R/var/log/wtmp"
  echo "line" >"$R/var/log/syslog"
  echo "old" >"$R/var/log/syslog.1"
  echo "old" >"$R/var/log/apt/history.log.1.gz"
  echo "journal" >"$R/var/log/journal/abc/system.journal"
  echo "history" >"$R/root/.bash_history"
  echo "history" >"$R/home/admin/.bash_history"
  export CI_HELP="usage: cloud-init clean [--logs] [--seed] [--machine-id]"
  make_stub CLOUD_INIT cloud-init 'if [ "$2" = --help ]; then echo "$CI_HELP"; fi'
  make_stub JOURNALCTL journalctl ':'
  make_stub SSHD sshd ':'
  make_stub _ ssh-keygen 'while [ $# -gt 0 ]; do [ "$1" = -f ] && touch "$2"; shift; done'
  make_stub _ sync ':'
  export PATH="$STUB_BIN:$PATH"
}

@test "removes every per-build identity and scrubs temp, apt lists, history and logs" {
  run "$SCRIPT"
  assert_success
  assert_output --partial "=== final cleanup done ==="
  assert_dir_not_exists "$R/home/admin/.ssh"
  assert_dir_not_exists "$R/root/.ssh"
  run compgen -G "$R/etc/ssh/ssh_host_*"
  assert_failure
  assert_file_exists "$R/etc/ssh/sshd_config"
  assert_file_not_exists "$R/var/lib/dbus/machine-id"
  [ -z "$(ls -A "$R/tmp")" ] && [ -z "$(ls -A "$R/var/tmp")" ] && [ -z "$(ls -A "$R/var/lib/apt/lists")" ]
  assert_file_not_exists "$R/root/.bash_history"
  assert_file_not_exists "$R/home/admin/.bash_history"
  assert_file_not_exists "$R/var/log/syslog.1"
  assert_file_not_exists "$R/var/log/apt/history.log.1.gz"
  assert_file_empty "$R/var/log/syslog"
  assert_file_empty "$R/var/log/wtmp"
  assert_file_not_empty "$R/var/log/journal/abc/system.journal" # journalctl's own job
  run cat "$STUB_BIN/journalctl.calls"
  assert_output $'--rotate\n--vacuum-time=1s'
  assert_file_exists "$STUB_BIN/sync.calls"
}

@test "prefers cloud-init clean --machine-id when the installed cloud-init has it" {
  run "$SCRIPT"
  assert_success
  run cat "$STUB_BIN/cloud-init.calls"
  assert_output $'clean --help\nclean --logs --seed --machine-id'
  assert_file_not_empty "$R/etc/machine-id" # left to cloud-init (the stub does not touch it)
}

@test "without --machine-id support it empties /etc/machine-id itself (file kept)" {
  export CI_HELP="usage: cloud-init clean [--logs] [--seed]"
  run "$SCRIPT"
  assert_success
  run cat "$STUB_BIN/cloud-init.calls"
  assert_output $'clean --help\nclean --logs --seed'
  assert_file_exists "$R/etc/machine-id"
  assert_file_empty "$R/etc/machine-id"
}

@test "a D-Bus machine-id that is a link to /etc/machine-id is left alone" {
  rm "$R/var/lib/dbus/machine-id"
  ln -s /etc/machine-id "$R/var/lib/dbus/machine-id"
  run "$SCRIPT"
  assert_success
  assert_link_exists "$R/var/lib/dbus/machine-id"
}

write_match_config() {
  cat >"$R/etc/ssh/sshd_config" <<'EOF'
PasswordAuthentication no
Match Address 10.0.0.0/8,198.51.100.7/32,192.168.0.0/16
    AllowGroups ssh-users
Match Address *,!10.0.0.0/8,!198.51.100.7/32,!192.168.0.0/16
    DenyUsers *
EOF
  chmod 0600 "$R/etc/ssh/sshd_config"
}

@test "strip_build_cidrs removes a build range from both Match forms, literally" {
  write_match_config
  # shellcheck source=/dev/null
  . "$SCRIPT"
  strip_build_cidrs "$R/etc/ssh/sshd_config" "198.51.100.7/32"
  run cat "$R/etc/ssh/sshd_config"
  assert_output "PasswordAuthentication no
Match Address 10.0.0.0/8,192.168.0.0/16
    AllowGroups ssh-users
Match Address *,!10.0.0.0/8,!192.168.0.0/16
    DenyUsers *"
  run stat -c %a "$R/etc/ssh/sshd_config"
  assert_output 600
}

@test "strip_build_cidrs does not treat a range as a pattern (198.51.100.7/3 is not 198.51.100.7/32)" {
  write_match_config
  # shellcheck source=/dev/null
  . "$SCRIPT"
  strip_build_cidrs "$R/etc/ssh/sshd_config" "198.51.100.7/3,10.0.0.0/8"
  run cat "$R/etc/ssh/sshd_config"
  assert_line "Match Address 198.51.100.7/32,192.168.0.0/16"
  assert_line "Match Address *,!198.51.100.7/32,!192.168.0.0/16"
}

@test "SSH_BUILD_CIDRS: removed, asserted gone, and the result is syntax-checked by sshd -t" {
  write_match_config
  SSH_BUILD_CIDRS=198.51.100.7/32 run "$SCRIPT"
  assert_success
  assert_output --partial "build-only SSH source ranges removed"
  run grep -c 198.51.100.7 "$R/etc/ssh/sshd_config"
  assert_output 0
  run cat "$STUB_BIN/sshd.calls"
  assert_output --regexp "^-t -f $R/etc/ssh/sshd_config -h .+/hk$"
}

@test "a build range that cannot be removed fails the bake" {
  # Trailing blank on the Match line: the literal edit leaves it, and the assertion must catch it.
  printf 'Match Address 10.0.0.0/8,198.51.100.7/32 \n    AllowGroups ssh-users\n' >"$R/etc/ssh/sshd_config"
  SSH_BUILD_CIDRS=198.51.100.7/32 run "$SCRIPT"
  assert_failure
  assert_output --partial "build CIDR 198.51.100.7/32 left in"
}

@test "an sshd_config that no longer parses fails the bake" {
  write_match_config
  make_stub SSHD sshd 'echo "bad option" >&2; exit 255'
  SSH_BUILD_CIDRS=198.51.100.7/32 run "$SCRIPT"
  assert_failure
  refute_output --partial "final cleanup done"
}

@test "no SSH_BUILD_CIDRS: sshd_config is not touched" {
  write_match_config
  before=$(cat "$R/etc/ssh/sshd_config")
  run "$SCRIPT"
  assert_success
  assert_equal "$(cat "$R/etc/ssh/sshd_config")" "$before"
  assert_file_not_exists "$STUB_BIN/sshd.calls"
}

@test "a failing step stops the cleanup (strict mode)" {
  make_stub JOURNALCTL journalctl 'exit 1'
  run "$SCRIPT"
  assert_failure
  refute_output --partial "final cleanup done"
}

@test "SSH_USERNAME is required" {
  unset SSH_USERNAME
  run "$SCRIPT"
  assert_failure
}
