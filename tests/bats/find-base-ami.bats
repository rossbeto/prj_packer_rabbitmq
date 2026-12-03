#!/usr/bin/env bats
# scripts/find-base-ami.sh against a describe-images fixture (stubbed aws; no AWS access).

load test_helper

setup() {
  export AWS="$REPO_ROOT/tests/bats/fixtures/stub-aws"
  export STUB_LOG="$BATS_TEST_TMPDIR/aws.log"
  export STUB_JSON="$REPO_ROOT/tests/bats/fixtures/debian-images.json"
}

@test "prints the newest release image, skipping daily and backports builds" {
  run "$REPO_ROOT/scripts/find-base-ami.sh" eu-west-1
  assert_success
  assert_line --regexp '^ImageId +ami-0ccccccccccccccc2$'
  assert_line 'base_ami_id = "ami-0ccccccccccccccc2" # debian-13-amd64-20261110-2300'
  refute_output --partial "root_device_name"
}

@test "queries the requested owner and filters to x86_64 EBS HVM images" {
  run "$REPO_ROOT/scripts/find-base-ami.sh" eu-north-1 136693071363
  assert_success
  run cat "$STUB_LOG"
  assert_output --partial "--region eu-north-1 --owners 136693071363"
  assert_output --partial "Name=name,Values=debian-13-amd64-*"
  assert_output --partial "Name=architecture,Values=x86_64"
  assert_output --partial "Name=root-device-type,Values=ebs"
}

@test "a different root device name is printed as a pin line" {
  jq '.Images[1].RootDeviceName = "/dev/sda1"' "$STUB_JSON" >"$BATS_TEST_TMPDIR/images.json"
  STUB_JSON="$BATS_TEST_TMPDIR/images.json" run "$REPO_ROOT/scripts/find-base-ami.sh"
  assert_success
  assert_output --partial 'root_device_name = "/dev/sda1"'
}

@test "no matching image is exit 3" {
  echo '{"Images": []}' >"$BATS_TEST_TMPDIR/none.json"
  STUB_JSON="$BATS_TEST_TMPDIR/none.json" run "$REPO_ROOT/scripts/find-base-ami.sh"
  assert_failure 3
}

@test "describe-images failing is exit 2" {
  STUB_RC=255 run "$REPO_ROOT/scripts/find-base-ami.sh"
  assert_failure 2
}
