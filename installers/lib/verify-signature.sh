#!/usr/bin/env bash
# Verify a detached OpenPGP signature against ONE pinned key fingerprint, fail closed.
#
#   verify-signature.sh <file> <signature> <public-key-file> <fingerprint>
#
# The fingerprint, not the key file, is the trust anchor: the key may come from anywhere, but
# the signature must be made by the key whose primary fingerprint is pinned here (copied from
# the vendor's documentation, with the source URL next to the pin). Uses a throw-away keyring;
# the system keyring is never touched.
#
# Exit codes:
#   0 good signature by the pinned key        4 the key file does not hold the pinned key
#   2 usage / missing file                    5 bad, expired-key, revoked-key or wrong-key signature
#   3 empty or malformed fingerprint (a placeholder pin fails here, by design)
set -euo pipefail

GPG=${GPG:-gpg}

if [ "$#" -ne 4 ]; then
  echo "usage: $0 <file> <signature> <public-key-file> <fingerprint>" >&2
  exit 2
fi
file=$1 sig=$2 key=$3
for f in "$file" "$sig" "$key"; do
  if [ ! -f "$f" ]; then
    echo "verify-signature: no such file: $f" >&2
    exit 2
  fi
done

# "FB5D B77F ..." -> "FB5DB77F...": the docs print fingerprints in groups of four.
pinned=$(tr -d ' ' <<<"$4" | tr '[:lower:]' '[:upper:]')
if ! [[ "$pinned" =~ ^[0-9A-F]{40}$ ]]; then
  echo "verify-signature: the pinned fingerprint '$4' is not a 40-hex-digit fingerprint" >&2
  exit 3
fi

gnupghome=$(mktemp -d)
trap 'rm -rf "$gnupghome"' EXIT
gpg_() { "$GPG" --homedir "$gnupghome" --batch --no-tty --quiet "$@"; }

key_fprs=$(gpg_ --with-colons --import-options show-only --import "$key" 2>/dev/null || true)
if ! grep -Eq "^fpr:+${pinned}:" <<<"$key_fprs"; then
  echo "verify-signature: $key does not contain the key $pinned" >&2
  exit 4
fi
gpg_ --import "$key" 2>/dev/null

# Judge by gpg's machine-readable status lines, not its exit code alone:
#   GOODSIG  the signature is cryptographically good
#   VALIDSIG <signing-fpr> ... <primary-fpr>: made by which key (subkeys sign too)
#   EXPKEYSIG / REVKEYSIG: good, but by an expired or revoked key -> rejected (rotate the pin)
status=$(gpg_ --status-fd 1 --verify "$sig" "$file" 2>/dev/null || true)
if grep -Eq '^\[GNUPG:\] (EXPKEYSIG|REVKEYSIG|BADSIG|ERRSIG)' <<<"$status"; then
  echo "verify-signature: $(grep -E '^\[GNUPG:\] (EXPKEYSIG|REVKEYSIG|BADSIG|ERRSIG)' <<<"$status")" >&2
  exit 5
fi
validsig=$(sed -n 's/^\[GNUPG:\] VALIDSIG //p' <<<"$status")
if ! grep -q '^\[GNUPG:\] GOODSIG ' <<<"$status" || [ -z "$validsig" ]; then
  echo "verify-signature: no good signature on $file" >&2
  exit 5
fi
read -r -a fields <<<"$validsig"
signer=${fields[0]} primary=${fields[${#fields[@]} - 1]}
if [ "$signer" != "$pinned" ] && [ "$primary" != "$pinned" ]; then
  echo "verify-signature: signed by $primary, expected $pinned" >&2
  exit 5
fi
echo "verify-signature: good signature on $(basename "$file") by $pinned"
