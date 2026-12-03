#!/usr/bin/env bash
# Secret scan of the git history and of the working tree (tracked + untracked-not-ignored files),
# with the pinned image from tools/versions.env. Adapted from prj_skeleton.
# The tree scan runs inside a snapshot, so fingerprints are repo-relative (.gitleaksignore).
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
# shellcheck source=tools/versions.env
. tools/versions.env
snapshot=$(mktemp -d "${TMPDIR:-/tmp}/gitleaks-tree.XXXXXX")
trap 'rm -rf -- "${snapshot:?}"' EXIT
git ls-files -z --cached --others --exclude-standard \
  | while IFS= read -r -d '' f; do [ -f "$f" ] && printf '%s\0' "$f"; done \
  | tar --null -T - -cf - | tar -xf - -C "$snapshot"
if git rev-parse --verify -q HEAD >/dev/null; then
  docker run --rm --network none -v "$PWD:/repo:ro" "$GITLEAKS_IMAGE" git --redact --no-banner /repo
fi
docker run --rm --network none -v "$snapshot:/tree:ro" -w /tree "$GITLEAKS_IMAGE" dir --redact --no-banner .
