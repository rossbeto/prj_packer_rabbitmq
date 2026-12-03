#!/usr/bin/env bats
# installers/rabbitmq/files/rmq-data-volume.sh, sourced, with every disk tool stubbed.
# Fake world: root disk /dev/nvme0n1 (root partition /dev/nvme0n1p1), data volume /dev/nvme1n1,
# /dev/sdf a link to it.

# Stub bodies are single-quoted on purpose: they expand when the stub runs, not here.
# shellcheck disable=SC2016
load test_helper


setup() {
  init_stubs
  SCRIPT="$REPO_ROOT/installers/rabbitmq/files/rmq-data-volume.sh"
  export MNT="$BATS_TEST_TMPDIR/mnt"
  export RMQ_DATA_DEFAULTS_FILE="$BATS_TEST_TMPDIR/defaults"
  write_defaults 2 false
  export FAKE_BLOCK="/dev/sdf /dev/nvme0n1 /dev/nvme0n1p1 /dev/nvme1n1 /dev/xvda /dev/xvda1"
  export FAKE_LINKS="/dev/sdf=/dev/nvme1n1"
  export FAKE_DISKS="/dev/nvme0n1 disk
/dev/nvme1n1 disk"
  export FAKE_MOUNTED="/dev/nvme0n1p1"
  export FAKE_FORMATTED="" FAKE_LABEL_DEV="" FAKE_ROOT_SRC=/dev/nvme0n1p1
  make_stub _ findmnt 'echo "$FAKE_ROOT_SRC"'
  make_stub _ readlink 'p=${*: -1}; for m in ${FAKE_LINKS//;/ }; do [ "${m%%=*}" = "$p" ] && { echo "${m#*=}"; exit 0; }; done; echo "$p"'
  make_stub _ lsblk '
case "$1 $2" in
  "-no PKNAME") case ${*: -1} in /dev/nvme0n1p1) echo nvme0n1 ;; /dev/xvda1) echo xvda ;; esac ;;
  "-no MOUNTPOINTS") [[ " $FAKE_MOUNTED " == *" ${*: -1} "* ]] && echo /somewhere ;;
  "-dnpo NAME,TYPE") printf "%s\n" "$FAKE_DISKS" ;;
esac
exit 0'
  make_stub _ blkid '
if [ "$1" = -L ]; then [ -n "$FAKE_LABEL_DEV" ] && { echo "$FAKE_LABEL_DEV"; exit 0; }; exit 2; fi
[[ " $FAKE_FORMATTED " == *" $1 "* ]]'
  make_stub _ mountpoint 'exit "${FAKE_MOUNTPOINT_RC:-1}"'
  for t in mkfs.ext4 mount chown chmod sleep; do make_stub _ "$t" ':'; done
  export PATH="$STUB_BIN:$PATH"
}

write_defaults() { # <wait seconds> <required>
  cat >"$RMQ_DATA_DEFAULTS_FILE" <<EOT
RMQ_DATA_DEVICE=/dev/sdf
RMQ_DATA_LABEL=rabbitmq-data
RMQ_DATA_MOUNTPOINT=$MNT
RMQ_DATA_WAIT_SECONDS=$1
RMQ_DATA_VOLUME_REQUIRED=$2
EOT
}

# Run main() with is_block_device answered from $FAKE_BLOCK.
run_dv() {
  run bash -c 'source "$1"; shift
    is_block_device() { [[ " $FAKE_BLOCK " == *" $1 "* ]]; }
    main "$@"' _ "$SCRIPT" "$@"
}

calls() { cat "$STUB_BIN/$1.calls" 2>/dev/null || true; }

@test "already a mountpoint: nothing else happens" {
  FAKE_MOUNTPOINT_RC=0 run_dv
  assert_success
  assert_output --partial "already a mountpoint"
  assert_equal "$(calls blkid)" ""
}

@test "a blank /dev/sdf is formatted with the label and mounted nodev,nosuid,noexec" {
  run_dv
  assert_success
  assert_equal "$(calls mkfs.ext4)" "-q -L rabbitmq-data /dev/sdf"
  assert_equal "$(calls mount)" "-o defaults,noatime,nodev,nosuid,noexec /dev/sdf $MNT"
  assert_equal "$(calls chown)" "rabbitmq:rabbitmq $MNT"
  assert_equal "$(calls chmod)" "0750 $MNT"
}

@test "an already formatted volume is mounted but never reformatted" {
  FAKE_FORMATTED="/dev/sdf" run_dv
  assert_success
  assert_equal "$(calls mkfs.ext4)" ""
  assert_output --partial "already has a filesystem"
}

@test "LABEL is found first: mounted by label, no candidate search" {
  FAKE_LABEL_DEV=/dev/nvme1n1 FAKE_FORMATTED=/dev/nvme1n1 run_dv
  assert_success
  assert_output --partial "found LABEL=rabbitmq-data on /dev/nvme1n1"
  assert_equal "$(calls mount)" "-o defaults,noatime,nodev,nosuid,noexec /dev/nvme1n1 $MNT"
  assert_equal "$(calls lsblk | grep -c MOUNTPOINTS || true)" "0"
}

@test "a LABEL on the root disk is refused" {
  FAKE_LABEL_DEV=/dev/nvme0n1p1 run_dv
  assert_failure 1
  assert_equal "$(calls mount)" ""
}

@test "root candidates in every naming form are refused, and nothing is formatted" {
  for root in /dev/nvme0n1 /dev/nvme0n1p1; do
    run_dv "$root"
    assert_success
    assert_output --partial "it is the root disk"
  done
  FAKE_ROOT_SRC=/dev/xvda1 run_dv /dev/xvda1
  assert_output --partial "it is the root disk"
  FAKE_ROOT_SRC=/dev/xvda1 run_dv /dev/xvda
  assert_output --partial "it is the root disk"
  assert_equal "$(calls mkfs.ext4)" ""
  assert_equal "$(calls mount)" ""
}

@test "a candidate that carries a mount is skipped" {
  FAKE_MOUNTED="/dev/nvme0n1p1 /dev/nvme1n1" run_dv /dev/sdf
  assert_success
  assert_output --partial "already mounted"
  assert_equal "$(calls mkfs.ext4)" ""
}

@test "without /dev/sdf, elimination finds the single non-root disk" {
  FAKE_BLOCK="/dev/nvme0n1 /dev/nvme0n1p1 /dev/nvme1n1" FAKE_LINKS="" run_dv
  assert_success
  assert_equal "$(calls mkfs.ext4)" "-q -L rabbitmq-data /dev/nvme1n1"
}

@test "explicit candidates never fall through to elimination" {
  run_dv /dev/nvme0n1
  assert_success
  assert_equal "$(calls lsblk | grep -c NAME,TYPE || true)" "0"
  assert_equal "$(calls mount)" ""
}

@test "no volume: waits the bounded time, warns, exits 0" {
  FAKE_BLOCK="/dev/nvme0n1 /dev/nvme0n1p1" FAKE_DISKS="/dev/nvme0n1 disk" run_dv
  assert_success
  assert_output --partial "WARNING: no data volume found after 2s"
  assert_equal "$(calls sleep | wc -l | tr -d ' ')" "2"
  assert_equal "$(calls mount)" ""
}

@test "no volume with RMQ_DATA_VOLUME_REQUIRED=true fails closed (exit 1)" {
  write_defaults 0 true
  FAKE_BLOCK="/dev/nvme0n1 /dev/nvme0n1p1" FAKE_DISKS="/dev/nvme0n1 disk" run_dv
  assert_failure 1
  assert_output --partial "RMQ_DATA_VOLUME_REQUIRED=true"
}

@test "a volume that appears during the wait is used" {
  # blkid -L is asked once per iteration: the volume "attaches" on the 2nd round via the label.
  make_stub _ blkid '
n=$(cat "$STUB_BIN/n" 2>/dev/null || echo 0);
if [ "$1" = -L ]; then n=$((n + 1)); echo $n >"$STUB_BIN/n"; [ $n -ge 2 ] && { echo /dev/nvme1n1; exit 0; }; exit 2; fi
exit 0'
  FAKE_BLOCK="/dev/nvme0n1 /dev/nvme0n1p1" FAKE_DISKS="/dev/nvme0n1 disk" run_dv
  assert_success
  assert_output --partial "found LABEL=rabbitmq-data on /dev/nvme1n1"
  assert_equal "$(calls sleep | wc -l | tr -d ' ')" "1"
}
