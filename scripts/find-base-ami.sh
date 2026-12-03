#!/usr/bin/env bash
# Print the newest official Debian 13 (trixie) amd64 AMI in a region, to pin as base_ami_id.
# Read-only: one `aws ec2 describe-images` call. Needs credentials with ec2:DescribeImages.
#
#   scripts/find-base-ami.sh [region] [owner]
#     region  default: $AWS_REGION, else eu-west-1
#     owner   default: amazon
#
# Owner. Debian's cloud team publishes the official images. Two ways to select them:
#   amazon        the alias the reference build used and verified for Debian 13
#   136693071363  Debian's own publisher account, listed on https://wiki.debian.org/Cloud/AmazonEC2Image
# (verify) Run both once; they should return the same ImageId. Whichever you trust, put the
# same value in base_ami_owners so the Packer data source checks the pinned id against it.
#
# Naming. Releases are named debian-13-amd64-YYYYMMDD-NNNN. "daily" and "backports" variants
# are excluded: they are not point releases.
set -euo pipefail

region=${1:-${AWS_REGION:-eu-west-1}}
owner=${2:-amazon}
AWS=${AWS:-aws}

if ! json=$("$AWS" ec2 describe-images \
  --region "$region" \
  --owners "$owner" \
  --filters \
  "Name=name,Values=debian-13-amd64-*" \
  "Name=architecture,Values=x86_64" \
  "Name=root-device-type,Values=ebs" \
  "Name=virtualization-type,Values=hvm" \
  "Name=state,Values=available" \
  --output json); then
  echo "describe-images failed (credentials? region $region?)" >&2
  exit 2
fi

if ! latest=$(jq -er '
    [.Images[] | select(.Name | test("daily|backports") | not)]
    | sort_by(.CreationDate) | last
    | select(. != null)
    | [.ImageId, .Name, .CreationDate, .RootDeviceName, .OwnerId] | @tsv' <<<"$json"); then
  echo "no Debian 13 amd64 image found for owner $owner in $region" >&2
  exit 3
fi

IFS=$'\t' read -r id name created root_dev owner_id <<<"$latest"
cat <<EOF
ImageId         $id
Name            $name
CreationDate    $created
RootDeviceName  $root_dev
OwnerId         $owner_id

# images/rabbitmq-debian13/common.pkrvars.hcl
base_ami_id = "$id" # $name
EOF
if [ "$root_dev" != "/dev/xvda" ]; then
  echo "root_device_name = \"$root_dev\" # differs from the default /dev/xvda"
fi
