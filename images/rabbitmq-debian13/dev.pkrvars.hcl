# Development build from a laptop. Pass common.pkrvars.hcl first:
#   make bake-dev            (or: packer build -var-file=common.pkrvars.hcl -var-file=dev.pkrvars.hcl .)
#
# The test- prefix keeps a development image from ever being mistaken for (or pinned as) a
# release. Development images are short-lived: deprecate them quickly and delete by hand.
extra_prefix       = "test-"
ami_deprecate_days = 14
ssh_interface      = "public_ip"
