#!/usr/bin/env bats
# installers/lib/verify-signature.sh with a REAL gpg and throw-away keys (no network).

load test_helper

setup_file() {
  export GNUPGHOME="$BATS_FILE_TMPDIR/signer"
  mkdir -m 700 "$GNUPGHOME"
  gen() { gpg --batch --quiet --passphrase '' --quick-gen-key "$1" ed25519 sign never; }
  fpr_of() { gpg --with-colons --list-keys "$1" | sed -n 's/^fpr:*\([0-9A-F]*\):$/\1/p' | sed -n 1p; }
  gen 'Vendor <vendor@example.invalid>'
  gen 'Attacker <attacker@example.invalid>'
  VENDOR_FPR=$(fpr_of vendor@example.invalid)
  ATTACKER_FPR=$(fpr_of attacker@example.invalid)
  export VENDOR_FPR ATTACKER_FPR
  gpg --batch --armor --export "$VENDOR_FPR" >"$BATS_FILE_TMPDIR/vendor.asc"
  gpg --batch --armor --export "$ATTACKER_FPR" >"$BATS_FILE_TMPDIR/attacker.asc"
  printf 'payload\n' >"$BATS_FILE_TMPDIR/pkg.deb"
  gpg --batch --yes -u "$VENDOR_FPR!" --detach-sign -o "$BATS_FILE_TMPDIR/pkg.deb.sig" "$BATS_FILE_TMPDIR/pkg.deb"
  gpg --batch --yes -u "$ATTACKER_FPR!" --detach-sign -o "$BATS_FILE_TMPDIR/evil.sig" "$BATS_FILE_TMPDIR/pkg.deb"
  # A signing subkey: vendors usually sign with a subkey; the pin is the primary fingerprint.
  gpg --batch --quiet --passphrase '' --quick-add-key "$VENDOR_FPR" ed25519 sign never
  SUB_FPR=$(gpg --with-colons --list-keys "$VENDOR_FPR" | sed -n 's/^fpr:*\([0-9A-F]*\):$/\1/p' | sed -n 2p)
  gpg --batch --armor --export "$VENDOR_FPR" >"$BATS_FILE_TMPDIR/vendor-with-sub.asc"
  gpg --batch --yes -u "$SUB_FPR!" --detach-sign -o "$BATS_FILE_TMPDIR/pkg.deb.subsig" "$BATS_FILE_TMPDIR/pkg.deb"
}

setup() {
  V="$REPO_ROOT/installers/lib/verify-signature.sh"
  D="$BATS_FILE_TMPDIR"
}

@test "a good signature by the pinned key passes" {
  run "$V" "$D/pkg.deb" "$D/pkg.deb.sig" "$D/vendor.asc" "$VENDOR_FPR"
  assert_success
  assert_output --partial "good signature on pkg.deb"
}

@test "the docs' grouped, lower-case fingerprint form is accepted" {
  # shellcheck disable=SC2001 # groups of four need a regex, not a substitution
  grouped=$(sed 's/.\{4\}/& /g' <<<"$VENDOR_FPR" | tr '[:upper:]' '[:lower:]')
  run "$V" "$D/pkg.deb" "$D/pkg.deb.sig" "$D/vendor.asc" "$grouped"
  assert_success
}

@test "a signature by a subkey of the pinned primary key passes" {
  run "$V" "$D/pkg.deb" "$D/pkg.deb.subsig" "$D/vendor-with-sub.asc" "$VENDOR_FPR"
  assert_success
}

@test "a tampered file is rejected (exit 5)" {
  cp "$D/pkg.deb" "$BATS_TEST_TMPDIR/pkg.deb"
  printf 'x' >>"$BATS_TEST_TMPDIR/pkg.deb"
  run "$V" "$BATS_TEST_TMPDIR/pkg.deb" "$D/pkg.deb.sig" "$D/vendor.asc" "$VENDOR_FPR"
  assert_failure 5
  assert_output --partial BADSIG
}

@test "a valid signature by another key, shipped with that key, is rejected (exit 4)" {
  run "$V" "$D/pkg.deb" "$D/evil.sig" "$D/attacker.asc" "$VENDOR_FPR"
  assert_failure 4
}

@test "a key file holding both keys still only accepts the pinned signer (exit 5)" {
  cat "$D/vendor.asc" "$D/attacker.asc" >"$BATS_TEST_TMPDIR/both.asc"
  run "$V" "$D/pkg.deb" "$D/evil.sig" "$BATS_TEST_TMPDIR/both.asc" "$VENDOR_FPR"
  assert_failure 5
  assert_output --partial "expected $VENDOR_FPR"
}

@test "a placeholder or empty pin fails closed (exit 3)" {
  run "$V" "$D/pkg.deb" "$D/pkg.deb.sig" "$D/vendor.asc" ""
  assert_failure 3
  run "$V" "$D/pkg.deb" "$D/pkg.deb.sig" "$D/vendor.asc" "<SET-ME>"
  assert_failure 3
}

@test "a missing signature file is a usage error (exit 2)" {
  run "$V" "$D/pkg.deb" "$D/missing.sig" "$D/vendor.asc" "$VENDOR_FPR"
  assert_failure 2
}

@test "the caller's keyring is never modified" {
  before=$(gpg --with-colons --list-keys | sed -n 's/^fpr:*\([0-9A-F]*\):$/\1/p' | sort)
  run "$V" "$D/pkg.deb" "$D/pkg.deb.sig" "$D/vendor.asc" "$VENDOR_FPR"
  assert_success
  after=$(gpg --with-colons --list-keys | sed -n 's/^fpr:*\([0-9A-F]*\):$/\1/p' | sort)
  assert_equal "$after" "$before"
}
