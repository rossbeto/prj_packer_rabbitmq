# The first real build (L3)

Everything up to L2 is proven without AWS. This runbook is for the first bake in a real account, done by a human. It gives the most likely failures **in advance**, each with its symptom and what to change. Each claim the code makes that only AWS can prove has an id (U-V*nn*). Tick them off in your findings file (step 6).

## 1. Prerequisites
| What | Notes |
|---|---|
| An AWS account and **one region** | the examples use `eu-west-1`; `common.pkrvars.hcl` sets `region` |
| Credentials | `aws sso login --profile <YOUR_SSO_PROFILE>`; `export AWS_PROFILE=<YOUR_SSO_PROFILE>`. Ideally assume the CI build role ([ci.md](ci.md)), so the first local bake also tests that policy (U-V34) |
| A network | the default VPC, or `subnet_id` with outbound 443 and 80 (apt). With `ssh_interface = public_ip` (the default), Packer opens port 22 to **your** public IP only (U-V19) |
| Tools | Packer >= 1.11, `uv`, Docker, the AWS CLI v2, and the session-manager-plugin (for the node) |
| Cost (order of magnitude) | one t3.medium builder for 20–30 minutes per bake, a 12 GiB snapshot per AMI, a t3.small node with 20 GiB gp3. NAT gateway hours, if your subnet uses one. Cents to a few dollars per day; check your region's prices |

## 2. Dry runs, in order
| # | Command | Expected |
|---|---|---|
| 1 | `make ci` | green; `forbidden terms: … 0 hits`; `no leaks found` |
| 2 | `make test-container` | `=== PASS: every L2 scenario` (about 12 minutes) |
| 3 | `scripts/find-base-ami.sh eu-west-1`, then with owner `136693071363` | the same `ImageId` from both (U-V22). Paste it into `common.pkrvars.hcl`; set `root_device_name` if `RootDeviceName` ≠ `/dev/xvda` (U-V18) |
| 4 | `make galaxy` | the pinned collections in `ansible/.collections` (the bake uses those, not `galaxy_file`: U-V17 obsolete) |
| 5 | `make bake-dev SKIP_CREATE=true` | the **whole** bake, every check and the evidence, and no AMI. `build/evidence/test-…/` holds the Lynis report, the packages, the versions and the systemd scores |

Watch run 5 in the console: the temporary security group must allow 22 from your IP `/32`, not `0.0.0.0/0` (U-V19).

## 3. The most likely failures, in order
| # | Symptom | Cause | What to do |
|---|---|---|---|
| 1 | RabbitMQ layer: `Version '4.0.5-…' for 'rabbitmq-server' was not found` | a Debian point release replaced the pinned version (**U-V04**, likely over time) | re-pin to the `apt-cache policy` candidate the installer printed just before; or a snapshot.debian.org source ([operations.md](operations.md)) |
| 2 | After the Ansible SSH play: `ssh: handshake failed` / `unable to authenticate` / the provisioner hangs | `ssh_hardening`'s `Match Address … DenyUsers *` now applies to Packer's own address (**U-V01**) | `-var 'ssh_build_cidrs=["<your-ip>/32"]'` (final cleanup removes it again and asserts that); or bake from inside the VPC (`ssh_interface = "private_ip"`); or `ssh_allowed_cidrs = []` (no Match rules) |
| 3 | The ansible provisioner fails to connect, or `scp: … subsystem` errors | the plugin's SSH proxy against Debian 13 OpenSSH: key algorithms, scp protocol (**U-V16**, **U-V26**) | `use_proxy = false` with `ansible_ssh_extra_args`; `extra_arguments += ["--scp-extra-args", "'-O'"]`; rename `PubkeyAcceptedKeyTypes` to `PubkeyAcceptedAlgorithms` |
| 4 | `the role 'devsec.hardening…' was not found` | the collections were not installed | `make galaxy`, then bake again |
| 5 | `verify-signature: fingerprint mismatch` (AWS CLI or SSM agent) | AWS rotated a signing key (**U-V15**, closed for the current keys) | take the new fingerprint from the AWS documentation page, compare it through a second channel, then update the pin |
| 6 | SSM agent download 403/404 | the regional bucket URL or the region | check `--region` in `pre_ansible_installers`; the URL pattern is in `installers/ssm-agent/install` |
| 7 | The bake stops on the Lynis gate, or the smoke test fails on a hardened default | a devsec default vs RabbitMQ, Erlang, SSM or cloud-init on Debian 13 (**U-V05**), or the index is unknown (**U-V10**) | the report was downloaded **before** the gate: read `build/evidence/<ami>/lynis-report.dat`. Set `lynis_min_index` to the real index minus a few points, or fix the findings. For a hardening break, relax **one** variable at a time (`os_security_kernel_enable_module_loading`, `os_mnt_*`, `proc_mnt_options`, `os_filesystem_whitelist`) and record it |
| 8 | `launch_block_device_mappings`: `Invalid device name` / the root volume is not resized | the root device is not `/dev/xvda` (**U-V18**) | `root_device_name` from `find-base-ami.sh` |
| 9 | The evidence download fails | the `file` provisioner with `direction = "download"` (**U-V12**) | `shell-local` + `scp` with Packer's temporary key |
| 10 | `UnauthorizedOperation` (with the CI role) | the build policy is missing an action (**U-V34**; `EnableImageDeprecation` is **U-V20**) | `aws sts decode-authorization-message --encoded-message …` names the action. Add exactly that to `infra/github-oidc/main.tf`, plus a test assertion |
| 11 | `cloud.cfg.d` warnings, or the default user is missing | overwriting `01_debian_cloud.cfg` dropped a Debian setting (**U-V24**) | `cat` the original on a paused builder ([operations.md](operations.md), debugging); merge it, or use a `99_` file with only the groups |
| 12 | UEFI images: the boot fails after hardening | `vfat` blacklisted while an ESP is mounted (**U-V25**) | keep `os_filesystem_whitelist: [vfat]`. If `findmnt /boot/efi` shows nothing, drop the override |

Only for `ssh_interface = "session_manager"`: the source image may have no SSM agent (**U-V03**), and the temporary instance profile needs IAM rights (**U-V21**; `session_manager = true` in `infra/github-oidc`).

## 4. The real build
```bash
make bake-dev                                    # a test- AMI
scripts/verify-ami.sh <ami-id> eu-west-1         # available; ONE encrypted EBS volume; ImdsSupport v2.0; the tags
```
- Read the tags in the output: `BaseAmiName`, the versions and `GitCommit` (**U-V23**).
- `deprecate_at` is set (**U-V20**).
- Confirm on the run's evidence: Lynis index (U-V10), systemd exposure (U-V32), smoke test and security checks as a whole with IMDS (**U-V30**), and a builder data volume formatted and mounted (U-V02/U-V13 on the builder).

For CI: the steps in [ci.md](ci.md), including the negative OIDC test (**U-V09**).

## 5. Launch a node
Follow [infra/rabbitmq-node/README.md](../infra/rabbitmq-node/README.md) (**U-V35**):

1. Apply the empty secret, `make defs defs-upload`, then apply everything else.
2. Open an SSM session, then check:
   - `journalctl -u rmq-data-volume -b`: `/dev/sdf` found, formatted once, mounted by label (**U-V13**; also U-V02, U-V07, U-V28 on Nitro);
   - `journalctl -u rmq-definitions-bootstrap -b`: the secret's name came from IMDS tags, with no "falling back to DescribeTags" line (**U-V14**);
   - `findmnt /var/lib/rabbitmq` shows `nodev,nosuid,noexec` (U-V06 on EBS);
   - `sudo rabbitmqctl list_users` lists userA, userB, userC and no guest; `rabbitmq-diagnostics check_local_alarms` passes (**U-V33**);
   - `systemctl status rabbitmq-server` runs under the sandbox (U-V27).
3. Client round trip: run the AMQP port forward, then `uv run scripts/client-roundtrip.py`. Permissions as in L2 (U-V29).
4. Reboot. The same volume UUID, no reformat, the bootstrap skipped, the users unchanged.
5. **Host keys.** `ssh-keyscan` (or the console's system log) on two nodes from the same AMI must give two different fingerprints. sshd must come up on the first boot (**U-V31**).
6. Rotation: change userB's password, upload, run the SSM document. The new password works and the old one fails.
7. Set `lynis_min_index` from the real report and commit it.

The MITM between the builder and Ansible's proxy is not covered: that path is Packer's own, over the session it authenticated (U-V01, U-V16).

## 6. Record what happened
Create `L3-findings.md` next to your plan (it is not committed here), one entry per item:

```markdown
## L3-YYYY-MM-DD-n: <short title>
- Item: U-Vnn (or "new")
- Command / step: ...
- Expected: ...
- Observed: ... (paste the error, trimmed)
- Change made: <file, variable, commit>   | none
- Status: confirmed | refuted -> fixed | refuted -> backlog B-nn
```
Then set the status of each U-V item in the UNVERIFIED register, for example: `confirmed L3 YYYY-MM-DD (L3-…-n)`.

## 7. Clean up
```bash
terraform -chdir=infra/rabbitmq-node destroy       # the node, role, SG, secret (recovery window applies)
aws ec2 describe-volumes --filters Name=tag:Name,Values=rabbitmq-demo-data Name=status,Values=available
aws ec2 delete-volume --volume-id <vol>            # the data volume survives on purpose
# the AMI: deregister FIRST, then delete its snapshot (operations.md, "Cleaning up images")
```
Check that no builder was left behind. Search the instances by the tag `Project=prj_packer_rabbitmq`, the key pairs by the AMI's name (`temporary_key_pair_name`), and the security groups by the name `packer_*` (Packer's default).

## Every unverified item, and where it is checked
| Item | Where | | Item | Where |
|---|---|---|---|---|
| U-V01 | §3 #2 | | U-V19 | §2 |
| U-V02 | §4, §5 | | U-V20 | §3 #10, §4 |
| U-V03 | §3 (session_manager) | | U-V21 | §3 (session_manager) |
| U-V04 | §3 #1 | | U-V22 | §2 #3 |
| U-V05 | §3 #7 | | U-V23 | §4 |
| U-V06 | §5 (closed in L2; EBS) | | U-V24 | §3 #11 |
| U-V07 | §5 (closed in L2; Nitro) | | U-V25 | §3 #12 |
| U-V08 | closed (phase 004 + L2) | | U-V26 | §3 #3 |
| U-V09 | §4 ([ci.md](ci.md)) | | U-V27 | §5 (closed in L2) |
| U-V10 | §3 #7, §4, §5 | | U-V28 | §5 (closed in L2; Nitro) |
| U-V11 | closed (OpenSSH 10.0) | | U-V29 | §5 (closed in L2) |
| U-V12 | §3 #9 | | U-V30 | §4 |
| U-V13 | §5 | | U-V31 | §5 |
| U-V14 | §5 | | U-V32 | §4 (recorded in L2) |
| U-V15 | §3 #5 (closed for the current keys) | | U-V33 | §5 (guarded) |
| U-V16 | §3 #3 | | U-V34 | §1, §3 #10 |
| U-V17 | §2 #4 (obsolete) | | U-V35 | §5 |
| U-V18 | §2 #3, §3 #8 | | | |
