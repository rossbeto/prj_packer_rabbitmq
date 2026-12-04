# AGENTS.md

Guidance for coding agents working in this repository.

## What this is
A Packer project that bakes the AMI `packer-hardened-rabbitmq-ami`: Debian 13 + devsec hardening + RabbitMQ 4.x, with a first-boot definitions import and an EBS data volume. See `README.md`.

## Map
| Path | What | Phase |
|---|---|---|
| `images/rabbitmq-debian13/` | Packer HCL: source, build, variables, pkrvars | 002 |
| `ansible/` | OS baseline + devsec hardening (Packer ansible provisioner) | 003 |
| `installers/<name>/install` | Shell installers copied into the builder and run as root | 003–004 |
| `scripts/` | In-bake checks (smoke, security, audit, final cleanup), helpers, guardrails | 001, 006 |
| `tools/rmqdefs/` | uv workspace package `rmqdefs`: hash, render, validate, diff definitions | 005 |
| `definitions/` | `definitions.template.json` (`@env:` placeholders, never hashes) + README | 005 |
| `tools/versions.env` | **Every pinned tool image.** `tools/run-in-container.sh <KEY> -- args` runs one | 001 |
| `tests/policy/` | pytest: repository rules | 001+ |
| `tests/bats/` | bats unit tests for shell scripts (load `test_helper`) | 001+ |

## Proof ladder
- **L0** static: `make lint validate`.
- **L1** unit: `make test`.
- **L2** Debian 13 systemd container: `make test-container`.
- **L3** a real AWS build, done by a human only.

`make ci` = L0 + L1 + forbidden terms + gitleaks.

## Rules
- **Never** run anything against real AWS: no `packer build` of the `amazon-ebs` source, no `terraform apply`, no `aws` calls that change anything.
- **Never push.** Local commits only, on `master`.
- Shell:
  - `set -euo pipefail`;
  - never pipe into `grep -q` or `head` (capture first, then match with a here-string);
  - no bare `! cmd` assertion (use `if cmd; then exit 1; fi`).
- No employer or internal names, account IDs or hostnames: `make forbidden-terms` (a hashed list) must stay clean.
- New tools: pin them in `tools/versions.env` (container images) or `pyproject.toml` (uv). Never `sudo`.
- Container tests: names start with `prjrmq-`, no published ports, one container at a time.
