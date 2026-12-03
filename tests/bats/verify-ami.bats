#!/usr/bin/env bats
# scripts/verify-ami.sh against describe-images fixtures (stubbed aws; no AWS access).

load test_helper

setup() {
  export AWS="$REPO_ROOT/tests/bats/fixtures/stub-aws"
  export STUB_LOG="$BATS_TEST_TMPDIR/aws.log"
  export STUB_JSON="$BATS_TEST_TMPDIR/image.json"
  cp "$REPO_ROOT/tests/bats/fixtures/ami-good.json" "$STUB_JSON"
}

# Rewrite the fixture image with a jq filter applied to .Images[0].
mutate() {
  local tmp="$BATS_TEST_TMPDIR/mutated.json"
  jq ".Images[0] |= ($1)" "$STUB_JSON" >"$tmp"
  mv "$tmp" "$STUB_JSON"
}

@test "a good release image passes, with one read-only call" {
  run "$REPO_ROOT/scripts/verify-ami.sh" ami-0aaaaaaaaaaaaaaa1 eu-west-1
  assert_success
  assert_output --partial "PASS ami-0aaaaaaaaaaaaaaa1"
  run cat "$STUB_LOG"
  assert_output "ec2 describe-images --region eu-west-1 --image-ids ami-0aaaaaaaaaaaaaaa1 --output json"
}

@test "a malformed id is a usage error, and aws is never called" {
  run "$REPO_ROOT/scripts/verify-ami.sh" not-an-ami
  assert_failure 2
  assert_file_not_exist "$STUB_LOG"
}

@test "describe-images failing is exit 2" {
  STUB_RC=255 run "$REPO_ROOT/scripts/verify-ami.sh" ami-0aaaaaaaaaaaaaaa1
  assert_failure 2
}

@test "an unknown image is exit 3" {
  echo '{"Images": []}' >"$STUB_JSON"
  run "$REPO_ROOT/scripts/verify-ami.sh" ami-0aaaaaaaaaaaaaaa1
  assert_failure 3
}

@test "a failed image is exit 4 and shows the reason" {
  mutate '.State = "failed" | .StateReason = {"Message": "snapshot copy failed"}'
  run "$REPO_ROOT/scripts/verify-ami.sh" ami-0aaaaaaaaaaaaaaa1
  assert_failure 4
  assert_output --partial "snapshot copy failed"
}

@test "a leaked builder data volume is exit 5 and names the device" {
  mutate '.BlockDeviceMappings += [{"DeviceName": "/dev/sdf", "Ebs": {"SnapshotId": "snap-0dddddddddddddd1", "Encrypted": true}}]'
  run "$REPO_ROOT/scripts/verify-ami.sh" ami-0aaaaaaaaaaaaaaa1
  assert_failure 5
  assert_output --partial "/dev/sdf"
}

@test "an ephemeral (non-EBS) mapping does not count as a leaked volume" {
  mutate '.BlockDeviceMappings += [{"DeviceName": "/dev/sdb", "VirtualName": "ephemeral0"}]'
  run "$REPO_ROOT/scripts/verify-ami.sh" ami-0aaaaaaaaaaaaaaa1
  assert_success
}

@test "an unencrypted root snapshot is exit 6" {
  mutate '.BlockDeviceMappings[0].Ebs.Encrypted = false'
  run "$REPO_ROOT/scripts/verify-ami.sh" ami-0aaaaaaaaaaaaaaa1
  assert_failure 6
}

@test "an image without ImdsSupport v2.0 is exit 7" {
  mutate 'del(.ImdsSupport)'
  run "$REPO_ROOT/scripts/verify-ami.sh" ami-0aaaaaaaaaaaaaaa1
  assert_failure 7
  assert_output --partial "ImdsSupport=unset"
}

@test "missing tags are exit 8 and all of them are listed" {
  mutate '.Tags |= map(select(.Key != "GitCommit" and .Key != "BaseAmiId"))'
  run "$REPO_ROOT/scripts/verify-ami.sh" ami-0aaaaaaaaaaaaaaa1
  assert_failure 8
  assert_output --partial "missing tags: GitCommit BaseAmiId"
}

@test "a release image with GitCommit=local is exit 9" {
  mutate '(.Tags[] | select(.Key == "GitCommit") | .Value) = "local"'
  run "$REPO_ROOT/scripts/verify-ami.sh" ami-0aaaaaaaaaaaaaaa1
  assert_failure 9
}

@test "a test- image may carry GitCommit=local" {
  mutate '.Name = "test-" + .Name | (.Tags[] | select(.Key == "GitCommit") | .Value) = "local"'
  run "$REPO_ROOT/scripts/verify-ami.sh" ami-0aaaaaaaaaaaaaaa1
  assert_success
}
