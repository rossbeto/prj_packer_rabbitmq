# Operations

Day-2 work on the image and the demo node. Everything here that talks to AWS is run by a human with their own credentials. CI bakes only through `build-ami.yml` ([ci.md](ci.md)).

## Rebake cadence
| When | Why | How |
|---|---|---|
| **Monthly** | Debian point releases and security updates; the base image moves | move the base pin, re-pin the packages, `make ci`, `make test-container`, bake a test image, verify, release |
| **On a CVE** in the kernel, OpenSSH, Erlang or RabbitMQ | the fix is in the archive, not in your image | the same steps, out of cycle. Packages without a pin get the fix from `os_update` in the bake |
| **On a change to this repository** | the image is the product of a commit | `make bake-release` from a clean, committed `HEAD`. The `GitCommit` tag is that commit |

Images get `deprecate_at` (release: `ami_deprecate_days`). Stale images then drop out of default searches but stay launchable by id.

## Moving the base image pin
```bash
scripts/find-base-ami.sh eu-west-1             # ImageId, Name, CreationDate, RootDeviceName
scripts/find-base-ami.sh eu-west-1 136693071363  # Debian's own publisher account: same id? (U-V22)
```
1. Paste the `ImageId` into `images/rabbitmq-debian13/common.pkrvars.hcl` as `base_ami_id`.
2. If the `RootDeviceName` is not `/dev/xvda`, set `root_device_name`. Both mappings use it (U-V18).
3. Commit the move by itself, so the bake's `BaseAmiId` and `BaseAmiName` tags point at one reviewed change.

## Moving the RabbitMQ and Erlang pins
Debian keeps only the **current** version of a package per suite. After a point release, the pinned version disappears and the bake fails in the RabbitMQ layer with `Version '…' for 'rabbitmq-server' was not found` (U-V04, the most likely failure over time).

1. **Re-pin (default).** The installer prints `apt-cache policy rabbitmq-server erlang-base` before it installs. Copy the candidates into `common.pkrvars.hcl`. Then check them installable together in Debian 13, which needs network but no AWS:
   ```bash
   . tools/versions.env
   docker run --rm "$DEBIAN_IMAGE" sh -c 'apt-get update -qq && apt-cache policy rabbitmq-server erlang-base &&
     apt-get install -s -qq rabbitmq-server=<ver> erlang-base=<ver> >/dev/null && echo installable'
   ```
2. **Keep an exact old version.** Add a `snapshot.debian.org` source for a fixed date, for example with a small installer before `rabbitmq`:
   ```text
   deb [check-valid-until=no] https://snapshot.debian.org/archive/debian/20261201T000000Z/ trixie main
   deb [check-valid-until=no] https://snapshot.debian.org/archive/debian-security/20261201T000000Z/ trixie-security main
   ```
   (verify) snapshot.debian.org is rate-limited and slow, so use it for a hotfix bake, not as the default. `check-valid-until=no` is needed because the snapshot's Release file is old; signatures are still checked.
3. **Newer RabbitMQ than Debian ships.** Use the RabbitMQ team's Cloudsmith repositories (D-09 alternative), with the signing key pinned the same way as the AWS keys (`installers/lib/verify-signature.sh`).

## Rotating a password, adding a user
```bash
export USERB_PASSWORD='<new>'                    # the others unchanged (from your password manager)
make defs                                        # build/definitions.json, re-rendered
uv run rmqdefs diff <previous render> build/definitions.json   # "~ user userB: password rotated"
make defs-upload SECRET=<secret arn>
eval "$(terraform -chdir=infra/rabbitmq-node output -raw apply_definitions_command)"
```
- The SSM document runs `rmq-definitions-bootstrap.sh --force --source=secret`.
- Open connections stay open, and new ones need the new password. L2 checks that the old password fails afterwards.
- A user that is **removed from** the definitions is not deleted: an import only adds and updates. To remove one, run `rabbitmqctl delete_user <name>` in an SSM session.

## Watching the node
| Signal | Why | How (B-30) |
|---|---|---|
| **Disk alarm** (free space below `disk_free_limit` 2 GB) | publishers **block** with no error: a silent outage (U-V33) | `rabbitmq-diagnostics check_local_alarms` (exit 0 = no alarm); alert on it through the CloudWatch agent or the Prometheus plugin (B-12, B-13). Grow the volume: [infra/rabbitmq-node/README.md](../infra/rabbitmq-node/README.md) |
| Memory alarm (40 % of RAM) | the same blocking | the same check; a larger instance type, or consumers that keep up |
| The bootstrap result | a node with no remote users still looks "up" | `journalctl -u rmq-definitions-bootstrap -b`, and whether the marker `/var/lib/rabbitmq/.rmq-bootstrap-done` exists |
| Data-volume unit | a node on the root disk (no volume found) only logs a warning | `journalctl -u rmq-data-volume -b`; `findmnt /var/lib/rabbitmq`. Set `RMQ_DATA_VOLUME_REQUIRED=true` to fail closed |

Backups: EBS snapshots of the data volume, for example an AWS Backup plan selecting by tag. A snapshot of a running broker is crash-consistent; quorum queues and the message store recover from it.

## Debugging a bake
- **Pause on the builder.** Run `packer build -on-error=ask …`: a failure stops and asks before cleanup, so you can connect and look around. For an image that does not fail, add a temporary shell provisioner:
  ```hcl
  provisioner "shell" { inline = ["timeout 1h sh -c 'until [ -e /tmp/wake-up ]; do sleep 10; done' || true"] }
  ```
  Connect (SSM, or SSH with the key from `-debug`), inspect, then `touch /tmp/wake-up` and the bake goes on.
- **Never kill Packer** (`kill -9`, or closing the terminal). Press Ctrl-C **once**: Packer then cleans up the builder instance, the temporary security group and the key pair. A killed Packer leaves all three. Find them by the tags `Project=<project>` and `Name=<ami name>-builder`.
- **Logs:** `PACKER_LOG=1 PACKER_LOG_PATH=build/packer.log make bake-dev`. The evidence of every bake, failed or not, is in `build/evidence/<ami name>/`.

## Cleaning up images
Deregister first, then delete the snapshot. A snapshot that still backs an AMI cannot be deleted.
```bash
snap=$(aws ec2 describe-images --image-ids <ami> --query 'Images[0].BlockDeviceMappings[0].Ebs.SnapshotId' --output text)
aws ec2 deregister-image --image-id <ami>
aws ec2 delete-snapshot --snapshot-id "$snap"
```

## An image that is not `available`
`scripts/verify-ami.sh` exits 4 and prints the reason. By hand:
```bash
aws ec2 describe-images --image-ids <ami> --query 'Images[0].[State,StateReason]'
```
`failed` with `Client.*` is usually KMS: the build role or the key policy does not allow EC2 to use the key (`kms_key_id`). `pending` for a long time is normal for large snapshots. Wait, do not rebake.
