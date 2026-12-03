#!/usr/bin/env bats
# scripts/check-release-vars.sh with a stubbed `packer console`.

load test_helper

setup() {
  export PACKER="$REPO_ROOT/tests/bats/fixtures/stub-packer"
  IMAGE_DIR="$REPO_ROOT/images/rabbitmq-debian13"
}

@test "a dev build with git_commit=local is fine" {
  STUB_EXTRA_PREFIX=test- run "$REPO_ROOT/scripts/check-release-vars.sh" "$IMAGE_DIR"
  assert_success
}

@test "a release build with git_commit=local is refused (exit 3)" {
  STUB_EXTRA_PREFIX='' run "$REPO_ROOT/scripts/check-release-vars.sh" "$IMAGE_DIR"
  assert_failure 3
  assert_output --partial "git rev-parse HEAD"
}

@test "a release build with a real commit passes validate" {
  STUB_EXTRA_PREFIX='' STUB_GIT_COMMIT=abc1234 run "$REPO_ROOT/scripts/check-release-vars.sh" "$IMAGE_DIR"
  assert_success
}

@test "--bake refuses the placeholder base AMI (exit 4)" {
  STUB_EXTRA_PREFIX=test- run "$REPO_ROOT/scripts/check-release-vars.sh" --bake "$IMAGE_DIR"
  assert_failure 4
  assert_output --partial "find-base-ami.sh"
}

@test "--bake accepts a pinned base AMI" {
  STUB_EXTRA_PREFIX=test- STUB_BASE_AMI_ID=ami-0ccccccccccccccc2 \
    run "$REPO_ROOT/scripts/check-release-vars.sh" --bake "$IMAGE_DIR"
  assert_success
}

@test "a missing image dir is a usage error" {
  run "$REPO_ROOT/scripts/check-release-vars.sh" /nonexistent
  assert_failure 2
}

@test "packer console failing is exit 2, not a silent pass" {
  export PACKER=false
  run "$REPO_ROOT/scripts/check-release-vars.sh" "$IMAGE_DIR"
  assert_failure 2
}
