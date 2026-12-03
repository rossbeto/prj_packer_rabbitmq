# Loaded by every .bats file: `load test_helper`. The libraries ship in the pinned bats image
# (tools/versions.env BATS_IMAGE) under /usr/lib/bats.
bats_load_library bats-support
bats_load_library bats-assert
bats_load_library bats-file

REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
export REPO_ROOT
