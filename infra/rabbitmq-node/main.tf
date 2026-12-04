# One RabbitMQ node from packer-hardened-rabbitmq-ami: the smallest correct way to run it.
#
# The AMI's contract, which this module fulfils (installers/rabbitmq/files):
#   - the data volume at /dev/sdf, attached AT LAUNCH (D-30): the boot unit formats it once
#     (LABEL=rabbitmq-data) and mounts it at /var/lib/rabbitmq before the broker starts;
#   - the instance tag RabbitMQDefinitionsSecret = the secret's name, read through IMDS
#     instance tags (instance_metadata_tags = enabled), with ec2:DescribeTags as the fallback;
#   - secretsmanager:GetSecretValue on that one secret: the first boot imports the definitions;
#   - IMDSv2. Management listens on 127.0.0.1 only: reach it with an SSM port forward.

data "aws_partition" "current" {}

data "aws_ami" "rabbitmq" {
  count       = var.ami_id == "" ? 1 : 0
  owners      = ["self"]
  most_recent = true
  filter {
    name   = "name"
    values = ["${var.ami_name_prefix}*"]
  }
  filter {
    name   = "tag:Project"
    values = [var.project]
  }
  filter {
    name   = "state"
    values = ["available"]
  }
}

locals {
  ami_id     = var.ami_id != "" ? var.ami_id : data.aws_ami.rabbitmq[0].id
  kms_key_id = var.kms_key_id == "" ? null : var.kms_key_id
  partition  = data.aws_partition.current.partition
  # The tag key the bootstrap reads (rmq-ami.default: RMQ_SECRET_TAG).
  secret_tag = "RabbitMQDefinitionsSecret"
}

# ── The definitions secret: the container only ───────────────────────────────────────────────
# NO aws_secretsmanager_secret_version here, on purpose: the value (password hashes) would be
# stored in plain text in the Terraform state. The value is put by `make defs-upload` (a
# human, from a local render), and tests/node.tftest.hcl asserts there is no version resource.
resource "aws_secretsmanager_secret" "defs" {
  name                    = var.secret_name
  description             = "RabbitMQ definitions.json for ${var.name} (rmqdefs render; hashes, never passwords)"
  kms_key_id              = local.kms_key_id
  recovery_window_in_days = var.secret_recovery_days
}

# ── Network ─────────────────────────────────────────────────────────────────────────────────
resource "aws_security_group" "node" {
  name        = "${var.name}-node"
  description = "RabbitMQ node: AMQP from the clients only; no SSH (SSM)"
  vpc_id      = var.vpc_id
  tags        = { Name = "${var.name}-node" }
}

# Exactly one ingress rule per client CIDR, for 5672 only. 15672 (management) and 22 have no
# rule: management is loopback-only on the node, and access is SSM.
resource "aws_vpc_security_group_ingress_rule" "amqp" {
  for_each          = toset(var.client_cidrs)
  security_group_id = aws_security_group.node.id
  description       = "AMQP from a client range"
  ip_protocol       = "tcp"
  from_port         = 5672
  to_port           = 5672
  cidr_ipv4         = each.value
}

# Egress: HTTPS only, for the SSM agent and Secrets Manager (and ec2:DescribeTags). DNS (VPC
# resolver) and time (169.254.169.123) are link-local and need no rule. Without endpoints the
# AWS APIs are public addresses, so 0.0.0.0/0 on 443 is the narrowest rule that works (through
# a NAT gateway); with create_vpc_endpoints the rule points at the endpoints' group instead.
# trivy:ignore:AVD-AWS-0104 justified above: 443 only, to public AWS API addresses.
resource "aws_vpc_security_group_egress_rule" "https_anywhere" {
  count             = var.create_vpc_endpoints ? 0 : 1
  security_group_id = aws_security_group.node.id
  description       = "HTTPS to the AWS APIs (SSM, Secrets Manager, EC2) through NAT"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_egress_rule" "https_endpoints" {
  count                        = var.create_vpc_endpoints ? 1 : 0
  security_group_id            = aws_security_group.node.id
  description                  = "HTTPS to the VPC interface endpoints"
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  referenced_security_group_id = aws_security_group.endpoints[0].id
}

# ── Instance role ───────────────────────────────────────────────────────────────────────────
data "aws_iam_policy_document" "assume_ec2" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "node" {
  name               = "${var.name}-node"
  assume_role_policy = data.aws_iam_policy_document.assume_ec2.json
}

# SSM agent: sessions, Run Command (the RmqApplyDefinitions document), inventory.
resource "aws_iam_role_policy_attachment" "ssm_core" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

data "aws_iam_policy_document" "node" {
  # The one secret, by ARN. Never "*", never a name prefix.
  statement {
    sid       = "ReadDefinitions"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_secretsmanager_secret.defs.arn]
  }

  # Fallback when IMDS tags are unavailable. DescribeTags has no resource-level permissions.
  statement {
    sid       = "DescribeOwnTags"
    actions   = ["ec2:DescribeTags"]
    resources = ["*"]
  }

  # A customer-managed key on the secret: decrypt only through Secrets Manager.
  dynamic "statement" {
    for_each = var.kms_key_id == "" ? [] : [1]
    content {
      sid       = "DecryptDefinitionsViaSecretsManager"
      actions   = ["kms:Decrypt"]
      resources = [var.kms_key_id]
      condition {
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["secretsmanager.${var.region}.amazonaws.com"]
      }
    }
  }
}

resource "aws_iam_role_policy" "node" {
  name   = "rabbitmq-node"
  role   = aws_iam_role.node.id
  policy = data.aws_iam_policy_document.node.json
}

resource "aws_iam_instance_profile" "node" {
  name = "${var.name}-node"
  role = aws_iam_role.node.name
}

# ── The node ────────────────────────────────────────────────────────────────────────────────
resource "aws_instance" "node" {
  ami                    = local.ami_id
  instance_type          = var.instance_type
  subnet_id              = var.subnet_id
  vpc_security_group_ids = [aws_security_group.node.id]
  iam_instance_profile   = aws_iam_instance_profile.node.name
  ebs_optimized          = true
  # No key_name: there is no SSH key, access is SSM Session Manager.
  associate_public_ip_address = false

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required" # IMDSv2 only
    # 1: no container or forwarded hop on the node can reach IMDS (the builder used 2).
    http_put_response_hop_limit = 1
    # The bootstrap reads its secret's name from meta-data/tags/instance/ (U-V14).
    instance_metadata_tags = "enabled"
  }

  root_block_device {
    volume_type           = "gp3"
    encrypted             = true
    kms_key_id            = local.kms_key_id
    delete_on_termination = true
    tags                  = { Name = "${var.name}-root" }
  }

  # The data volume, in the LAUNCH mapping (D-30): it exists before local-fs.target, so the
  # boot unit never races a late attachment. delete_on_termination = false: the messages
  # outlive an accidental terminate (the volume stays, detached, until deleted by hand).
  ebs_block_device {
    device_name           = "/dev/sdf" # rmq-data-volume.default: RMQ_DATA_DEVICE
    volume_type           = "gp3"
    volume_size           = var.data_volume_size
    iops                  = var.data_volume_iops
    encrypted             = true
    kms_key_id            = local.kms_key_id
    delete_on_termination = false
    tags                  = { Name = "${var.name}-data" }
  }

  tags = {
    Name               = var.name
    (local.secret_tag) = aws_secretsmanager_secret.defs.name
    RabbitMQDataDevice = "/dev/sdf"
  }

  lifecycle {
    # A newer AMI must NOT replace the node silently: a replacement gets a NEW, blank data
    # volume (the old one is kept, detached, because of delete_on_termination = false), so
    # the queues would seem empty. Upgrades are deliberate: README.md, "Upgrading the AMI".
    # Changing the launch-time data volume would also force a replacement, hence
    # ebs_block_device: grow it in place instead (README.md, "Growing the data volume").
    ignore_changes = [ami, ebs_block_device]
  }
}

# ── Re-apply the definitions on demand (D-45) ───────────────────────────────────────────────
# After a rotation (make defs defs-upload), or when the first boot ran before the secret had a
# value. --source=secret: a stale local file must never win over the secret (L-30).
resource "aws_ssm_document" "apply_definitions" {
  name            = "${var.name}-RmqApplyDefinitions"
  document_type   = "Command"
  document_format = "YAML"
  content         = <<-YAML
    schemaVersion: "2.2"
    description: "Re-import RabbitMQ definitions from the Secrets Manager secret named by the instance tag ${local.secret_tag}"
    mainSteps:
      - action: aws:runShellScript
        name: applyDefinitions
        inputs:
          timeoutSeconds: "600"
          runCommand:
            - /usr/local/sbin/rmq-definitions-bootstrap.sh --force --source=secret
  YAML
}
