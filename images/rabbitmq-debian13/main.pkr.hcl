packer {
  required_version = ">= 1.11.0"
  required_plugins {
    amazon = {
      # Exact pin for reproducible bakes. 1.8.2 fixed the 1.8.1 CPU regression on ARM hosts
      # (packer-plugin-amazon#676) and 1.8.1 fixed AWS API retries (InvalidAMIID.NotFound);
      # 1.8.3 is confirmed stable by users. Re-check at each phase start.
      version = "= 1.8.3"
      source  = "github.com/hashicorp/amazon"
    }
    ansible = {
      # Exact pin, like amazon. 1.1.6 is the latest release (checked 2026-12-04).
      version = "= 1.1.6"
      source  = "github.com/hashicorp/ansible"
    }
  }
}

locals {
  # Shell installers run before Ansible (pattern from the reference base image): each directory
  # under installers/ is uploaded, its ./install runs as root, then it is removed. installers/lib
  # (shared helpers) is uploaded once, next to them. Not /tmp itself: that is cleaned on reboot.
  remote_installers_dir = "/tmp/installers"
  pre_ansible_installers = {
    "apt-baseline" = { install_options = "" }
    "ssm-agent"    = { install_options = "--region ${var.region}" }
  }

  # In-bake checks (scripts/): uploaded together, because they source scripts/lib.sh. Evidence
  # is written on the builder to remote_evidence_dir and downloaded to build/evidence/<ami>/.
  remote_verify_dir   = "/tmp/rmq-verify"
  verify_scripts      = ["lib.sh", "smoke-test.sh", "security-checks.sh", "audit.sh", "final-cleanup.sh"]
  remote_evidence_dir = "/tmp/rmq-evidence"
  evidence_files      = ["lynis-report.dat", "packages.txt", "versions", "systemd-security.txt"]
  evidence_dir        = "${path.root}/../../build/evidence/${local.ami_name}"

  # An address inside the first allowed range, for the sshd Match probe (cidrhost 0: also valid
  # for a /32). Empty list = no Match rules = no probe.
  ssh_probe_allowed_addr = length(var.ssh_allowed_cidrs) == 0 ? "" : cidrhost(var.ssh_allowed_cidrs[0], 0)

  # Variables for the Ansible layer, as ONE JSON --extra-vars document: lists stay lists and no
  # shell quoting is involved (Packer passes extra_arguments as argv, not through a shell).
  ansible_vars = {
    build_user               = var.ssh_username
    ssh_allowed_cidrs        = var.ssh_allowed_cidrs
    ssh_build_cidrs          = var.ssh_build_cidrs
    os_update                = var.os_update
    install_cloudwatch_agent = var.install_cloudwatch_agent
  }

  # 20261204T120000Z -> 20261204120000. UTC, sortable, unique per bake.
  timestamp = formatdate("YYYYMMDDhhmmss", timestamp())

  # Upstream RabbitMQ version in the AMI name: "4.0.5-6+deb13u2" -> "4.0.5".
  # regex_replace, NOT replace(): Packer's replace() is literal, and '+' is not allowed in an
  # AMI name. The full Debian version stays in the tags and in /etc/rmq-ami/versions.
  rmq_tag = var.rabbitmq_version == "" ? "" : "${regex_replace(var.rabbitmq_version, "[-+~].*$", "")}-"

  ami_name = "${var.extra_prefix}${var.image_name}-${local.rmq_tag}${local.timestamp}"

  # Encryption key: null means the account's default EBS key (aws/ebs). One account, no
  # sharing, so the AWS-managed key is enough. Sharing cross-account would need a
  # customer-managed key (and snapshot_users as well as ami_users).
  kms_key_id = var.kms_key_id == "" ? null : var.kms_key_id

  tags = merge(var.extra_tags, {
    Name            = local.ami_name
    ImageName       = var.image_name
    Project         = var.project
    Owner           = var.owner
    ManagedBy       = "packer"
    Source          = var.source_repo_url
    GitCommit       = var.git_commit
    BaseAmiId       = data.amazon-ami.base.id
    BaseAmiName     = data.amazon-ami.base.name
    RabbitMQVersion = var.rabbitmq_version
    ErlangVersion   = var.erlang_version
    BuildTimestamp  = local.timestamp
  })
}

# The base image is PINNED by id (common.pkrvars.hcl), not `most_recent = true`: two bakes a
# week apart would otherwise sit on different bases. Moving the pin is a deliberate act:
# scripts/find-base-ami.sh prints the latest official Debian 13 image.
#
# Filtering on image-id AND owners also proves that the pinned id belongs to the trusted
# publisher, and keeps the base image's name available for the BaseAmiName tag.
data "amazon-ami" "base" {
  region = var.region
  owners = var.base_ami_owners
  filters = {
    image-id            = var.base_ami_id
    architecture        = "x86_64"
    root-device-type    = "ebs"
    virtualization-type = "hvm"
  }
}

source "amazon-ebs" "rabbitmq" {
  region        = var.region
  source_ami    = data.amazon-ami.base.id
  instance_type = var.instance_type

  # Network. Empty subnet_id means the default VPC.
  subnet_id                   = var.subnet_id == "" ? null : var.subnet_id
  associate_public_ip_address = var.ssh_interface == "public_ip"

  # How Packer reaches the builder (see variables.pkr.hcl, ssh_interface):
  #   public_ip       port 22 is opened ONLY to this machine's own public IP
  #   private_ip      from a runner inside the VPC; port 22 opened to builder_source_cidrs
  #   session_manager no inbound rule at all; needs the SSM agent on the SOURCE image and
  #                   the session-manager-plugin on this machine
  ssh_interface                             = var.ssh_interface
  ssh_username                              = var.ssh_username
  ssh_timeout                               = "10m"
  temporary_key_pair_type                   = "ed25519"
  temporary_key_pair_name                   = local.ami_name
  temporary_security_group_source_public_ip = var.ssh_interface == "public_ip"
  # (verify) An explicit source_cidrs list wins over source_public_ip, so it is only set for
  # private_ip. If the plugin treats `null` as "unset -> 0.0.0.0/0", pass the CIDRs anyway.
  temporary_security_group_source_cidrs = var.ssh_interface == "private_ip" ? var.builder_source_cidrs : null

  # session_manager only: a temporary instance profile that lets the builder's SSM agent
  # register. Packer creates and deletes it (needs iam:CreateRole/PassRole for the build role).
  dynamic "temporary_iam_instance_profile_policy_document" {
    for_each = var.ssh_interface == "session_manager" ? [1] : []
    content {
      Version = "2012-10-17"
      Statement {
        Effect   = "Allow"
        Action   = ["ssm:UpdateInstanceInformation", "ssmmessages:CreateControlChannel", "ssmmessages:CreateDataChannel", "ssmmessages:OpenControlChannel", "ssmmessages:OpenDataChannel"]
        Resource = ["*"]
      }
    }
  }

  # IMDSv2 only: on the builder now, and by default on every instance launched from the AMI.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }
  imds_support = "v2.0"

  shutdown_behavior = "terminate"

  # ── Volumes ────────────────────────────────────────────────────────────────
  # Root volume, encrypted.
  launch_block_device_mappings {
    device_name           = var.root_device_name
    volume_type           = "gp3"
    volume_size           = var.root_volume_size
    encrypted             = true
    kms_key_id            = local.kms_key_id
    delete_on_termination = true
  }

  # Builder-only scratch data volume, so the bake exercises the format and mount path of the
  # data-volume unit. It is NOT part of the AMI: see the no_device mapping below.
  launch_block_device_mappings {
    device_name           = var.data_device_name
    volume_type           = "gp3"
    volume_size           = var.builder_data_volume_size
    encrypted             = true
    kms_key_id            = local.kms_key_id
    delete_on_termination = true
  }

  # ami_block_device_mappings is MERGED over the mappings inherited from the builder; leaving a
  # device out does not remove it. Suppress the scratch volume explicitly, or it leaks into the
  # AMI and every launch that attaches its own volume at that device name fails.
  # scripts/verify-ami.sh asserts that the AMI has exactly one block device.
  ami_block_device_mappings {
    device_name = var.data_device_name
    no_device   = true
  }

  ami_block_device_mappings {
    device_name           = var.root_device_name
    volume_type           = "gp3"
    volume_size           = var.root_volume_size
    delete_on_termination = true
  }

  encrypt_boot = true
  kms_key_id   = local.kms_key_id

  # ── Output ─────────────────────────────────────────────────────────────────
  ami_name        = local.ami_name
  ami_description = "Hardened RabbitMQ ${var.rabbitmq_version} (Erlang ${var.erlang_version}) on Debian 13, built from ${var.git_commit}"
  ami_regions     = [] # single region; cross-region copy is out of scope
  skip_create_ami = var.skip_create_ami

  # Lifecycle: the image is marked deprecated after N days, so stale images stop showing up
  # in default searches (still launchable by id). 0 disables it.
  deprecate_at = var.ami_deprecate_days > 0 ? timeadd(timestamp(), "${var.ami_deprecate_days * 24}h") : null

  tags            = local.tags # the AMI
  snapshot_tags   = local.tags # its snapshots
  run_tags        = merge(local.tags, { Name = "${local.ami_name}-builder" })
  run_volume_tags = merge(local.tags, { Name = "${local.ami_name}-builder" })
}
