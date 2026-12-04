#!/usr/bin/env bash
# Run a pinned tool image against the repository (read-only, no network unless asked).
#   tools/run-in-container.sh BATS_IMAGE [--network] [--cache <repo dir>] [--] <args to the entrypoint>
# --cache mounts one directory of the checkout (created if missing) read-write at /cache, for
# a tool's download cache; everything else stays read-only.
# The image variable names are the keys of tools/versions.env.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=tools/versions.env
. "$ROOT/tools/versions.env"
key=${1:?usage: run-in-container.sh <IMAGE_KEY> [--network] [--] args...}
shift
image=${!key:?unknown image key: $key}
network=(--network none)
if [ "${1:-}" = "--network" ]; then network=(); shift; fi
cache=()
if [ "${1:-}" = "--cache" ]; then
  dir=${2:?--cache needs a directory}
  case "$dir" in /* | *..*) echo "--cache: a relative path inside the checkout" >&2; exit 2 ;; esac
  mkdir -p "$ROOT/$dir"
  cache=(-v "$ROOT/$dir:/cache")
  shift 2
fi
if [ "${1:-}" = "--" ]; then shift; fi
tty=()
if [ -t 1 ]; then tty=(-t); fi
exec docker run --rm "${tty[@]}" "${network[@]}" \
  -u "$(id -u):$(id -g)" -v "$ROOT:/w:ro" "${cache[@]}" -w /w "$image" "$@"
