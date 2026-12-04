# Portfolio card: packer-hardened-rabbitmq-ami

<!-- The portfolio site (prj_porfolio_mk) parses exactly these six `##` sections. Keep the headings;
images must be files listed in `media`. Links are absolute (a local card resolves no relative link
into the repo). Checked by tests/policy/test_portfolio.py. -->

## Title
packer-hardened-rabbitmq-ami: a secure RabbitMQ golden image

## Pitch
How do you ship a message broker as a machine image that is secure on its first boot and already knows its users and topology, without a single secret inside the image? A Packer, Ansible and Bash lab on Debian 13 and RabbitMQ 4, built from production code of an earlier project and made vendor-neutral:
- one bake layers the devsec OS and SSH hardening, a pinned and sandboxed broker, and in-bake checks that fail the build, with the evidence downloaded before the gate;
- the first boot imports the definitions from Secrets Manager, found through an instance tag, waits until users, topology and password hashes have really landed, and only then drops guest;
- a data volume that is formatted once and mounted by label, and never mistakes the Nitro root disk for itself;
- a four-level verification ladder, where a Debian 13 systemd container with four real boots found three product bugs before any AWS bill.

## Media
- ![First boot: the data-volume unit, the sandboxed broker and the one-shot definitions bootstrap, and what is never in the image](media/boot-sequence.svg)
- ![The verification ladder from static checks to the first real AWS build, with the number of checks at each level](media/verification-ladder.svg)

## Highlights
**Hardening**
- **IMDSv2 only, an encrypted single-volume image:** a policy test over the parsed HCL, plus `verify-ami.sh` from the outside (one exit code per failure class).
- **No baked identity:** host keys, the builder key, machine-id, the Erlang cookie and the payload are removed by the last provisioner, asserted in the bake and in L2. On a real build, two nodes must show two host-key fingerprints.
- **SSH: keys only, group- and network-gated, SSM first:** `sshd -T -C addr=` proves the Match rules for an allowed and a denied address.
- **A sandboxed broker:** the systemd exposure score drops from 9.4 to 7.0, measured under a real systemd.

**Broker and data**
- **Least-privilege demo users:** a publisher, a consumer and a monitoring operator, proven over AMQP (403s, 401s, routing, dead-lettering) by a pika client.
- **Passwords never in git or in Terraform state:** salted SHA-256 hashes rendered from a template; md5 and wide-open permissions are refused before upload. The secret is created empty, and a test bans a secret version resource.
- **The import is asynchronous:** the bootstrap waits for it to land. L2 caught a rotation reporting success before the new hash was written; the fix compares hashes, never prints them.

**Lessons from production, turned into tests**
- The Nitro root disk refused under every name; no ordering against cloud-init (a cycle and a deadlock in the original); no `pipefail` with `grep -q`; no builder volume leaking into the AMI; a disk alarm that silently blocked every publisher, now guarded by a minimum volume size.

**Pipeline**
- **Validate automatically, bake deliberately:** PRs run the checks with no cloud credentials; bakes are started by hand only. GitHub OIDC trusts one repository and environment; the role can terminate only what it launched, in one region. Both are proven by `terraform test` against a mocked provider and mutation-checked.

**Testing**

| Level | What | Count |
|---|---|---|
| L0 | linters, packer validate (5 runs must fail), actionlint, zizmor, trivy | 0 findings |
| L1 | pytest (policy, rmqdefs at 100 % coverage) · bats · terraform test | 230 · 144 · 12 |
| L2 | Debian 13 systemd container scenarios, 4 real boots | 9 |
| L3 | claims tracked for the first real build, each with a runbook step | 35 |

## Tech stack
Packer 1.16 · amazon-ebs · Debian 13 · RabbitMQ 4.0 · Erlang 27 · Ansible (devsec.hardening) · Bash · systemd · AWS EC2/EBS/KMS/IMDSv2/SSM/Secrets Manager · Terraform 1.17 (terraform test) · GitHub Actions + OIDC · bats · pytest · hypothesis · Lynis · trivy · Docker · uv

## Links
- [Repository](https://github.com/rossbeto/prj_packer_rabbitmq)
- [README](https://github.com/rossbeto/prj_packer_rabbitmq/blob/HEAD/README.md)
- [Security controls: threat, implementation, check and proof level for each control](https://github.com/rossbeto/prj_packer_rabbitmq/blob/HEAD/docs/security-controls.md)
- [The first-real-build runbook](https://github.com/rossbeto/prj_packer_rabbitmq/blob/HEAD/docs/first-real-build.md)
- [Architecture](https://github.com/rossbeto/prj_packer_rabbitmq/blob/HEAD/docs/architecture.md)
