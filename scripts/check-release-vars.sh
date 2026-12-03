#!/usr/bin/env bash
# Release guard for the Packer variables, run before validate and before every bake.
# Packer validations may only refer to their own variable, so cross-variable rules live here.
# The effective values are asked from Packer itself (`packer console`), so var-file order and
# -var overrides are resolved exactly as the build will resolve them.
#
#   scripts/check-release-vars.sh [--bake] <image_dir> [packer var args...]
#   e.g. scripts/check-release-vars.sh --bake images/rabbitmq-debian13 \
#          -var-file=common.pkrvars.hcl -var-file=release.pkrvars.hcl -var git_commit=abc1234
#
# Rules:
#   - an unprefixed (release) image needs a real git commit, not "local"      exit 3
#   - --bake only: the placeholder base AMI id must have been replaced        exit 4
# Exit 2 on usage errors or when packer console fails.
set -euo pipefail

PLACEHOLDER_AMI="ami-0123456789abcdef0"
PACKER=${PACKER:-packer}

bake=false
if [ "${1:-}" = "--bake" ]; then bake=true; shift; fi
image_dir=${1:-}
if [ -z "$image_dir" ] || [ ! -d "$image_dir" ]; then
  echo "usage: $0 [--bake] <image_dir> [packer var args...]" >&2
  exit 2
fi
shift

# Prints the value of one expression; the var args are relative to the image dir, like packer's.
value_of() {
  local out
  if ! out=$(cd "$image_dir" && printf '%s\n' "$1" | "$PACKER" console "${@:2}" . 2>&1); then
    echo "packer console failed for $1:" >&2
    printf '%s\n' "$out" >&2
    exit 2
  fi
  printf '%s' "$out"
}

prefix=$(value_of 'var.extra_prefix' "$@")
commit=$(value_of 'var.git_commit' "$@")
base_ami=$(value_of 'var.base_ami_id' "$@")

if [ -z "$prefix" ] && [ "$commit" = "local" ]; then
  echo "refused: a release build (empty extra_prefix) needs -var git_commit=\$(git rev-parse HEAD)" >&2
  exit 3
fi

if $bake && [ "$base_ami" = "$PLACEHOLDER_AMI" ]; then
  echo "refused: base_ami_id is still the placeholder $PLACEHOLDER_AMI." >&2
  echo "Run scripts/find-base-ami.sh <region> and pin its ImageId in common.pkrvars.hcl." >&2
  exit 4
fi

echo "ok: prefix='${prefix}' git_commit=${commit} base_ami_id=${base_ami}"
