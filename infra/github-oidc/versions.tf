# Applied ONCE per account by a human (AGENTS.md: never by an agent, never from CI).
# State: local by default. For a team, add a backend block (S3 with a lock table, or HCP);
# the role is small and rarely changes, so local state kept with the account owner also works.
terraform {
  required_version = ">= 1.10.0"
  required_providers {
    aws = {
      source = "hashicorp/aws"
      # 6.x: thumbprint_list on the OIDC provider is optional (AWS trusts GitHub's CA itself).
      # .terraform.lock.hcl pins the exact build; refresh it with `terraform init -upgrade`.
      version = ">= 6.0.0, < 7.0.0"
    }
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = var.tags
  }
}
