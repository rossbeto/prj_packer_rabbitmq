#!/usr/bin/env bats
# scripts/audit.sh with a fake dpkg database (one "name version" line per installed package),
# a fake apt-get that installs and purges in it, and a fake lynis that writes a report.

# Stub bodies are single-quoted on purpose: they expand when the stub runs, not here.
# shellcheck disable=SC2016
load test_helper

setup() {
  init_stubs
  SCRIPT="$REPO_ROOT/scripts/audit.sh"
  export EVIDENCE_DIR="$BATS_TEST_TMPDIR/evidence"
  export FAKE_DB="$BATS_TEST_TMPDIR/dpkg.db"
  printf '%s\n' "bash 5.2" "openssh-server 1:10.0" "rabbitmq-server 4.0.5" >"$FAKE_DB"
  export FAKE_INDEX=78 FAKE_PURGE=real
  make_stub DPKG_QUERY dpkg-query 'while read -r n v; do printf "ii \t%s\t%s\tamd64\n" "$n" "$v"; done <"$FAKE_DB"
printf "rc \told-config-only\t1.0\tamd64\n"'
  make_stub APT_GET apt-get '
case $1 in
  update) ;;
  install) printf "%s\n" "lynis 3.1.4" "menu 2.1" >>"$FAKE_DB" ;;
  purge)
    shift
    [ "$FAKE_PURGE" = real ] || exit 0
    for p in "$@"; do case $p in -*) ;; *) sed -i "/^$p /d" "$FAKE_DB" ;; esac; done ;;
esac'
  make_stub LYNIS lynis '
while [ $# -gt 0 ]; do [ "$1" = --report-file ] && report=$2; shift; done
{ echo "lynis_version=3.1.4"; if [ -n "$FAKE_INDEX" ]; then echo "hardening_index=$FAKE_INDEX"; fi; } >"$report"'
}

@test "collect: manifest of the image as it is, Lynis report, versions with the index" {
  run "$SCRIPT" collect
  assert_success
  assert_output --partial "Lynis hardening index 78"
  run cat "$EVIDENCE_DIR/packages.txt"
  assert_output $'bash\t5.2\tamd64\nopenssh-server\t1:10.0\tamd64\nrabbitmq-server\t4.0.5\tamd64'
  assert_file_exists "$EVIDENCE_DIR/lynis-report.dat"
  run cat "$EVIDENCE_DIR/versions"
  assert_line "lynis_hardening_index 78"
  run stat -c %a "$EVIDENCE_DIR" "$EVIDENCE_DIR/packages.txt" "$EVIDENCE_DIR/lynis-report.dat"
  assert_output $'755\n644\n644'
  assert_file_not_exists "$EVIDENCE_DIR/.after-lynis"
}

@test "collect purges exactly what the audit installed, nothing else" {
  run "$SCRIPT" collect
  assert_success
  run grep '^purge' "$STUB_BIN/apt-get.calls"
  assert_output "purge -y -qq lynis menu"
  run cat "$FAKE_DB"
  assert_output $'bash 5.2\nopenssh-server 1:10.0\nrabbitmq-server 4.0.5'
}

@test "collect fails if the image no longer matches its manifest after the purge" {
  export FAKE_PURGE=noop
  run "$SCRIPT" collect
  assert_failure
  assert_output --partial "differs from the manifest"
}

@test "collect fails when the report has no hardening index" {
  export FAKE_INDEX=""
  run "$SCRIPT" collect
  assert_failure
  assert_output --partial "no hardening_index"
}

@test "gate: passes at or above the minimum, fails below it, naming both numbers" {
  mkdir -p "$EVIDENCE_DIR"
  echo "hardening_index=70" >"$EVIDENCE_DIR/lynis-report.dat"
  LYNIS_MIN_INDEX=70 run "$SCRIPT" gate
  assert_success
  LYNIS_MIN_INDEX=71 run "$SCRIPT" gate
  assert_failure
  assert_output --partial "index 70 < LYNIS_MIN_INDEX 71"
}

@test "gate fails without a report, and without a minimum" {
  LYNIS_MIN_INDEX=10 run "$SCRIPT" gate
  assert_failure
  mkdir -p "$EVIDENCE_DIR"
  echo "hardening_index=70" >"$EVIDENCE_DIR/lynis-report.dat"
  run "$SCRIPT" gate
  assert_failure
}

@test "an unknown mode is a usage error" {
  run "$SCRIPT" audit
  assert_failure 2
  assert_output --partial "usage"
}
