# prj_packer_rabbitmq

A Packer project that bakes **`packer-hardened-rabbitmq-ami`**, a hardened, ready-to-run **RabbitMQ 4.x AMI on Debian 13**.

A node launched from the image comes up with:
- a hardened OS: devsec `os_hardening` + `ssh_hardening`, IMDSv2 only, SSM instead of open SSH, no baked identity;
- its message topology (users, vhosts, permissions, exchanges, queues, bindings, policies) imported from a RabbitMQ **definitions document** in AWS Secrets Manager;
- its broker data on a separate, encrypted EBS volume, which it formats once and then mounts.

> **Status: in development (phase 004 of 011).** The design, the security controls and the verification ladder (static → unit → local systemd container → real AWS build) are documented as the phases land. Nothing in `make ci` talks to AWS.

## Quick start (local checks only)
```bash
make setup     # uv-managed dev tools + git hooks
make ci        # lint (incl. ansible-lint), validate, unit and policy tests, forbidden terms, secret scan
```
Before a first real bake (a human, with their own AWS credentials):
```bash
scripts/find-base-ami.sh eu-west-1   # newest official Debian 13 AMI: pin it in common.pkrvars.hcl
make bake-dev                        # test- image; refused while the placeholder AMI is pinned
scripts/verify-ami.sh <ami-id>       # one root volume, encrypted, IMDSv2, required tags
```
Requirements: `uv`, Docker (bats, terraform, gitleaks, actionlint and trivy run from pinned images in `tools/versions.env`), and Packer ≥ 1.11.

## Layout
| Path | What |
|---|---|
| `images/rabbitmq-debian13/` | Packer template (phase 002) |
| `ansible/` | OS baseline + devsec hardening (pinned collections: `make galaxy`) |
| `installers/` | Shell installers run inside the bake; `lib/verify-signature.sh` pins vendor keys by fingerprint |
| `scripts/` | In-bake checks, helpers, guardrails |
| `tools/` | Tool pins and runners |
| `tests/` | Policy tests (pytest), unit tests (bats), container tests (phase 007) |

## Licence
MIT
