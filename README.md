# prj_packer_rabbitmq

A Packer project that bakes **`packer-hardened-rabbitmq-ami`**, a hardened, ready-to-run **RabbitMQ 4.x AMI on Debian 13**.

A node launched from the image comes up with:
- a hardened OS: devsec `os_hardening` + `ssh_hardening`, IMDSv2 only, SSM instead of open SSH, no baked identity;
- its message topology (users, vhosts, permissions, exchanges, queues, bindings, policies) imported from a RabbitMQ **definitions document** in AWS Secrets Manager;
- its broker data on a separate, encrypted EBS volume, which it formats once and then mounts.

> **Status: in development (phase 001 of 011).** The design, the security controls and the verification ladder (static → unit → local systemd container → real AWS build) are documented as the phases land. Nothing in `make ci` talks to AWS.

## Quick start (local checks only)
```bash
make setup     # uv-managed dev tools + git hooks
make ci        # lint, validate, unit and policy tests, forbidden terms, secret scan
```
Requirements: `uv`, Docker (bats, terraform, gitleaks, actionlint and trivy run from pinned images in `tools/versions.env`), and Packer ≥ 1.11.

## Layout
| Path | What |
|---|---|
| `images/rabbitmq-debian13/` | Packer template (phase 002) |
| `ansible/` | OS hardening layer (phase 003) |
| `installers/` | Shell installers run inside the bake (phases 003–004) |
| `scripts/` | In-bake checks, helpers, guardrails |
| `tools/` | Tool pins and runners |
| `tests/` | Policy tests (pytest), unit tests (bats), container tests (phase 007) |

## Licence
MIT
