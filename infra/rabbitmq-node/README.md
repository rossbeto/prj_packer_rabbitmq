# infra/rabbitmq-node: one demo node from the AMI

The smallest correct way to run `packer-hardened-rabbitmq-ami`. A human applies it; agents and CI only run `make lint-terraform` (mocked `terraform test`) and `make scan-iac`.

| What | How |
|---|---|
| AMI | the newest *available* image of this account tagged `Project=<project>` whose name starts with `packer-hardened-rabbitmq-ami-` (release images only). Or `ami_id` |
| Access | **SSM only**: no key pair, no public IP, no port 22 |
| Network | ingress **tcp/5672 from `client_cidrs`** (required, no `0.0.0.0/0`), nothing else. Egress tcp/443 to the AWS APIs through NAT, or only to VPC endpoints (`create_vpc_endpoints = true`) |
| Management | loopback-only on the node; reach it through an SSM port forward (`terraform output management_port_forward_command`) |
| Data | `/dev/sdf`, gp3, 20 GiB (>= 10 enforced: U-V33), encrypted, **attached at launch**, `delete_on_termination = false`. The AMI formats it once (`LABEL=rabbitmq-data`) and mounts it at `/var/lib/rabbitmq` |
| IMDS | v2 only, hop limit 1, instance tags enabled (the bootstrap reads `RabbitMQDefinitionsSecret` there: U-V14) |
| Role | `AmazonSSMManagedInstanceCore`, `secretsmanager:GetSecretValue` on **the one secret ARN**, `ec2:DescribeTags` (the fallback), and `kms:Decrypt` via Secrets Manager only with a CMK |
| Definitions | a Secrets Manager secret that Terraform creates **empty**. There is no `aws_secretsmanager_secret_version`: the value would sit in plain text in the state. `make defs-upload` puts it |
| Re-apply | the SSM document `<name>-RmqApplyDefinitions` runs `rmq-definitions-bootstrap.sh --force --source=secret` |

## Apply: the secret first (recommended)
The first boot imports the definitions from the secret. If the secret has no value yet, the import fails safely: no marker is written, `guest` stays (loopback only), and the broker runs with no remote users. Put the value in **before** the instance exists:

```bash
cd infra/rabbitmq-node
cp terraform.tfvars.example terraform.tfvars          # region, vpc_id, subnet_id, client_cidrs
terraform init
terraform apply -target=aws_secretsmanager_secret.defs  # 1. the empty secret
cd ../..
export USERA_PASSWORD=... USERB_PASSWORD=... USERC_PASSWORD=...   # your password manager
make defs                                               # build/definitions.json (0600), hashes only
make defs-upload SECRET="$(terraform -chdir=infra/rabbitmq-node output -raw secret_arn)"  # 2.
terraform -chdir=infra/rabbitmq-node apply              # 3. everything else: the node boots and imports
```

**Alternative:** apply everything at once. Then upload the definitions and run the document:
```bash
terraform -chdir=infra/rabbitmq-node apply
make defs defs-upload SECRET="$(terraform -chdir=infra/rabbitmq-node output -raw secret_arn)"
eval "$(terraform -chdir=infra/rabbitmq-node output -raw apply_definitions_command)"
```

## Check it (L3)
```bash
eval "$(terraform -chdir=infra/rabbitmq-node output -raw ssm_session_command)"
#   sudo journalctl -u rmq-data-volume -u rmq-definitions-bootstrap -b    (U-V13, U-V14)
#   findmnt /var/lib/rabbitmq ; sudo rabbitmqctl list_users ; sudo rabbitmq-diagnostics check_local_alarms
eval "$(terraform -chdir=infra/rabbitmq-node output -raw amqp_port_forward_command)"   # in a 2nd terminal
USERA_PASSWORD=... USERB_PASSWORD=... uv run scripts/client-roundtrip.py   # publish as userA, consume as userB
```
Then reboot the node and run the round trip again. The volume is mounted by label, and the bootstrap is skipped because its marker exists.

## Rotating a password
Render with the new password, upload, and re-apply. Clients keep working until they reconnect with the old password:

```bash
make defs
make defs-upload SECRET=...
eval "$(terraform -chdir=infra/rabbitmq-node output -raw apply_definitions_command)"
```

`rmqdefs diff` shows what changes before you upload.

## Upgrading the AMI
`lifecycle.ignore_changes = [ami]`: a newer image never replaces the node by itself. A replacement starts with a **new, blank** data volume (the old one is kept, detached). For this demo node:
1. Drain the queues (the consumers finish).
2. `terraform apply -replace=aws_instance.node -var ami_id=<new>`. The new node imports the definitions from the secret on its first boot.
3. Delete the old data volume by hand once nothing on it is needed. Find it by `Name=<name>-data` and `state=available`.

**Alternative:** a separate `aws_ebs_volume` plus `aws_volume_attachment` survives replacements. But it attaches *after* boot, so the data-volume unit must wait for it (`RMQ_DATA_WAIT_SECONDS`), or `RMQ_DATA_VOLUME_REQUIRED=true` must fail the boot closed. That is backlog B-29. For production, a cluster (quorum queues across 3 nodes) is replaced node by node instead.

## Growing the data volume
`ebs_block_device` is in `ignore_changes`, because changing it would replace the node. Grow it in place instead. The filesystem is ext4:

```bash
aws ec2 modify-volume --volume-id <vol> --size <GiB>
# on the node:
sudo resize2fs "$(findmnt -no SOURCE /var/lib/rabbitmq)"
```

## Destroy
`terraform destroy` removes the node, the role, the security group and the secret. With `secret_recovery_days = 0` the secret goes at once; otherwise it can be restored for that many days, and its name stays taken. **The data volume survives** (`delete_on_termination = false`). Delete it by hand.

## Not here
- TLS on 5672: the AMI listens in plain AMQP inside the VPC. Use TLS (5671, with certificates from your PKI) before any untrusted network (backlog B-01).
- Clustering, backups (EBS snapshots through AWS Backup), CloudWatch alarms on the disk and memory alarms: see phase 010's runbook.
