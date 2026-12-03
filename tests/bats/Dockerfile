# Test image for the bats suite: the pinned bats image (tools/versions.env BATS_IMAGE) plus the
# tools the scripts under test need. Built by `make test-bats` as BATS_JQ_IMAGE (a local tag).
# The base is digest-pinned; the apk packages come from that Alpine release's repository.
ARG BATS_IMAGE
FROM ${BATS_IMAGE}
RUN apk add --no-cache jq gnupg
