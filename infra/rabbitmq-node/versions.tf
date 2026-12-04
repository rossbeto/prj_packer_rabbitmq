# A demo consumer of the AMI: one node, applied by a human (README.md has the order).
# Never applied by an agent or from CI; `make lint-terraform` only runs the mocked tests.
terraform {
  required_version = ">= 1.10.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0.0, < 7.0.0" # the exact build is in .terraform.lock.hcl
    }
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = var.tags
  }
}
