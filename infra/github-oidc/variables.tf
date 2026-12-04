variable "region" {
  description = "The ONE region the bakes run in (the same as common.pkrvars.hcl's region). EC2 actions anywhere else are denied."
  type        = string
}

variable "github_repository" {
  description = "owner/repo of this repository on GitHub, e.g. example-org/packer-rabbitmq."
  type        = string
  validation {
    # No wildcards: a `*` in the subject would trust every repository that matches it.
    condition     = can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repository))
    error_message = "github_repository must be exactly owner/repo, with no wildcard."
  }
}

variable "github_environment" {
  description = "The GitHub environment the build job runs in (build-ami.yml: ami-build). Only jobs in it can assume the role."
  type        = string
  default     = "ami-build"
  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+$", var.github_environment))
    error_message = "github_environment must be a plain environment name, with no wildcard."
  }
}

variable "create_provider" {
  description = "Create the account's GitHub OIDC provider. false if another stack already owns it (there is one per URL per account)."
  type        = bool
  default     = true
}

variable "role_name" {
  description = "Name of the build role."
  type        = string
  default     = "packer-rabbitmq-ami-build"
}

variable "project" {
  description = "Value of the Project tag Packer puts on the builder (images/rabbitmq-debian13: var.project). Instances and volumes can only be launched with it, and only instances carrying it can be stopped or terminated."
  type        = string
  default     = "prj_packer_rabbitmq"
}

variable "kms_key_arn" {
  description = "ARN of a customer-managed KMS key, when the bake sets kms_key_id. Empty: the AWS-managed aws/ebs key, which needs no grant."
  type        = string
  default     = ""
  validation {
    condition     = var.kms_key_arn == "" || can(regex("^arn:aws[a-z-]*:kms:", var.kms_key_arn))
    error_message = "kms_key_arn must be empty or a KMS key ARN."
  }
}

variable "session_manager" {
  description = "Also allow what ssh_interface = \"session_manager\" needs: Packer's temporary IAM role and instance profile (packer-*), PassRole to EC2, and SSM sessions."
  type        = bool
  default     = false
}

variable "permissions_boundary_arn" {
  description = "Optional permissions boundary for the role (an organization guardrail). Empty: none."
  type        = string
  default     = ""
}

variable "max_session_duration" {
  description = "Seconds. build-ami.yml asks for 3600; the job times out at 60 minutes."
  type        = number
  default     = 3600
}

variable "tags" {
  description = "Tags on every resource this stack creates."
  type        = map(string)
  default = {
    ManagedBy = "terraform"
    Purpose   = "packer-ami-build"
  }
}
