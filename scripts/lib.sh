#!/usr/bin/env bash
# Shared helpers for the in-bake checks (smoke-test.sh, security-checks.sh, audit.sh,
# final-cleanup.sh). Sourced, never executed. Unit tests: tests/bats/lib.bats.
#
# Rule (L-01): never pipe a producer into `grep -q` or `head`. grep -q exits at the first match,
# the producer gets EPIPE, and under pipefail the pipeline fails; the Erlang CLIs even crash on
# it (exit 70). Every helper here captures the output first, then matches a here-string.
set -euo pipefail
# Without this, `x=$(f)` runs f with errexit OFF: a failing command inside f is ignored and f
# "succeeds" with partial output (found by tests/bats/lib.bats). Every script sourcing this gets it.
shopt -s inherit_errexit

# The name of the calling script, for log lines.
LIB_TAG=${LIB_TAG:-$(basename "${BASH_SOURCE[1]:-${0}}" .sh)}

log() { echo "$LIB_TAG: $*" >&2; }

fail() {
  echo "$LIB_TAG: FAIL: $*" >&2
  exit 1
}

ok() { echo "$LIB_TAG: OK: $*" >&2; }

# assert_eq <expected> <actual> <what>
assert_eq() {
  if [ "$1" != "$2" ]; then
    fail "$3: expected '$1', got '$2'"
  fi
}

# assert_file_absent <path> <why>
assert_file_absent() {
  if [ -e "$1" ] || [ -L "$1" ]; then
    fail "$1 must not exist: $2"
  fi
}

# assert_has_line <exact line> <text> <what>: <text> contains <exact line> as a whole line.
assert_has_line() {
  if ! grep -qxF -- "$1" <<<"$2"; then
    fail "$3: no line '$1'"
  fi
}

# refute_match <ERE> <text> <what>: no line of <text> matches.
refute_match() {
  local hit
  hit=$(grep -E -- "$1" <<<"$2" || true)
  if [ -n "$hit" ]; then
    fail "$3: unexpected '$hit'"
  fi
}

# assert_unit_property <unit> <Property> <expected value>, from systemd itself (the merged result
# of the unit and every drop-in), not from a grep of the unit file and its comments.
assert_unit_property() {
  local got
  got=$("${SYSTEMCTL:-systemctl}" show "$1" -p "$2" --value)
  assert_eq "$3" "$got" "$1 $2"
}

# sshd_effective [<connection spec>]: the effective sshd configuration, lower-case "key value"
# lines. With a spec (user=admin,host=h,addr=10.0.0.1) the Match blocks are applied, as sshd
# would for that connection.
sshd_effective() {
  local out
  if [ "$#" -gt 0 ]; then
    out=$("${SSHD:-sshd}" -T -C "$1") || return
  else
    out=$("${SSHD:-sshd}" -T) || return
  fi
  printf '%s\n' "$out"
}

# pkg_installed <dpkg pattern>: true if any package matching is installed (not just known, or
# left with its configuration files).
pkg_installed() {
  local out
  # shellcheck disable=SC2016 # a dpkg-query format, expanded by dpkg-query
  out=$("${DPKG_QUERY:-dpkg-query}" -W -f='${Package} ${db:Status-Abbrev}\n' "$1" 2>/dev/null || true)
  grep -qE '^[^ ]+ ii' <<<"$out"
}

# wait_until <tries> <seconds between> <command...>: bounded retry (iterations, not a deadline,
# so tests with a stubbed sleep are deterministic).
wait_until() {
  local tries=$1 pause=$2 i
  shift 2
  for ((i = 1; i <= tries; i++)); do
    if "$@"; then
      return 0
    fi
    if [ "$i" -lt "$tries" ]; then
      sleep "$pause"
    fi
  done
  return 1
}
