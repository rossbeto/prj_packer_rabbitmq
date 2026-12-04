# Security controls

What each control protects against, where it is implemented, what checks it, and the highest proof level reached so far (L0 static, L1 unit/policy, L2 systemd container, L3 real AWS: [first-real-build.md](first-real-build.md)). "Where" names a file and the symbol to search for, not a line number, so it survives edits.

Test names refer to `tests/policy/*.py` (pytest), `tests/bats/*.bats`, `infra/*/tests/*.tftest.hcl` and the L2 scenarios in `tests/container/in/`. "In-bake" checks run on every real bake and fail it.

## Image

| # | Control | Threat | Where | Checked by | Level |
|---|---|---|---|---|---|
| 1 | IMDSv2 only, on the builder and on every instance from the AMI | SSRF reaching instance credentials through IMDSv1 | `main.pkr.hcl`: `http_tokens = "required"`, `imds_support = "v2.0"` | `test_imdsv2_is_required_on_the_builder_and_the_ami`; in-bake `check_imdsv2`; `verify-ami.sh` exit 7 | L1 (L3 pending) |
| 2 | Every volume is encrypted, and so is the AMI's snapshot | data at rest readable from a snapshot or a shared volume | `main.pkr.hcl`: `encrypted = true`, `encrypt_boot` | `test_every_volume_is_encrypted`; `verify-ami.sh` exit 6 | L1 |
| 3 | Exactly one block device in the AMI | the builder's scratch volume leaking into every launch (and clashing with `/dev/sdf`) | `main.pkr.hcl`: `ami_block_device_mappings { no_device = true }` | `test_every_extra_launch_device_is_suppressed_in_the_ami`; `verify-ami.sh` exit 5 | L1 |
| 4 | No SSH host keys in the image | every node sharing one host identity (MITM between nodes) | `final-cleanup.sh`: `reset_identity` | `final-cleanup.bats`; `test_cleanup_removes_every_per_build_identity`; L2 bake scenario; L3: two nodes, two fingerprints (U-V31) | L2 |
| 5 | No builder key, and no `authorized_keys` | Packer's temporary key opening every node | `final-cleanup.sh`: `reset_identity` | `final-cleanup.bats`; `test_cleanup_removes_every_per_build_identity` | L2 |
| 6 | No Erlang cookie, mnesia or bootstrap marker in the image | one shared cookie lets any node control any other (inter-node RPC) | `installers/rabbitmq/install` (`.erlang.cookie`); `smoke-test.sh` cleanup | in-bake `check_no_secrets`; L2 first boot: a fresh cookie, 0400 | L2 |
| 7 | No definitions payload in the image | credentials baked into an AMI that may be shared or copied | the payload comes only from Secrets Manager at first boot | in-bake `check_no_secrets`; `test_bootstrap_has_no_user_data_or_plaintext_path`; `test_no_rendered_definitions_committed` | L2 |
| 8 | Per-node identity reset (machine-id, cloud-init state) | duplicate machine-ids (journald, DHCP, monitoring identities) | `final-cleanup.sh`: `reset_identity` | `final-cleanup.bats`; L2 bake: machine-id empty | L2 |
| 9 | Pinned base image, checked against the trusted owner | a look-alike public AMI, or a silent base change between bakes | `main.pkr.hcl`: `data "amazon-ami"` with `image-id` + `owners` | `test_base_image_is_pinned_not_most_recent`; `test_base_ami_id_has_no_default`; `check-release-vars.sh` (placeholder refused) | L1 |
| 10 | Pinned and held packages (RabbitMQ, Erlang), and pinned Packer plugins and Ansible collections | an unreviewed upgrade during the bake or on the node | `common.pkrvars.hcl`; `installers/rabbitmq/install` (`apt-mark hold`); `requirements.yml` | in-bake smoke "versions pinned and held"; `test_amazon_plugin_is_pinned_exactly`; `test_every_collection_is_pinned_exactly` | L2 |
| 11 | Vendor binaries are signature-verified against pinned fingerprints | a tampered AWS CLI or SSM agent download | `installers/lib/verify-signature.sh` | `verify-signature.bats` (a wrong key, a tampered file, a subkey); proven on the real artifacts (U-V15) | L1 + real artifacts |
| 12 | No MTA, no `at`, no unattended-upgrades, no compilers | needless network listeners and a ready-made toolchain for an intruder | `ansible/roles/baseline/tasks/packages.yml` | in-bake `check_packages`; `security-checks.bats` | L1 (L3 pending) |
| 13 | devsec `os_hardening` (sysctl, modules, file permissions, login defs) | known weak OS defaults | `ansible/playbook.yml`, `ansible/vars/os_hardening.yml` | `test_overridden_devsec_variables_exist_upstream`; the Lynis report + gate (`lynis_min_index`); ansible-lint | L0 (L3: U-V05, U-V10) |

## Access

| # | Control | Threat | Where | Checked by | Level |
|---|---|---|---|---|---|
| 14 | SSH: keys only, no root login, no keyboard-interactive, no X11 | password guessing; root-level brute force | `ansible/vars/ssh_hardening.yml` | in-bake `check_sshd` (`sshd -T`) | L1 (L3 pending) |
| 15 | SSH gated by group and network: `AllowGroups ssh-users` from the allowed ranges, `DenyUsers *` from anywhere else | a stolen key used from outside the trusted networks | `ssh_hardening.yml`: `ssh_server_match_address` | `test_default_allows_rfc1918_for_the_group_and_denies_everything_else`; in-bake `check_sshd_match` (`sshd -T -C addr=`); U-V11 closed | L1 (L3: U-V01) |
| 16 | The bake's temporary CIDRs are removed from sshd before the image is cut | a build-time hole left in every node | `final-cleanup.sh`: `strip_build_cidrs`, `assert_build_cidrs_gone` | `final-cleanup.bats` (including over-match cases) | L1 |
| 17 | SSM-first operation: the node module has no key pair, no port 22 and no public IP | an exposed SSH port; key distribution | `infra/rabbitmq-node/main.tf` | `test_node_has_no_key_pair_and_no_public_ip`; `test_node_has_no_ssh_or_management_ingress`; `node.tftest.hcl` | L1 (L3: U-V35) |

## RabbitMQ

| # | Control | Threat | Where | Checked by | Level |
|---|---|---|---|---|---|
| 18 | Management API and UI on 127.0.0.1 only | the admin surface reachable on the network | `rabbitmq.conf`: `management.tcp.ip` | `test_management_listens_on_loopback_only`; in-bake `check_management_loopback`; L2 | L2 |
| 19 | `guest` is loopback-only, and is deleted once a real user exists | the default credential | `rabbitmq.conf`: `loopback_users.guest`; `rmq-definitions-bootstrap.sh` | `rmq-definitions-bootstrap.bats`; L2 first boot | L2 |
| 20 | Only salted SHA-256/512 hashes; md5 refused; passwords never in the repo | weak or reversible credentials; secrets in git | `tools/rmqdefs` (render, validate); the bootstrap's md5 check | rmqdefs pytest (100 % coverage); `rmq-definitions-bootstrap.bats`; gitleaks | L2 (hashes authenticate) |
| 21 | Least-privilege users: a publisher, a consumer, a monitoring operator; nobody configures | an app credential reconfiguring or draining the broker | `definitions/definitions.template.json` | rmqdefs validation rules; L2 `amqp_checks.py` (9 checks, 403s) and the management API (401) | L2 |
| 22 | The broker runs sandboxed (`ProtectSystem`, `PrivateTmp`, `NoNewPrivileges`, …) | a broker compromise reaching the rest of the OS | `rabbitmq-server-hardening.conf` | `test_broker_sandbox_drop_in`; L2: systemd exposure 9.4 → 7.0 (B-25 for more) | L2 |
| 23 | The data volume is mounted `nodev,nosuid,noexec`, and the root disk is never formatted | executables planted in the data dir; destroying the OS disk | `rmq-data-volume.sh` | `rmq-data-volume.bats` (root refusal under all its names, blkid guard); L2 negatives | L2 (L3: U-V13) |
| 24 | Disk-alarm safety: the data volume is at least 10 GiB against `disk_free_limit` 2 GB | publishers blocked forever (a silent outage) | `infra/rabbitmq-node/variables.tf`; `rabbitmq.conf` | `test_data_volume_minimum_leaves_room_above_the_disk_alarm`; in-bake and L2 `rabbitmq-diagnostics check_local_alarms` | L2 |
| 25 | The node reads exactly one secret | a node credential reading other secrets | `infra/rabbitmq-node/main.tf`: `ReadDefinitions` | `node.tftest.hcl` (`secret_wiring`, mutation-checked) | L1 |
| 26 | The secret's value never enters Terraform state | password hashes in plain text in the state file | no `aws_secretsmanager_secret_version`; `make defs-upload` | `test_no_secret_value_in_state` | L1 |
| 27 | AMQP from `client_cidrs` only; never `0.0.0.0/0` | an internet-facing broker | `infra/rabbitmq-node`: `aws_vpc_security_group_ingress_rule.amqp` | `node.tftest.hcl` (`network_is_amqp_only`, `rejects_open_broker`); trivy | L1 |

## Pipeline

| # | Control | Threat | Where | Checked by | Level |
|---|---|---|---|---|---|
| 28 | OIDC with no static keys; the trust is the exact repository **and** environment | a leaked access key; any branch, fork or repository assuming the build role | `infra/github-oidc/main.tf` | `oidc.tftest.hcl` (`trust_is_exact`, mutation-checked); `test_build_job_runs_in_the_trusted_environment` | L1 (L3: U-V09) |
| 29 | A least-privilege build role: tagged launch and terminate, one region | a compromised build terminating or launching anything in the account | `infra/github-oidc/main.tf` | `oidc.tftest.hcl` (`policy_scoping_defaults`) | L1 (L3: U-V34) |
| 30 | A bake cannot be started by a push, a PR or a schedule; by default it creates no AMI | an image built from unreviewed code | `.github/workflows/build-ami.yml` | `test_build_is_dispatch_only`; `test_build_defaults_to_no_ami` | L1 |
| 31 | Only the bake job gets a token; actions pinned by SHA; checkout keeps no credentials; no `${{ }}` in scripts | a supply-chain or template-injection attack in CI | both workflows | `test_workflows.py`; actionlint; zizmor | L1 |
| 32 | A release only from a clean, committed HEAD | an image that cannot be traced to a commit | `scripts/check-release-vars.sh`; `make bake-release` | `check-release-vars.bats`; `verify-ami.sh` exit 9 | L1 |
| 33 | No employer or internal names; no secrets in history | leaking internal names or credentials in a public repository | `scripts/forbidden_terms.py` (a hashed list), `scripts/gitleaks.sh`, pre-commit | `make forbidden-terms gitleaks` (every commit and message) | L1 |
| 34 | IaC misconfiguration scan | insecure defaults in Terraform | `make scan-iac` (trivy) | 0 findings; one justified ignore (egress 443 without endpoints) | L0 |

## Known gaps (in the backlog, not hidden)
- **Plain AMQP on 5672.** TLS is B-01, the biggest remaining item. Until then, use the broker only inside the VPC.
- **Broker exposure score 7.0.** B-25 aims lower.
- **No CIS scan.** Lynis only (B-24).
- **No alerting** on the disk and memory alarms yet (B-30, [operations.md](operations.md)).
