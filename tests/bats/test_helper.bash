# Loaded by every .bats file: `load test_helper`. The libraries ship in the pinned bats image
# (tools/versions.env BATS_IMAGE) under /usr/lib/bats.
bats_load_library bats-support
bats_load_library bats-assert
bats_load_library bats-file

REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
export REPO_ROOT

# Stubs. Call init_stubs in setup(), then `make_stub <VAR> <name> <bash body>`: writes the stub
# and exports VAR=<its path> (the seam variable of the script under test). Stubs record their
# arguments in $STUB_BIN/<name>.calls, one line per call, and see the test's exported variables.
init_stubs() {
  export STUB_BIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$STUB_BIN"
}

make_stub() {
  local var=$1 name=$2 body=$3
  : "${STUB_BIN:?call init_stubs in setup() first}"
  printf '#!/usr/bin/env bash\nset -euo pipefail\nprintf "%%s\\n" "$*" >>"%s/%s.calls"\n%s\n' \
    "$STUB_BIN" "$name" "$body" >"$STUB_BIN/$name"
  chmod +x "$STUB_BIN/$name"
  export "$var=$STUB_BIN/$name"
}
