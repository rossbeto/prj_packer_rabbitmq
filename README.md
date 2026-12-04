# prj_packer_rabbitmq

A Packer project that bakes **`packer-hardened-rabbitmq-ami`**, a hardened, ready-to-run **RabbitMQ 4.x AMI on Debian 13**.

A node launched from the image comes up with:
- a hardened OS: devsec `os_hardening` + `ssh_hardening`, IMDSv2 only, SSM instead of open SSH, no baked identity;
- its message topology (users, vhosts, permissions, exchanges, queues, bindings, policies) imported from a RabbitMQ **definitions document** in AWS Secrets Manager;
- its broker data on a separate, encrypted EBS volume, which it formats once and then mounts.

> **Status: in development (phase 009 of 011).** The design, the security controls and the verification ladder (static → unit → local systemd container → real AWS build) are documented as the phases land. Nothing in `make ci` talks to AWS.

## Quick start (local checks only)
```bash
make setup     # uv-managed dev tools + git hooks
make ci        # lint (incl. ansible-lint, actionlint, terraform), IaC scan, validate, unit and policy tests, forbidden terms, secret scan
make test-container  # L2: the AMI life cycle in a Debian 13 systemd container (not in ci)
```
Before a first real bake (a human, with their own AWS credentials):
```bash
scripts/find-base-ami.sh eu-west-1   # newest official Debian 13 AMI: pin it in common.pkrvars.hcl
make bake-dev                        # test- image; refused while the placeholder AMI is pinned
scripts/verify-ami.sh <ami-id>       # one root volume, encrypted, IMDSv2, required tags
# then run a node: infra/rabbitmq-node/README.md (secret first, defs-upload, apply, client round trip)
```
CI (GitHub Actions, OIDC, no stored keys): see [docs/ci.md](docs/ci.md).

Requirements: `uv`, Docker (bats, terraform, gitleaks, actionlint and trivy run from pinned images in `tools/versions.env`), and Packer ≥ 1.11.

## Layout
| Path | What |
|---|---|
| `images/rabbitmq-debian13/` | Packer template |
| `ansible/` | OS baseline + devsec hardening (pinned collections: `make galaxy`) |
| `installers/` | Shell installers run inside the bake; `lib/verify-signature.sh` pins vendor keys by fingerprint |
| `scripts/` | In-bake checks, helpers, guardrails |
| `tools/` | Tool pins and runners; `tools/rmqdefs` renders and validates the definitions |
| `definitions/` | `definitions.template.json` (env placeholders, never hashes) |
| `infra/github-oidc/` | Terraform: the GitHub OIDC provider and the least-privilege build role (applied once, by a human) |
| `infra/rabbitmq-node/` | Terraform: one demo node from the AMI (SSM only, AMQP from `client_cidrs`, data volume at launch, definitions secret without its value in state). See its README |
| `.github/workflows/` | `validate.yml` (`make ci`, no credentials), `build-ami.yml` (manual bake via OIDC) |
| `docs/` | CI setup and trust alternatives |
| `tests/` | Policy tests (pytest), unit tests (bats), the L2 systemd container harness |

## Licence
MIT
