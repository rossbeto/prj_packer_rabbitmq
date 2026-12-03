# Release build (CI or a deliberate local release). Pass common.pkrvars.hcl first, and the commit:
#   packer build -var-file=common.pkrvars.hcl -var-file=release.pkrvars.hcl \
#     -var "git_commit=$(git rev-parse HEAD)" .
# A release without a real git_commit is refused by the variable validation.
extra_prefix       = ""
ami_deprecate_days = 180
