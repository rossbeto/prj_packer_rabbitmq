#!/usr/bin/env bash
# Run a pinned tool image against the repository (read-only, no network unless asked).
#   tools/run-in-container.sh BATS_IMAGE [--network] [--] <args passed to the image entrypoint>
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
if [ "${1:-}" = "--" ]; then shift; fi
tty=()
if [ -t 1 ]; then tty=(-t); fi
exec docker run --rm "${tty[@]}" "${network[@]}" \
  -u "$(id -u):$(id -g)" -v "$ROOT:/w:ro" -w /w "$image" "$@"
