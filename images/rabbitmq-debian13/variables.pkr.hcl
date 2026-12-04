# Every var.* used in this directory is declared here, each with a description.
# Pins live in common.pkrvars.hcl (always passed FIRST); per-build values in dev/release.

# ── Base image ───────────────────────────────────────────────────────────────
variable "base_ami_id" {
  type        = string
  description = "PINNED id of the official Debian 13 (x86_64) AMI in var.region. No default: an unpinned bake is not reproducible. Find the latest with scripts/find-base-ami.sh."

  validation {
    condition     = can(regex("^ami-[0-9a-f]{8,17}$", var.base_ami_id))
    error_message = "The base_ami_id must be an explicit ami-* id (set it in common.pkrvars.hcl; scripts/find-base-ami.sh prints the latest)."
  }
}

variable "base_ami_owners" {
  type        = list(string)
  description = "Trusted publishers of the base AMI. The pinned id must belong to one of them. \"amazon\" finds the official Debian images (verified by the reference build); Debian's own publisher account is the documented alternative (see scripts/find-base-ami.sh)."
  default     = ["amazon"]
}

variable "root_device_name" {
  type        = string
  description = "Root device name of the base AMI (scripts/find-base-ami.sh prints RootDeviceName). Official Debian AMIs use /dev/xvda."
  default     = "/dev/xvda"
}

# ── Build environment ────────────────────────────────────────────────────────
variable "region" {
  type        = string
  description = "AWS region for the builder, the base AMI lookup and the output AMI."
  default     = "eu-west-1"
}

variable "instance_type" {
  type        = string
  description = "Builder instance type. Must be a Nitro type (EBS as NVMe), so the bake exercises the same device naming as the fleet; t2.* (Xen) hides NVMe bugs."
  default     = "t3.medium"
}

variable "subnet_id" {
  type        = string
  description = "Builder subnet. Empty = the default VPC. The subnet needs egress to the Debian mirrors and AWS endpoints."
  default     = ""
}

variable "ssh_interface" {
  type        = string
  description = "How Packer reaches the builder: public_ip (laptop; port 22 open only to this host's public IP), private_ip (runner inside the VPC) or session_manager (no inbound rule; needs the SSM agent on the source image)."
  default     = "public_ip"

  validation {
    condition     = contains(["public_ip", "private_ip", "session_manager"], var.ssh_interface)
    error_message = "The ssh_interface must be one of public_ip, private_ip, session_manager."
  }
}

variable "ssh_username" {
  type        = string
  description = "Default login user of the base AMI (admin on official Debian images)."
  default     = "admin"
}

variable "builder_source_cidrs" {
  type        = list(string)
  description = "private_ip only: CIDRs allowed to reach the builder on port 22 (the runner's network)."
  default     = ["10.0.0.0/8"]
}

variable "root_volume_size" {
  type        = number
  description = "Root volume size in GiB (OS + logs; broker data lives on the data volume)."
  default     = 12
}

variable "data_device_name" {
  type        = string
  description = "Device name of the RabbitMQ data volume. The builder gets a scratch volume here (suppressed from the AMI); launches attach the real one at the same name."
  default     = "/dev/sdf"
}

variable "builder_data_volume_size" {
  type        = number
  description = "Size in GiB of the builder-only scratch data volume."
  default     = 8

  # rabbitmq.conf sets disk_free_limit.absolute = 2GB: on a smaller volume the smoke test's
  # broker starts in a disk alarm, which BLOCKS every publisher (a hang, found in L2).
  validation {
    condition     = var.builder_data_volume_size >= 4
    error_message = "The builder_data_volume_size must be at least 4 GiB (twice disk_free_limit)."
  }
}

variable "kms_key_id" {
  type        = string
  description = "KMS key (id, ARN or alias) for the AMI's snapshots. Empty = the account's default EBS key."
  default     = ""
}

# ── Output image ─────────────────────────────────────────────────────────────
variable "image_name" {
  type        = string
  description = "Base name of the AMI; the full name adds the prefix, the RabbitMQ version and a timestamp."
  default     = "packer-hardened-rabbitmq-ami"

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{2,60}$", var.image_name))
    error_message = "The image_name must be 3-61 lowercase letters, digits or dashes."
  }
}

variable "extra_prefix" {
  type        = string
  description = "Name prefix. \"test-\" for development builds, so a test image is never mistaken for a release; empty for releases."
  default     = ""
}

variable "skip_create_ami" {
  type        = bool
  description = "Run the whole bake but do not create an AMI. Defaults to true, so a bare `packer build .` publishes nothing; the make targets set it explicitly."
  default     = true
}

variable "ami_deprecate_days" {
  type        = number
  description = "Mark the AMI deprecated after this many days (0 = never)."
  default     = 180
}

variable "git_commit" {
  type        = string
  description = "Commit the AMI is built from (the only durable link from a running node back to source). Required for releases; development builds may use \"local\"."
  default     = "local"

  # Packer validations may only reference their own variable, so the release rule
  # ("an unprefixed image must carry a real commit") cannot live here. It is enforced by
  # `make validate`/`make bake-release` (scripts/check-release-vars.sh) and asserted on the
  # finished image by scripts/verify-ami.sh (GitCommit tag vs. name prefix).
  validation {
    condition     = can(regex("^(local|[0-9a-f]{7,40})$", var.git_commit))
    error_message = "The git_commit must be \"local\" or a 7-40 character hex commit id ($(git rev-parse HEAD))."
  }
}

# ── Tags ─────────────────────────────────────────────────────────────────────
variable "project" {
  type        = string
  description = "Project tag."
  default     = "prj_packer_rabbitmq"
}

variable "owner" {
  type        = string
  description = "Owner tag: team or contact responsible for the image."
  default     = "platform-team"
}

variable "source_repo_url" {
  type        = string
  description = "Source tag: URL of the repository that builds the image."
  default     = "https://github.com/<OWNER>/prj_packer_rabbitmq"
}

variable "extra_tags" {
  type        = map(string)
  description = "Additional tags (for example CostCenter or Environment) applied to the AMI, its snapshots and the builder."
  default     = {}
}

# ── OS layer (Ansible) ────────────────────────────────────────────────────────
variable "ssh_allowed_cidrs" {
  type        = list(string)
  description = "Networks from which members of ssh-users may log in over SSH (sshd Match rules, D-12). Everything else is denied by sshd. [] = no Match rules (rely on security groups only)."
  default     = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"]

  # Rendered into sshd_config and passed to the in-bake checks: CIDRs only.
  validation {
    condition     = alltrue([for c in var.ssh_allowed_cidrs : can(cidrhost(c, 0))])
    error_message = "Every ssh_allowed_cidrs entry must be a CIDR block, e.g. 10.0.0.0/8."
  }
}

variable "ssh_build_cidrs" {
  type        = list(string)
  description = "Extra source ranges allowed by sshd during the bake only (D-12 fallback 1, e.g. [\"<your-ip>/32\"]); removed and asserted by the final cleanup."
  default     = []

  # Passed to final-cleanup.sh, which removes them literally from sshd_config: CIDRs only.
  validation {
    condition     = alltrue([for c in var.ssh_build_cidrs : can(cidrhost(c, 0))])
    error_message = "Every ssh_build_cidrs entry must be a CIDR block, e.g. 198.51.100.7/32."
  }
}

variable "os_update" {
  type        = bool
  description = "dist-upgrade every package during the bake (immutable image: patching = rebake)."
  default     = true
}

variable "install_cloudwatch_agent" {
  type        = bool
  description = "Install the CloudWatch agent (signature-verified; fails closed until its key fingerprint is pinned in ansible/roles/aws_tools/defaults/main.yml)."
  default     = false
}

# ── RabbitMQ layer (used from phase 004; in the name and tags already) ──────
variable "rabbitmq_version" {
  type        = string
  description = "Exact Debian version of rabbitmq-server to install and hold. Empty = discovery bake (take what trixie ships, unpinned)."
  default     = ""

  # Spliced into the installer's command line inside single quotes: Debian version characters only.
  validation {
    condition     = can(regex("^[A-Za-z0-9.+:~-]*$", var.rabbitmq_version))
    error_message = "The rabbitmq_version must be a Debian package version (letters, digits, . + : ~ -) or empty."
  }
}

variable "erlang_version" {
  type        = string
  description = "Exact Debian version of erlang-base. Empty = let rabbitmq-server's dependency resolve it."
  default     = ""

  # Spliced into the installer's command line inside single quotes: Debian version characters only.
  validation {
    condition     = can(regex("^[A-Za-z0-9.+:~-]*$", var.erlang_version))
    error_message = "The erlang_version must be a Debian package version (letters, digits, . + : ~ -) or empty."
  }
}

# ── In-bake verification (phase 006) ──────────────────────────────────────────
variable "lynis_min_index" {
  type        = number
  description = "Fail the bake if the Lynis hardening index is below this (the report is downloaded to build/evidence/ first). (verify, U-V10) Lynis 3.1.4 gives a bare, UNhardened debian:trixie container 61, so 65 is the lowest value that still means something; raise it to the first real bake's index minus a few points."
  default     = 65

  validation {
    condition     = var.lynis_min_index >= 0 && var.lynis_min_index <= 100
    error_message = "The lynis_min_index must be between 0 and 100."
  }
}
