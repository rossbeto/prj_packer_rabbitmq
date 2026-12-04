#!/usr/bin/env bash
# Static checks and the mocked tests of a Terraform module, in the pinned TERRAFORM_IMAGE.
#   tools/terraform-check.sh <module dir>          fmt -check, init, validate, test
#   tools/terraform-check.sh <module dir> --lock   print a fresh .terraform.lock.hcl (stdout)
# Nothing here talks to AWS: `terraform test` runs against mock_provider "aws", and init only
# downloads the provider from the registry (the one network access; cached in build/).
# The repository is mounted read-only; the module is copied into the container's /tmp, so no
# .terraform/ ever appears in the checkout. init uses -lockfile=readonly: a provider that does
# not match the committed lock file fails the check.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=tools/versions.env
. "$ROOT/tools/versions.env"
module=${1:?usage: terraform-check.sh <module dir> [--lock]}
mode=${2:-check}
[ -f "$ROOT/$module/versions.tf" ] || { echo "no Terraform module at $module" >&2; exit 2; }
cache="$ROOT/build/terraform-plugin-cache"
mkdir -p "$cache"

# The scripts run INSIDE the container, so $MODULE must not expand here.
case "$mode" in
  check)
    # shellcheck disable=SC2016
    script='set -eu
      cp -R "/w/$MODULE" /tmp/m && cd /tmp/m
      terraform fmt -check -recursive -diff
      terraform init -backend=false -input=false -lockfile=readonly
      terraform validate
      terraform test'
    ;;
  --lock)
    # shellcheck disable=SC2016
    script='set -eu
      cp -R "/w/$MODULE" /tmp/m && cd /tmp/m
      terraform providers lock -platform=linux_amd64 -platform=linux_arm64 -platform=darwin_amd64 -platform=darwin_arm64 >&2
      cat .terraform.lock.hcl'
    ;;
  *) echo "unknown mode: $mode" >&2; exit 2 ;;
esac

exec docker run --rm -u "$(id -u):$(id -g)" \
  -e MODULE="$module" -e HOME=/tmp -e TF_IN_AUTOMATION=1 -e CHECKPOINT_DISABLE=1 \
  -e TF_PLUGIN_CACHE_DIR=/cache \
  -v "$ROOT:/w:ro" -v "$cache:/cache" \
  --entrypoint /bin/sh "$TERRAFORM_IMAGE" -c "$script"
