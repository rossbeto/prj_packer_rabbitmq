#!/usr/bin/env bash
# Boot 1, the bake: the RabbitMQ layer and the phase 006 checks, in the order build.pkr.hcl runs
# them, from copies under /tmp exactly as Packer uploads them. The OS layer (Ansible) is not
# applied here (BACKLOG B-21), so the checks that need it are named and skipped.
set -euo pipefail
LIB_TAG=l2-bake
# shellcheck source=tests/container/in/lib-l2.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib-l2.sh"
: "${RABBITMQ_VERSION:?}" "${ERLANG_VERSION:?}"

cp -r /w/installers /tmp/installers
(cd /tmp/installers/rabbitmq && ./install >/tmp/install.log 2>&1) || {
  tail -30 /tmp/install.log
  fail "the installer failed"
}
rm -rf /tmp/installers
ok "installer (real systemd: daemon-reload + enable)"
assert_file_absent /usr/sbin/policy-rc.d "no hook on this host; none may be left behind"

mkdir -p /tmp/rmq-verify
cp /w/scripts/{lib.sh,smoke-test.sh,security-checks.sh,audit.sh,final-cleanup.sh} /tmp/rmq-verify/
chmod +x /tmp/rmq-verify/*.sh

# The smoke test, unmodified, minus the AWS CLI and SSM agent (not in this image).
SKIP_AWS_CHECKS=1 /tmp/rmq-verify/smoke-test.sh

# Security checks: every function that does not need the OS layer or EC2.
#   skipped: check_sshd, check_sshd_match, check_build_user_group (devsec ssh_hardening and the
#            baseline role; BACKLOG B-21), check_imdsv2 (EC2 only; L3).
(
  export SSH_USERNAME=admin EVIDENCE_DIR=/tmp/rmq-evidence
  # shellcheck source=scripts/security-checks.sh
  . /tmp/rmq-verify/security-checks.sh
  check_no_secrets
  check_units
  check_management_loopback
  check_packages
)
ok "security checks (no secrets, units + sandbox, management loopback, packages)"

# Audit: the real Lynis run and the exact purge. The gate is not applied: this image is not
# hardened (B-21), so its index says nothing about the AMI's.
EVIDENCE_DIR=/tmp/rmq-evidence /tmp/rmq-verify/audit.sh collect
cp /tmp/rmq-evidence/* "$EVIDENCE"/
index=$(sed -n 's/^lynis_hardening_index //p' /tmp/rmq-evidence/versions)
log "Lynis hardening index of the (unhardened) L2 container: $index"

# Final cleanup, unmodified. No cloud-init in this image: `true` stands in for it, so the
# script takes its fallback (empties /etc/machine-id itself).
SSH_USERNAME=admin CLOUD_INIT=true /tmp/rmq-verify/final-cleanup.sh
assert_eq "" "$(cat /etc/machine-id)" "machine-id after the cleanup"
hostkeys=$(compgen -G '/etc/ssh/ssh_host_*' || true)
assert_eq "" "$hostkeys" "host keys after the cleanup"
leftover=$(find /tmp /var/tmp -mindepth 1 -maxdepth 1)
assert_eq "" "$leftover" "/tmp and /var/tmp after the cleanup"
ok "bake complete: image state as the AMI would capture it"
