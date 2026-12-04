#!/usr/bin/env bash
# Audit evidence for the bake: run as root ON THE BUILDER.
#
#   audit.sh collect   package manifest, versions, then a Lynis audit; Lynis and everything it
#                      pulled in are purged again, so the image is exactly the manifest.
#   audit.sh gate      fail if the Lynis hardening index is below LYNIS_MIN_INDEX.
#
# Two steps on purpose: the build downloads the evidence BETWEEN them, so a failing index still
# leaves its report on the operator's machine (a failed provisioner stops the build before any
# later download would run).
set -euo pipefail
LIB_TAG=audit
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EVIDENCE_DIR=${EVIDENCE_DIR:-/tmp/rmq-evidence}
APT_GET=${APT_GET:-apt-get}
DPKG_QUERY=${DPKG_QUERY:-dpkg-query}
LYNIS=${LYNIS:-lynis}

# One "name<TAB>version<TAB>arch" line per INSTALLED package, sorted.
installed_packages() {
  local out
  # shellcheck disable=SC2016 # a dpkg-query format, expanded by dpkg-query
  out=$("$DPKG_QUERY" -W -f='${db:Status-Abbrev}\t${Package}\t${Version}\t${Architecture}\n')
  awk -F'\t' '$1 ~ /^ii/ {print $2 "\t" $3 "\t" $4}' <<<"$out" | sort
}

# Package names in the second listing but not in the first (what an install pulled in).
added_packages() { # <before file> <after file>
  comm -13 <(cut -f1 "$1") <(cut -f1 "$2")
}

# The hardening_index value from a Lynis report, or nothing.
lynis_index() { # <report file>
  sed -n 's/^hardening_index=\([0-9]\+\)$/\1/p' "$1"
}

collect() {
  mkdir -p "$EVIDENCE_DIR"
  installed_packages >"$EVIDENCE_DIR/packages.txt"
  log "package manifest: $(grep -c . "$EVIDENCE_DIR/packages.txt") packages"
  cat /etc/rmq-ami/versions /etc/rmq-ami/build-info >"$EVIDENCE_DIR/versions" 2>/dev/null || true

  # final-cleanup removes the apt lists; the smoke test needed them too.
  "$APT_GET" update -qq
  "$APT_GET" install -y -qq --no-install-recommends lynis >/dev/null
  installed_packages >"$EVIDENCE_DIR/.after-lynis"
  local added
  added=$(added_packages "$EVIDENCE_DIR/packages.txt" "$EVIDENCE_DIR/.after-lynis")
  log "installed for the audit only: ${added//$'\n'/ }"

  # --quick: no pauses. Report and log in the evidence directory, not in /var/log.
  "$LYNIS" audit system --quick --no-colors \
    --report-file "$EVIDENCE_DIR/lynis-report.dat" --logfile "$EVIDENCE_DIR/lynis.log" >/dev/null

  # Purge exactly what the audit added (not a blanket autoremove), then prove it.
  if [ -n "$added" ]; then
    mapfile -t pkgs <<<"$added"
    "$APT_GET" purge -y -qq "${pkgs[@]}" >/dev/null
  fi
  installed_packages >"$EVIDENCE_DIR/.after-purge"
  if ! cmp -s "$EVIDENCE_DIR/packages.txt" "$EVIDENCE_DIR/.after-purge"; then
    diff "$EVIDENCE_DIR/packages.txt" "$EVIDENCE_DIR/.after-purge" >&2 || true
    fail "the package set differs from the manifest after purging the audit tools"
  fi
  rm -f "$EVIDENCE_DIR/.after-lynis" "$EVIDENCE_DIR/.after-purge"

  local index
  index=$(lynis_index "$EVIDENCE_DIR/lynis-report.dat")
  [ -n "$index" ] || fail "no hardening_index in the Lynis report"
  printf 'lynis_hardening_index %s\n' "$index" >>"$EVIDENCE_DIR/versions"
  # The build user downloads these files over SFTP.
  chmod 0755 "$EVIDENCE_DIR"
  chmod 0644 "$EVIDENCE_DIR"/*
  ok "evidence in $EVIDENCE_DIR (Lynis hardening index $index)"
}

gate() {
  local min=${LYNIS_MIN_INDEX:?} index
  index=$(lynis_index "$EVIDENCE_DIR/lynis-report.dat")
  [ -n "$index" ] || fail "no hardening_index in $EVIDENCE_DIR/lynis-report.dat"
  if [ "$index" -lt "$min" ]; then
    fail "Lynis hardening index $index < LYNIS_MIN_INDEX $min (report: build/evidence/)"
  fi
  ok "Lynis hardening index $index >= $min"
}

main() {
  case "${1:-}" in
    collect) collect ;;
    gate) gate ;;
    *)
      echo "usage: audit.sh collect|gate" >&2
      exit 2
      ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
