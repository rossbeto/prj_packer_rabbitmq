# Architecture

`packer-hardened-rabbitmq-ami` is a Debian 13 image with the devsec hardening baseline and a pinned RabbitMQ 4. It configures itself on first boot: an EBS data volume it formats once, and RabbitMQ definitions (users, permissions, topology) it reads from Secrets Manager. Nothing secret is baked in.

## The bake, layer by layer
Packer's `amazon-ebs` builder launches the pinned official Debian 13 image. It then runs these steps in order (`images/rabbitmq-debian13/build.pkr.hcl`; `tests/policy/test_build_order.py` enforces the order).

| # | Layer | Where | What |
|---|---|---|---|
| 1 | apt baseline | `installers/apt-baseline/install` | non-interactive debconf, a dpkg lock timeout, Debian's own DEB822 sources |
| 2 | SSM agent | `installers/ssm-agent/install` | the regional `.deb`, signature-verified, plus an OOM-protection drop-in |
| 3 | OS baseline + hardening | `ansible/playbook.yml` | package allow-list and removals, the `ssh-users` group, UTC, locale, ulimits, the cloud-init default user, the AWS CLI v2 (PGP-verified); then devsec `os_hardening` + `ssh_hardening` at pinned versions; then OS update and autoremove |
| 4 | RabbitMQ | `installers/rabbitmq/install` | `rabbitmq-server` + `erlang-base` pinned and held; `rabbitmq.conf`; plugins; logrotate; the data-volume and definitions-bootstrap units; the systemd sandbox drop-in |
| 5 | In-bake verification | `scripts/smoke-test.sh`, `security-checks.sh`, `audit.sh collect` | the broker serves, a round trip, a definitions import, the data-volume guard, the root-disk refusal; `sshd -T`, no secrets, IMDS, the units, management on loopback, the packages; a Lynis report and a package manifest |
| 6 | Evidence download, gate | `file` (download), `audit.sh gate` | evidence goes to `build/evidence/<ami>/` **before** the Lynis gate, so a failing bake still leaves its report |
| 7 | Final cleanup | `scripts/final-cleanup.sh` (always last) | build CIDRs out of sshd; Packer's key, host keys, cloud-init state, machine-id, logs, apt lists, temp files. (The Erlang cookie, mnesia and the marker are already gone: the installer and the smoke test remove them, and `check_no_secrets` asserts it) |

The builder has a second, scratch EBS volume at the data device name. The bake exercises the data-volume unit on it, and `ami_block_device_mappings { no_device = true }` keeps it out of the image. `scripts/verify-ami.sh` checks from the outside that the AMI has exactly one block device.

```mermaid
flowchart LR
  base[Debian 13 official AMI<br/>pinned id + owner] --> apt[apt baseline] --> ssm[SSM agent] --> ans[Ansible: baseline<br/>+ devsec hardening] --> rmq[RabbitMQ layer<br/>pinned, held, sandboxed]
  rmq --> verify[smoke + security<br/>+ Lynis collect] --> dl[download evidence] --> gate[Lynis gate] --> clean[final cleanup] --> ami[(AMI: 1 encrypted<br/>volume, IMDSv2)]
```

## First boot of a node
```mermaid
flowchart TD
  lfs[local-fs.target] --> dv["rmq-data-volume.service<br/>find /dev/sdf (never the root disk)<br/>mkfs only if blank, mount LABEL=rabbitmq-data<br/>nodev,nosuid,noexec"]
  dv -->|Requires + After| broker["rabbitmq-server.service<br/>sandbox drop-in<br/>management on 127.0.0.1"]
  broker -->|After + Requires| boot["rmq-definitions-bootstrap.service (once)<br/>tag RabbitMQDefinitionsSecret (IMDS, else DescribeTags)<br/>→ Secrets Manager → validate → import → wait until it lands<br/>→ delete guest → done marker"]
  ssmdoc["SSM document RmqApplyDefinitions<br/>--force --source=secret"] -.re-apply.-> boot
```
- **No ordering against cloud-init.** Both directions were tried in the reference project, and both broke the boot (the unit file explains why). A policy test forbids it.
- **The bootstrap fails safely.** If the secret is missing, empty or invalid, no marker is written, `guest` stays (loopback only), and the broker keeps serving with no remote users. The next boot, or the SSM document, tries again.
- **"Imported" means it landed.** The import is asynchronous: the script polls until every user, exchange and queue of the payload exists in its vhost **and every user's current password hash is the payload's**, and only then writes the marker. The hash check is what makes a re-apply (a rotation) wait: there, the users already exist before the import has run.

## The data volume (D-30, D-31)
- The consumer attaches it **at launch** (`infra/rabbitmq-node`: `ebs_block_device`, `/dev/sdf`). It then exists before `local-fs.target`, so there is no attach race.
- `rmq-data-volume.sh` looks for the volume in this order:
  1. something already mounted there: nothing to do;
  2. a filesystem with the label: mount it;
  3. the candidates: `/dev/sdf` (the amazon-ec2-utils link), the NVMe EBS by-id links, then the single unused non-root disk.
- The **root disk is refused** under any of its names. `mkfs` only runs on a device with no signature (`blkid`), so a reboot never reformats.
- With no volume, the broker runs on the root disk and logs a warning. Set `RMQ_DATA_VOLUME_REQUIRED=true` to fail the boot instead.
- **Size.** `disk_free_limit.absolute = 2GB`. Below that the broker raises a disk alarm, which **blocks every publisher**: L2 saw a 22-minute hang. The node module enforces at least 10 GiB (default 20).

## Definitions flow
```
definitions/definitions.template.json   (@env:USERA_PASSWORD placeholders; committed)
        │  make defs            rmqdefs render + validate (salted SHA-256; md5 refused)
        ▼
build/definitions.json  (0600, git-ignored: hashes, never passwords)
        │  make defs-upload SECRET=<arn>     (a human; aws secretsmanager put-secret-value)
        ▼
Secrets Manager secret  (Terraform creates it EMPTY: no value in the state)
        │  first boot, or the SSM document
        ▼
rmq-definitions-bootstrap.sh → rabbitmqctl import_definitions → landed? → marker
```
The demo users live on the vhost `demo`:

| User | Role | configure / write / read |
|---|---|---|
| `userA` | publisher | `^$` / `^orders\.events$` / `^$` |
| `userB` | consumer | `^$` / `^$` / `^orders\.(audit\|billing)$` |
| `userC` | operator | `monitoring` tag, `^$` everywhere: the API, never a message |
| `userAdmin` | optional | rendered only when `USERADMIN_PASSWORD` is set |

## Credentials model
| Where | How credentials arrive | Scope |
|---|---|---|
| Laptop (`make bake-dev`) | your own session (`aws sso login`, `AWS_PROFILE`) | yours. Ideally assume the CI build role (L-33) |
| GitHub Actions (`build-ami.yml`) | GitHub OIDC → `infra/github-oidc` role, only in the `ami-build` environment | the Packer minimum: tagged launch and terminate, one region |
| The builder instance | none (no instance profile), except in `session_manager` mode | — |
| The node at run time | instance profile from `infra/rabbitmq-node` | SSM core, `GetSecretValue` on **one** ARN, `DescribeTags` |

No long-lived access key exists anywhere. The only secret value (the definitions with their hashes) goes from a local render straight into Secrets Manager.

## Proof levels
| Level | What | Command |
|---|---|---|
| L0 | static: lint, `packer validate` (including runs that must fail), actionlint and zizmor, terraform fmt and validate, trivy | `make lint validate scan-iac` |
| L1 | unit: pytest (policy and rmqdefs), bats (every shell script), `terraform test` with mocked providers | `make test lint-terraform` |
| L2 | the AMI life cycle in a Debian 13 **systemd** container: bake scripts, 4 real boots, loop-device data volumes, AMQP | `make test-container` |
| L3 | a real AWS bake and node | [first-real-build.md](first-real-build.md) (a human) |
