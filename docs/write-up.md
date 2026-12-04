# packer-hardened-rabbitmq-ami: the write-up

The long form of the [portfolio card](portfolio-card.md): the problem, the design, the parts that were hard, and how much of it is proven where.

## 1. The problem
A self-managed message broker has to move to a new OS release before the old one goes out of support. The broker, its users and its queues have to survive the move. The usual answer is a long runbook: install the OS, harden it, install the broker, create the users by hand, hope the data disk is the right one. Every node becomes a little different, and every node carries whatever secret was typed into it.

The alternative is a **golden image**: everything that is the same on every node is baked once, tested once, and nothing that differs per node (keys, identities, passwords) is in it. A node then gets its identity and its configuration at first boot.

This project builds that image for RabbitMQ 4 on Debian 13. It started from working production code of an earlier project: a hardened base-image pipeline and a RabbitMQ image built on top of it. It joins the two into one vendor-neutral repository. The aim was to port what already worked, keep every fix that had been paid for, and prove each one with a test.

## 2. Design
**One bake, layered.** The steps run in this order:
1. an apt baseline;
2. the SSM agent;
3. Ansible, with the OS baseline and the devsec `os_hardening` and `ssh_hardening` collections at pinned versions;
4. the RabbitMQ layer: pinned and held packages, configuration, two first-boot units and a systemd sandbox;
5. in-bake verification: a smoke test, security checks and a Lynis audit;
6. a final cleanup, which is always the last provisioner.

The evidence (the Lynis report, the package manifest, the versions, the systemd scores) is downloaded **before** the Lynis gate, so a failing bake still leaves its report.

**The first boot** is three units, ordered by systemd and never by cloud-init:

![First boot of a node](media/boot-sequence.svg)

1. `rmq-data-volume` finds the EBS data volume. It is never the root disk. The unit formats the volume only when it is blank and mounts it by label with `nodev,nosuid,noexec`.
2. `rabbitmq-server` starts sandboxed, with management on loopback.
3. `rmq-definitions-bootstrap` runs once:
   - it reads the secret's name from an instance tag, fetches the definitions from Secrets Manager and validates them;
   - it imports them, then **waits until they have landed**;
   - it removes `guest` and writes a marker.

   An SSM document runs the same script again for a rotation.

**The definitions flow** keeps every secret out of git, the image and Terraform state:
1. A template with `@env:` placeholders is rendered by a small Python tool into salted SHA-256 hashes.
2. A human uploads the result to a Secrets Manager secret. Terraform creates that secret empty.
3. The node reads it at boot.

The tool refuses md5 hashes, wide-open permissions, dangling bindings and HA policies before anything is uploaded.

**Credentials:**
- No long-lived key exists anywhere.
- CI assumes a build role through GitHub OIDC, trusted only for one repository **and** one environment, which can require an approval.
- The node's instance profile can read exactly one secret.

## 3. Security controls, in short
[docs/security-controls.md](security-controls.md) lists 34 controls. Each has the threat, where it is implemented, what checks it, and how far it is proven. The main groups:
- **The image:**
  - IMDSv2 only;
  - an encrypted image with exactly one volume;
  - no host keys, builder key, machine-id, Erlang cookie or payload;
  - a pinned base image checked against its publisher;
  - pinned and held packages;
  - signature-verified vendor binaries;
  - no MTA and no compilers;
  - devsec hardening with a Lynis gate.
- **Access:** SSH by key only, gated by group and network, with the build's temporary ranges stripped again before the image is cut. SSM is the operator path.
- **The broker:**
  - management on loopback, and `guest` removed safely;
  - least-privilege users and a sandboxed service;
  - a data volume that is never the root disk, at least 10 GiB against the disk alarm;
  - one secret per node, never in state.
- **The pipeline:**
  - bakes started by hand only, and no AMI by default;
  - an OIDC trust with exact claims, and a build role limited to tags and one region;
  - SHA-pinned actions;
  - release only from a clean commit;
  - forbidden-terms and secret scans on every commit.

## 4. The hard parts
**The Nitro root disk.** On Nitro instances every EBS volume, the root volume included, is an NVMe device with a `by-id` link. The original data-volume script looked for "the EBS volume" through those links, and only excluded the root disk on its last fallback branch. On the right instance type, it could have picked the root disk as the data disk. The port excludes the root disk, under every name it has (the disk, its partitions, its `xvda`/`nvme0n1` aliases), on **every** candidate. `mkfs` only ever runs on a device with no signature. bats tests stub `lsblk` and `findmnt` with "root on nvme0n1", and the L2 harness runs on loop devices.

**cloud-init: a cycle and a deadlock.** The original tried to make the bootstrap wait for cloud-init, in two ways, and both broke the boot:
- `After=cloud-final.service` created an ordering cycle, and systemd silently **deleted** a job to break it;
- `cloud-init status --wait` in `ExecStartPre` deadlocked `multi-user.target`.

The port orders only against the data volume and the broker. A policy test reads the unit **directives** (not the text, because the comments explain the history) and bans both. L2 checks every boot's journal for "ordering cycle".

**An asynchronous import, twice.** `rabbitmqctl import_definitions` returns "started", not "done". The original found that the hard way, and the port waits until every user, exchange and queue exists in its vhost. That was not enough: the L2 harness's rotation scenario passed three times and failed the fourth. On a re-apply every user already exists, so "they exist" was true **before** the import had written the new password hash. The script reported success while the old password still worked. The fix: "landed" also means that each user's current hash on the broker is the payload's. The hashes are read with `export_definitions` and compared, never printed. A bats case reproduces the race and fails without the fix.

**What kind of payload is this?** A definitions document can be a bare `export_definitions`, the same thing wrapped in an envelope, topology only, or users only. The original detected the form in an order that sent a real export down the plaintext branch, where the users ended up with blank passwords and `.*` permissions. The port detects the form explicitly, and bats tests cover every form, including the invalid ones.

**sshd's Match rules versus the builder.** `ssh_hardening` renders `Match Address <allowed> → AllowGroups ssh-users` and `Match Address *,!<allowed> → DenyUsers *`. The second rule also matches the machine running Packer, unless it is in an allowed range. The bake relies on Packer reusing its authenticated connection while sshd restarts. If that fails, Packer's own address is added for the bake only, and the final cleanup strips it out and asserts it is gone. A real network is needed to prove this, so it is item U-V01 in the runbook, with three fallbacks.

**`encrypt_boot = false` that was not false.** The original template set encryption off, with a comment explaining why. Under account-level encryption-by-default, AWS encrypted the snapshot anyway, so the comment's premise was wrong. The port encrypts deliberately and checks the artefact, not the configuration: `verify-ami.sh` reads `Encrypted` from the real block devices.

**A disk alarm is not an error.** In the first L2 run, a 2 GB test volume against `disk_free_limit = 2GB` started the broker in a disk alarm, and the AMQP client hung for 22 minutes. RabbitMQ blocks publishers; it does not reject them. Three changes came out of it:
- the smoke test and the first-boot checks look for alarms before publishing;
- every client has a timeout;
- the node module refuses a data volume under 10 GiB, and a policy test ties that minimum to the broker's limit.

## 5. Verification, and its honest limits
![The verification ladder](media/verification-ladder.svg)

| Level | Proves | Does not prove |
|---|---|---|
| **L0** static | every file parses and lints; `packer validate` with production-shaped values, plus 5 runs that **must** fail; the workflows (actionlint, zizmor); Terraform (fmt, validate, trivy) | behaviour |
| **L1** unit | every shell script against stubs (bats); repository policy over parsed HCL, units, workflows and docs (pytest); the definitions tool at 100 % coverage; both Terraform modules against a mocked provider, including mutation checks on the IAM | anything about a real systemd or broker |
| **L2** container | the whole AMI life cycle in a non-privileged Debian 13 systemd container: the bake scripts, 4 real boots, loop-device volumes, AMQP and management API clients, reboot, re-apply, failure modes | EC2: NVMe naming, IMDS, the real hardening (sysctl, kernel modules), Packer's SSH session, IAM |
| **L3** AWS | a real bake and node (a human) | — |

L2 earned its cost. It found three product bugs that no static check could:
- a health check that dialled a loopback-only listener by hostname, which would have failed the first real bake;
- the disk-alarm hang;
- the rotation race.

It also found a safety issue in the harness itself: a privileged container sees every host disk, and the data-volume script's fallback would have considered them. The harness is therefore non-privileged and holds only its three loop devices, and it asserts that before any scenario runs.

**Not proven yet.** No image has been baked in AWS. The 35 claims that only AWS can settle are tracked, each with a fallback, and [first-real-build.md](first-real-build.md) orders them by likely failure. The Lynis index of the real image is unknown. An unhardened Debian 13 container scores 61, so the gate starts at 65 and will be set from the first real report.

## 6. Numbers
| | |
|---|---|
| pytest | 230 (133 policy, 97 rmqdefs; rmqdefs coverage 100 %) |
| bats | 144 |
| terraform test | 12 runs (6 per module), mocked provider |
| L2 | 9 scenarios, 4 boots, about 12 minutes |
| Broker systemd exposure | 9.4 → 7.0 with the sandbox drop-in |
| Security controls | 34, each with a named check |
| L3 claims | 35 tracked: 21 open; 14 closed, partly closed, guarded, recorded or obsolete |
| Real bake time, real Lynis index | after the first real build |

## 7. What I would do next
- **TLS only:** 5671 with certificates from Secrets Manager, no plain 5672. This is the largest remaining hardening item.
- **A three-node cluster with quorum queues**, replaced node by node, instead of one demo node.
- **A layered base:** the hardened Debian image as its own artefact, with the RabbitMQ image built from it.
- **Multi-account sharing** with a customer-managed key, which needs grants on CopyImage.
- **Lower systemd exposure**, a CIS scan next to Lynis, and alerting on the broker's resource alarms.

## 8. For the portfolio
`projects.yml` entry (prj_porfolio_mk, local card: copy `docs/portfolio-card.md` and `docs/media/` into `data/projects/packer-hardened-rabbitmq-ami/`):

```yaml
  - slug: packer-hardened-rabbitmq-ami
    mode: local
    repo: rossbeto/prj_packer_rabbitmq
    repo_public: true
    card: portfolio-card.md
    media: [media/boot-sequence.svg, media/verification-ladder.svg]
    meta:
      summary: A hardened RabbitMQ 4 golden image on Debian 13 that boots with its users and topology from Secrets Manager, and no secret inside.
      stage: active
      kind: lab
      tags: [packer, rabbitmq, aws, security, hardening, ansible, terraform, testing]
      featured: false
      order: 4
```
`stage: active` until the first real build; then `done`, with the real Lynis index and bake time in the card's testing table.

**CV hook** (`data/cv.yml`): this proves *secure image engineering* (Packer, OS hardening, no baked identity, first-boot configuration from a secret store), and *verification discipline* (a four-level ladder in which each level found what the level below could not).
