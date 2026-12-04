# prj_packer_rabbitmq

A Packer project that bakes **`packer-hardened-rabbitmq-ami`**, a hardened RabbitMQ 4 AMI on Debian 13. The image carries no secret and no identity. At first boot it formats and mounts its own EBS data volume, and imports its users and topology from a RabbitMQ definitions document in AWS Secrets Manager.

> **Status: L2-verified, awaiting the first real build.** Static checks, unit and policy tests, and a full life cycle in a Debian 13 systemd container (bake scripts, four real boots, loop-device volumes, AMQP clients) all pass. Nothing has been baked in AWS yet: [docs/first-real-build.md](docs/first-real-build.md) is the runbook, with the likely failures listed in advance.

```
boot ─ rmq-data-volume ───────► rabbitmq-server ───────► rmq-definitions-bootstrap (once)
       /dev/sdf: mkfs if blank,    sandboxed, management     tag RabbitMQDefinitionsSecret → Secrets Manager
       mount LABEL=rabbitmq-data   on 127.0.0.1 only          → validate → import → landed? → drop guest → marker
       nodev,nosuid,noexec                                    (re-apply: SSM document, --force --source=secret)
```

## What you get
- **A hardened OS:**
  - devsec `os_hardening` and `ssh_hardening` (keys only, group- and network-gated);
  - IMDSv2 only, and SSM instead of open SSH;
  - no MTA and no compilers;
  - signature-verified AWS tools;
  - no host keys, machine-id, Erlang cookie or builder key in the image.
- **A pinned broker:** RabbitMQ and Erlang pinned and held, sandboxed by systemd, with the management UI on loopback.
- **Credentials:**
  - salted SHA-256 hashes rendered from a template, and passwords never in git;
  - least-privilege demo users: a publisher, a consumer and a monitoring operator.
- **Evidence for every bake** (failed bakes included): a Lynis report and gate, a package manifest, versions, systemd exposure scores.
- **CI without stored keys:** `make ci` on every PR. Bakes are started by hand through GitHub OIDC, in an environment that can require an approval.
- **A consumer module:** `infra/rabbitmq-node`, with SSM-only access, AMQP from named CIDRs, the data volume at launch, and the secret's value kept out of Terraform state.

## Quick start
```bash
make setup            # uv-managed dev tools + git hooks
make ci               # L0 + L1: lint, validate, IaC scan, unit/policy tests, terraform tests, forbidden terms, secret scan
make test-container   # L2: the AMI life cycle in a Debian 13 systemd container (~12 min; not in ci)
```
A first real bake and node (a human, with their own AWS credentials):
```bash
scripts/find-base-ami.sh eu-west-1   # pin the newest official Debian 13 AMI in common.pkrvars.hcl
make bake-dev SKIP_CREATE=true       # the whole bake and its evidence, no AMI
make bake-dev                        # a test- AMI
scripts/verify-ami.sh <ami-id>       # one encrypted volume, IMDSv2, the tags
# then: infra/rabbitmq-node/README.md  (secret, make defs defs-upload, apply, client round trip)
```
Requirements:
- `uv` and Docker. bats, terraform, gitleaks, actionlint and trivy run from images pinned in `tools/versions.env`.
- Packer >= 1.11, and the AWS CLI for the human steps.

## Documentation
| Document | For |
|---|---|
| [docs/architecture.md](docs/architecture.md) | the bake layers, first boot, the data volume, the definitions flow, the credentials model |
| [docs/security-controls.md](docs/security-controls.md) | every control: threat, where, what checks it, the proof level |
| [docs/first-real-build.md](docs/first-real-build.md) | the L3 runbook: dry runs, likely failures, launch, record, clean up |
| [docs/operations.md](docs/operations.md) | rebake cadence, moving pins, rotating passwords, watching the node, debugging a bake |
| [docs/ci.md](docs/ci.md) | the workflows, the OIDC role, GitLab and generic OIDC |
| [definitions/README.md](definitions/README.md) | the template, rmqdefs, validation rules |
| [infra/rabbitmq-node/README.md](infra/rabbitmq-node/README.md) | running a node |
| [docs/write-up.md](docs/write-up.md) | the long form: the problem, the design, the hard parts, honest limits |

## Layout
| Path | What |
|---|---|
| `images/rabbitmq-debian13/` | Packer template, variables, var-files |
| `ansible/` | OS baseline and devsec hardening (pinned collections: `make galaxy`) |
| `installers/` | shell installers run inside the bake; `lib/verify-signature.sh` pins vendor keys by fingerprint |
| `scripts/` | in-bake checks, final cleanup, `verify-ami.sh`, `find-base-ami.sh`, `client-roundtrip.py`, guardrails |
| `tools/` | tool pins (`versions.env`) and runners; `tools/rmqdefs` renders and validates the definitions |
| `definitions/` | `definitions.template.json` (env placeholders, never hashes) |
| `infra/github-oidc/` | Terraform: the GitHub OIDC provider and the least-privilege build role (applied once, by a human) |
| `infra/rabbitmq-node/` | Terraform: one demo node from the AMI |
| `.github/workflows/` | `validate.yml` (`make ci`, no credentials), `build-ami.yml` (manual bake through OIDC) |
| `tests/` | policy tests (pytest), unit tests (bats), the L2 systemd container harness |

`make help` lists every target.

## Licence
MIT
