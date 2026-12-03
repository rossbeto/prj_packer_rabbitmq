#!/usr/bin/env bash
# Print, NUL-separated, every shell script git would commit: *.sh, installers/*/install, and
# files with a bash/sh shebang. Same rule as tests/policy/conftest.py; used by `make lint`.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
git ls-files -z --cached --others --exclude-standard | while IFS= read -r -d '' f; do
  [ -f "$f" ] || continue
  case "$f" in
    tests/bats/*) continue ;;
    *.sh | installers/*/install)
      printf '%s\0' "$f"
      continue
      ;;
  esac
  first=""
  IFS= read -r first <"$f" || true
  case "$first" in
    '#!'*bash* | '#!'*/sh | '#!'*' sh') printf '%s\0' "$f" ;;
  esac
done
