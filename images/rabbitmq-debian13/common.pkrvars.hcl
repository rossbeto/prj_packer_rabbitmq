# Shared by ALL builds. Always pass it FIRST:
#   packer build -var-file=common.pkrvars.hcl -var-file=dev.pkrvars.hcl .
#
# These pins are what makes two bakes comparable. They do not make them identical: transitive
# apt dependencies of the pinned packages still float in the Debian archive between bakes.

region = "eu-west-1"

# PLACEHOLDER -- replace before the first real build. A syntactically valid fake id, so
# `packer validate` runs without AWS. Run:  scripts/find-base-ami.sh eu-west-1
# and paste its ImageId here (and RootDeviceName into root_device_name if it is not /dev/xvda).
# The bake targets refuse to run while this placeholder is set.
base_ami_id = "ami-0123456789abcdef0"

# RabbitMQ 4.0.x and Erlang 27 as shipped by Debian 13 (trixie). Checked installable together
# (apt-get install -s, debian:trixie container) on 2026-12-04; erlang-base moved from deb13u3 to
# deb13u4 (trixie-security) since the reference build. Debian keeps only the CURRENT version per suite:
# after a point release these exact versions disappear and apt fails with
# "Version '...' for 'rabbitmq-server' was not found". The installer prints `apt-cache policy`
# first; re-pin to its candidate, or see docs/operations.md for the snapshot.debian.org option.
rabbitmq_version = "4.0.5-6+deb13u2"
erlang_version   = "1:27.3.4.1+dfsg-1+deb13u4"
