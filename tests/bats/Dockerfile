# Test image for the bats suite: the pinned bats image (tools/versions.env BATS_IMAGE) plus the
# tools the scripts under test need. Built by `make test-bats` as BATS_JQ_IMAGE (a local tag).
# The base is digest-pinned; the apk packages come from that Alpine release's repository.
ARG BATS_IMAGE
FROM ${BATS_IMAGE}
# GNU coreutils, findutils and sed, and mawk as `awk` (Debian's default awk): the scripts run on
# Debian, so the tests use the same tool flavours (busybox lacks e.g. chmod --reference).
RUN apk add --no-cache jq gnupg coreutils findutils sed mawk \
 && ln -s /usr/bin/mawk /usr/local/bin/awk
