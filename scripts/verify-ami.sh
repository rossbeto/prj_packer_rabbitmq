#!/usr/bin/env bash
# Post-bake checks of a finished AMI, from the outside (what the bake cannot check on itself).
# Read-only: one `aws ec2 describe-images` call. Run it after every bake that created an AMI.
#
#   scripts/verify-ami.sh <ami-id> [region]
#
# Each failure has its own exit code, so CI logs say what broke:
#   2 usage / describe-images failed      6 a block device is not encrypted
#   3 image not found                     7 IMDSv2 is not required by default
#   4 image not available                 8 a required tag is missing
#   5 not exactly one EBS block device    9 a release image carries GitCommit=local
#     (the builder scratch volume leaked: ami_block_device_mappings no_device)
set -euo pipefail

REQUIRED_TAGS=(Name ImageName Project Owner ManagedBy GitCommit BaseAmiId BaseAmiName
  RabbitMQVersion ErlangVersion BuildTimestamp)
DEV_PREFIX="test-"
AWS=${AWS:-aws}

ami=${1:-}
region=${2:-${AWS_REGION:-eu-west-1}}
if ! [[ "$ami" =~ ^ami-[0-9a-f]{8,17}$ ]]; then
  echo "usage: $0 <ami-id> [region]" >&2
  exit 2
fi

if ! json=$("$AWS" ec2 describe-images --region "$region" --image-ids "$ami" --output json); then
  echo "FAIL describe-images $ami in $region" >&2
  exit 2
fi

image=$(jq -c '.Images[0] // empty' <<<"$json")
if [ -z "$image" ]; then
  echo "FAIL $ami not found in $region" >&2
  exit 3
fi
name=$(jq -r '.Name' <<<"$image")
echo "image $ami ($name)"

state=$(jq -r '.State' <<<"$image")
if [ "$state" != "available" ]; then
  echo "FAIL state=$state: $(jq -r '.StateReason.Message // "no reason given"' <<<"$image")" >&2
  exit 4
fi
echo "ok   state available"

ebs_count=$(jq '[.BlockDeviceMappings[] | select(.Ebs != null)] | length' <<<"$image")
if [ "$ebs_count" -ne 1 ]; then
  echo "FAIL $ebs_count EBS block devices, expected 1 (root only):" >&2
  jq -r '.BlockDeviceMappings[] | select(.Ebs != null) | "     \(.DeviceName) \(.Ebs.SnapshotId)"' <<<"$image" >&2
  exit 5
fi
echo "ok   one EBS block device"

unencrypted=$(jq -r '[.BlockDeviceMappings[] | select(.Ebs != null and .Ebs.Encrypted != true) | .DeviceName] | join(" ")' <<<"$image")
if [ -n "$unencrypted" ]; then
  echo "FAIL not encrypted: $unencrypted" >&2
  exit 6
fi
echo "ok   snapshots encrypted"

imds=$(jq -r '.ImdsSupport // "unset"' <<<"$image")
if [ "$imds" != "v2.0" ]; then
  echo "FAIL ImdsSupport=$imds, expected v2.0" >&2
  exit 7
fi
echo "ok   IMDSv2 required"

missing=()
for tag in "${REQUIRED_TAGS[@]}"; do
  if ! jq -e --arg k "$tag" 'any(.Tags[]?; .Key == $k)' <<<"$image" >/dev/null; then
    missing+=("$tag")
  fi
done
if [ "${#missing[@]}" -gt 0 ]; then
  echo "FAIL missing tags: ${missing[*]}" >&2
  exit 8
fi
echo "ok   required tags present"

commit=$(jq -r '(.Tags[]? | select(.Key == "GitCommit") | .Value) // ""' <<<"$image")
if [[ "$name" != "$DEV_PREFIX"* ]] && [ "$commit" = "local" ]; then
  echo "FAIL release image $name has GitCommit=local" >&2
  exit 9
fi
echo "ok   GitCommit=$commit"
echo "PASS $ami"
