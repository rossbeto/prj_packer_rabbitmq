variable "region" {
  description = "Region of the node; the AMI must have been baked (or copied) here."
  type        = string
}

variable "vpc_id" {
  description = "VPC of the node."
  type        = string
}

variable "subnet_id" {
  description = "Subnet of the node. Private is expected: there is no public IP and no inbound SSH; access is SSM only."
  type        = string
}

variable "ami_id" {
  description = "An explicit AMI id. Empty: the newest available AMI of this account tagged Project=<project> whose name starts with ami_name_prefix."
  type        = string
  default     = ""
  validation {
    condition     = var.ami_id == "" || can(regex("^ami-[0-9a-f]{8,17}$", var.ami_id))
    error_message = "ami_id must be empty or ami-<hex>."
  }
}

variable "ami_name_prefix" {
  description = "Name prefix for the lookup. The default matches release images only; test images start with test-."
  type        = string
  default     = "packer-hardened-rabbitmq-ami-"
}

variable "project" {
  description = "The Project tag of the AMIs to consider (the bake's var.project)."
  type        = string
  default     = "prj_packer_rabbitmq"
}

variable "name" {
  description = "Name of the node and the prefix of its resources."
  type        = string
  default     = "rabbitmq-demo"
}

variable "instance_type" {
  description = "t3.small (2 GiB) is the smallest that runs the broker comfortably; the memory high watermark is 40 % of RAM by default."
  type        = string
  default     = "t3.small"
}

variable "client_cidrs" {
  description = "CIDRs allowed to reach AMQP (5672). Required, no default: an open broker must be a conscious choice, and 0.0.0.0/0 is refused."
  type        = list(string)
  validation {
    condition     = length(var.client_cidrs) > 0 && alltrue([for c in var.client_cidrs : can(cidrhost(c, 0)) && c != "0.0.0.0/0"])
    error_message = "client_cidrs must be a non-empty list of valid CIDRs, without 0.0.0.0/0."
  }
}

variable "data_volume_size" {
  description = "GiB of the data volume (/dev/sdf -> /var/lib/rabbitmq). At least 10: the broker raises a disk alarm below disk_free_limit = 2GB free, and a disk alarm BLOCKS every publisher (UNVERIFIED U-V33)."
  type        = number
  default     = 20
  validation {
    condition     = var.data_volume_size >= 10
    error_message = "data_volume_size must be >= 10 GiB (disk_free_limit is 2GB; see U-V33)."
  }
}

variable "data_volume_iops" {
  description = "gp3 IOPS (3000 is the gp3 baseline and free)."
  type        = number
  default     = 3000
}

variable "secret_name" {
  description = "Name of the Secrets Manager secret holding definitions.json (make defs-upload SECRET=<name>). Terraform creates the secret, never its value."
  type        = string
  default     = "rabbitmq-demo/definitions"
}

variable "secret_recovery_days" {
  description = "Days a deleted secret can be restored (7-30), or 0 to delete at once (a demo you recreate often)."
  type        = number
  default     = 7
  validation {
    condition     = var.secret_recovery_days == 0 || (var.secret_recovery_days >= 7 && var.secret_recovery_days <= 30)
    error_message = "secret_recovery_days must be 0 or 7-30."
  }
}

variable "kms_key_id" {
  description = "ARN of a customer-managed KMS key for both volumes and the secret. Empty: the AWS-managed keys (aws/ebs, aws/secretsmanager)."
  type        = string
  default     = ""
  validation {
    condition     = var.kms_key_id == "" || can(regex("^arn:aws[a-z-]*:kms:", var.kms_key_id))
    error_message = "kms_key_id must be empty or a KMS key ARN."
  }
}

variable "create_vpc_endpoints" {
  description = "Create interface endpoints (ssm, ssmmessages, ec2messages, secretsmanager, ec2) and limit the node's egress to them. false: egress 443 to anywhere (via a NAT gateway)."
  type        = bool
  default     = false
}

variable "endpoint_subnet_ids" {
  description = "Subnets of the endpoints (one per AZ). Empty: the node's subnet."
  type        = list(string)
  default     = []
}

variable "tags" {
  description = "Tags on every resource."
  type        = map(string)
  default = {
    ManagedBy = "terraform"
    Purpose   = "rabbitmq-demo-node"
  }
}
