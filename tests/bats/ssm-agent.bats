#!/usr/bin/env bats
# installers/ssm-agent/install with stubbed curl, dpkg, systemctl and signature check.

# Stub bodies are single-quoted on purpose: they expand when the stub runs, not here.
# shellcheck disable=SC2016
load test_helper


setup() {
  init_stubs
  INSTALL="$REPO_ROOT/installers/ssm-agent/install"
  # curl: IMDS token/region from $IMDS_REGION (empty = IMDS unreachable); downloads write a file.
  make_stub CURL curl '
out=""; url=""
while [ "$#" -gt 0 ]; do case $1 in -o) out=$2; shift 2 ;; -H|-X) shift 2 ;; -*) shift ;; *) url=$1; shift ;; esac; done
case $url in
  */latest/api/token) [ -n "${IMDS_REGION:-}" ] || exit 7; echo token ;;
  */placement/region) echo "$IMDS_REGION" ;;
  *) printf "fake %s\n" "$url" >"$out" ;;
esac'
  make_stub DPKG dpkg 'if [ "$1" = --print-architecture ]; then echo "${FAKE_ARCH:-amd64}"; fi'
  make_stub SYSTEMCTL systemctl ':'
  make_stub VERIFY verify 'exit "${VERIFY_RC:-0}"'
  export SYSTEMD_DIR="$BATS_TEST_TMPDIR/systemd"
  export IMDS_ENDPOINT="http://imds.invalid"
}

@test "downloads the .deb and .sig from the regional bucket of --region" {
  run "$INSTALL" --region eu-north-1
  assert_success
  run cat "$STUB_BIN/curl.calls"
  assert_line --partial "https://s3.eu-north-1.amazonaws.com/amazon-ssm-eu-north-1/latest/debian_amd64/amazon-ssm-agent.deb"
  assert_line --partial "https://s3.eu-north-1.amazonaws.com/amazon-ssm-eu-north-1/latest/debian_amd64/amazon-ssm-agent.deb.sig"
  refute_output --partial "imds.invalid"
}

@test "verifies against the shipped key and the pinned fingerprint before installing" {
  run "$INSTALL" --region eu-west-1
  assert_success
  run cat "$STUB_BIN/verify.calls"
  assert_output --regexp "amazon-ssm-agent\.deb .*amazon-ssm-agent\.deb\.sig .*/installers/ssm-agent/ssm-agent\.asc 1C5B 395C BE5E 74E2 F1CA 2159 2784 DBF3 88D1 9D46$"
  run cat "$STUB_BIN/dpkg.calls"
  assert_line --regexp '^-i .*/amazon-ssm-agent\.deb$'
}

@test "a failed signature check installs nothing" {
  VERIFY_RC=5 run "$INSTALL" --region eu-west-1
  assert_failure 5
  run cat "$STUB_BIN/dpkg.calls"
  refute_output --partial "-i "
  assert_file_not_exist "$STUB_BIN/systemctl.calls"
}

@test "without --region, the region comes from IMDSv2 (token first)" {
  IMDS_REGION=ap-southeast-2 run "$INSTALL"
  assert_success
  run cat "$STUB_BIN/curl.calls"
  assert_line --index 0 --partial "-X PUT"
  assert_line --index 0 --partial "http://imds.invalid/latest/api/token"
  assert_output --partial "amazon-ssm-ap-southeast-2"
}

@test "no --region and no IMDS is exit 3, before any download" {
  run "$INSTALL"
  assert_failure 3
  run cat "$STUB_BIN/curl.calls"
  refute_output --partial "amazonaws.com"
}

@test "a malformed region is refused (exit 3)" {
  run "$INSTALL" --region 'eu-west-1/../x'
  assert_failure 3
}

@test "arm64 is refused (exit 4): no published .deb signature" {
  FAKE_ARCH=arm64 run "$INSTALL" --region eu-west-1
  assert_failure 4
}

@test "the agent is enabled but not started, with the OOM protection drop-in" {
  run "$INSTALL" --region eu-west-1
  assert_success
  run cat "$STUB_BIN/systemctl.calls"
  assert_output "enable amazon-ssm-agent"
  run cat "$SYSTEMD_DIR/amazon-ssm-agent.service.d/override.conf"
  assert_line "OOMScoreAdjust=-1000"
  assert_line "MemoryMin=96M"
}

@test "an unknown option is a usage error (exit 2)" {
  run "$INSTALL" --start
  assert_failure 2
}
