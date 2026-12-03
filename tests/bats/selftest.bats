#!/usr/bin/env bats
# Proves the harness itself: libraries load, and a failing command is seen as failing (L-02).

load test_helper

@test "assert libraries are loaded" {
  run printf 'hello'
  assert_success
  assert_output 'hello'
}

@test "a failing command is reported as failing, not swallowed" {
  run bash -c 'set -euo pipefail; false; echo unreachable'
  assert_failure 1
  refute_output --partial unreachable
}

@test "the repository is mounted where the helper says" {
  assert_file_exist "$REPO_ROOT/tools/versions.env"
}
