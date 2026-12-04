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
| `tests/container/` | L2 harness: `run.sh` + `in/NN-*.sh` scenarios in a non-privileged systemd container | 007 |
| `.github/workflows/` | `validate.yml` (`make ci`, no token), `build-ami.yml` (dispatch-only, OIDC) | 008 |
| `infra/github-oidc/` | Terraform: OIDC provider + build role; `tests/*.tftest.hcl` with `mock_provider` | 008 |
| `infra/rabbitmq-node/` | Terraform: the demo node consuming the AMI; contract tests in `tests/policy/test_infra.py` | 009 |
| `docs/` | architecture, security-controls (the matrix), first-real-build (L3 runbook), operations, ci | 010 |

## Proof ladder
- **L0** static: `make lint validate scan-iac` (lint includes actionlint/zizmor and terraform fmt/validate).
- **L1** unit: `make test` and the mocked `terraform test` in `make lint-terraform`.
- **L2** Debian 13 systemd container: `make test-container`.
- **L3** a real AWS build, done by a human only.

`make ci` = L0 + L1 + forbidden terms + gitleaks.

When you change something the docs cite (a test, a check function, a file), `tests/policy/test_docs.py` fails until the docs follow. A new UNVERIFIED claim gets a row in `docs/first-real-build.md`.

## Rules
- **Never** run anything against real AWS: no `packer build` of the `amazon-ebs` source, no `terraform apply` or `plan` with real credentials, no `aws` calls that change anything. Never run `make bake-dev`, `bake-release` or `defs-upload`, and never dispatch `build-ami.yml`.
- **Never push.** Local commits only, on `master`.
- Shell:
  - `set -euo pipefail`;
  - never pipe into `grep -q` or `head` (capture first, then match with a here-string);
  - no bare `! cmd` assertion (use `if cmd; then exit 1; fi`).
- No employer or internal names, account IDs or hostnames: `make forbidden-terms` (a hashed list) must stay clean.
- New tools: pin them in `tools/versions.env` (container images) or `pyproject.toml` (uv). Never `sudo`.
- Container tests: names start with `prjrmq-`, no published ports, one container at a time. Clean up by that prefix only.
- Terraform: every module under `infra/` is in `TF_MODULES`, commits its lock file and has a mocked test; never a `aws_secretsmanager_secret_version`.
