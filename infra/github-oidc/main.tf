# GitHub OIDC -> one IAM role that can bake this AMI, and nothing else.
#
# Trust: a token from GitHub Actions whose audience is STS and whose subject is exactly
#   repo:<owner>/<repo>:environment:<environment>
# StringEquals, never StringLike with `*`: a wildcard subject would let any branch, any PR from
# a fork (pull_request runs get `repo:o/r:pull_request`), or any other repository assume it.
# Binding to the environment (not a branch) means the environment's protection rules
# (required reviewers, allowed branches) ARE the approval gate for every bake.
#
# Alternatives (docs/ci.md has the snippets):
#   - sub = repo:<o>/<r>:ref:refs/heads/main   a branch instead of an environment; no reviewers
#   - also match job_workflow_ref               pin the exact workflow file (needs a custom
#                                               sub claim template on the repository)
#   - GitLab / another OIDC issuer              same shape: another provider URL, aud and sub

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  issuer_host = "token.actions.githubusercontent.com"
  audience    = "sts.amazonaws.com"
  subject     = "repo:${var.github_repository}:environment:${var.github_environment}"

  account   = data.aws_caller_identity.current.account_id
  partition = data.aws_partition.current.partition
  # The provider's ARN is predictable, so a provider owned elsewhere (create_provider = false)
  # needs no lookup and no extra read permission.
  provider_arn = var.create_provider ? aws_iam_openid_connect_provider.github[0].arn : "arn:${local.partition}:iam::${local.account}:oidc-provider/${local.issuer_host}"

  ec2 = "arn:${local.partition}:ec2:${var.region}"
  # AMIs (public ones included: the base image) have no account in their ARN.
  ec2_own = "arn:${local.partition}:ec2:${var.region}:${local.account}"
}

resource "aws_iam_openid_connect_provider" "github" {
  count          = var.create_provider ? 1 : 0
  url            = "https://${local.issuer_host}"
  client_id_list = [local.audience]
  # thumbprint_list omitted: IAM validates GitHub's certificate against its own trusted CAs.
}

data "aws_iam_policy_document" "trust" {
  statement {
    sid     = "GitHubActionsEnvironment"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.issuer_host}:aud"
      values   = [local.audience]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.issuer_host}:sub"
      values   = [local.subject]
    }
  }
}

resource "aws_iam_role" "build" {
  name                 = var.role_name
  description          = "Packer bake of the hardened RabbitMQ AMI, from GitHub Actions (${local.subject})"
  assume_role_policy   = data.aws_iam_policy_document.trust.json
  max_session_duration = var.max_session_duration
  permissions_boundary = var.permissions_boundary_arn == "" ? null : var.permissions_boundary_arn
  # No path: some tools (and the session-manager PassRole condition below) match role ARNs
  # without one, and a path adds nothing for a single role.
}

# ── What Packer's amazon-ebs builder does, and only that ─────────────────────────────────────
# Order of a bake: describe the base AMI -> temporary key pair + security group -> RunInstances
# (tagged) -> ... -> StopInstances -> CreateImage (+ snapshots) -> tags, deprecation ->
# TerminateInstances -> delete the key pair and the group. On failure it also deregisters the
# image and deletes its snapshots.
data "aws_iam_policy_document" "build" {
  # Read-only, account-wide: Describe* has no resource-level permissions.
  statement {
    sid       = "Describe"
    actions   = ["ec2:Describe*"]
    resources = ["*"]
  }

  # The builder instance and its volumes MUST carry Project=<project> at launch. This is what
  # makes the Stop/Terminate scoping below meaningful: only what this role launched can be
  # stopped. Packer sends run_tags / run_volume_tags in the RunInstances TagSpecifications.
  statement {
    sid       = "LaunchTaggedBuilder"
    actions   = ["ec2:RunInstances"]
    resources = ["${local.ec2_own}:instance/*", "${local.ec2_own}:volume/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/Project"
      values   = [var.project]
    }
  }

  # The other resources a launch touches: they carry no request tags, so no tag condition.
  statement {
    sid     = "LaunchWith"
    actions = ["ec2:RunInstances"]
    resources = [
      "${local.ec2}::image/*",
      "${local.ec2_own}:subnet/*",
      "${local.ec2_own}:security-group/*",
      "${local.ec2_own}:network-interface/*",
      "${local.ec2_own}:key-pair/*",
    ]
  }

  # Tags at launch (only as part of RunInstances, so this cannot retag anything else).
  statement {
    sid       = "TagAtLaunch"
    actions   = ["ec2:CreateTags"]
    resources = ["${local.ec2_own}:instance/*", "${local.ec2_own}:volume/*", "${local.ec2_own}:network-interface/*"]
    condition {
      test     = "StringEquals"
      variable = "ec2:CreateAction"
      values   = ["RunInstances"]
    }
  }

  statement {
    sid       = "OnlyOwnBuilder"
    actions   = ["ec2:StopInstances", "ec2:TerminateInstances", "ec2:ModifyInstanceAttribute"]
    resources = ["${local.ec2_own}:instance/*"]
    condition {
      test     = "StringEquals"
      variable = "ec2:ResourceTag/Project"
      values   = [var.project]
    }
  }

  # Packer's temporary key pair and security group are created untagged, so these can only
  # be scoped to the account and the region. (verify) If the pinned plugin ever tags them,
  # add an aws:RequestTag / ec2:ResourceTag condition here as well.
  statement {
    sid = "TemporaryAccess"
    actions = [
      "ec2:CreateKeyPair",
      "ec2:DeleteKeyPair",
      "ec2:CreateSecurityGroup",
      "ec2:DeleteSecurityGroup",
      "ec2:AuthorizeSecurityGroupIngress",
    ]
    resources = [
      "${local.ec2_own}:key-pair/*",
      "${local.ec2_own}:security-group/*",
      "${local.ec2_own}:vpc/*",
    ]
  }

  # The image itself. ModifyImageAttribute is how Packer would share it (ami_users is empty
  # here); EnableImageDeprecation is deprecate_at. CreateTags on images and snapshots is the
  # tags / snapshot_tags step, after CreateImage.
  statement {
    sid = "Image"
    actions = [
      "ec2:CreateImage",
      "ec2:RegisterImage",
      "ec2:DeregisterImage",
      "ec2:ModifyImageAttribute",
      "ec2:EnableImageDeprecation",
      "ec2:CreateSnapshot",
      "ec2:DeleteSnapshot",
      "ec2:ModifySnapshotAttribute",
      "ec2:CreateTags",
    ]
    resources = [
      "${local.ec2}::image/*",
      "${local.ec2_own}:snapshot/*",
      "${local.ec2_own}:instance/*",
      "${local.ec2_own}:volume/*",
    ]
  }

  # Belt and braces: whatever the statements above say, no EC2 call outside the one region.
  statement {
    sid       = "OneRegionOnly"
    effect    = "Deny"
    actions   = ["ec2:*"]
    resources = ["*"]
    condition {
      test     = "StringNotEquals"
      variable = "aws:RequestedRegion"
      values   = [var.region]
    }
  }

  # A customer-managed key (kms_key_id in the bake): EC2 uses it on the role's behalf, never
  # the role directly (kms:ViaService). The key policy must also allow this role.
  dynamic "statement" {
    for_each = var.kms_key_arn == "" ? [] : [1]
    content {
      sid       = "EbsKeyViaEc2"
      actions   = ["kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:DescribeKey", "kms:CreateGrant"]
      resources = [var.kms_key_arn]
      condition {
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["ec2.${var.region}.amazonaws.com"]
      }
    }
  }

  # ssh_interface = "session_manager" only. Packer names its temporary role and profile
  # packer-<uuid>. (verify) the exact action list against the pinned plugin on the first
  # session-manager bake (UNVERIFIED U-V34).
  dynamic "statement" {
    for_each = var.session_manager ? [1] : []
    content {
      sid = "TemporaryInstanceProfile"
      actions = [
        "iam:CreateRole",
        "iam:DeleteRole",
        "iam:GetRole",
        "iam:PutRolePolicy",
        "iam:DeleteRolePolicy",
        "iam:CreateInstanceProfile",
        "iam:DeleteInstanceProfile",
        "iam:GetInstanceProfile",
        "iam:AddRoleToInstanceProfile",
        "iam:RemoveRoleFromInstanceProfile",
      ]
      resources = [
        "arn:${local.partition}:iam::${local.account}:role/packer-*",
        "arn:${local.partition}:iam::${local.account}:instance-profile/packer-*",
      ]
    }
  }

  dynamic "statement" {
    for_each = var.session_manager ? [1] : []
    content {
      sid       = "PassTemporaryRoleToEc2"
      actions   = ["iam:PassRole"]
      resources = ["arn:${local.partition}:iam::${local.account}:role/packer-*"]
      condition {
        test     = "StringEquals"
        variable = "iam:PassedToService"
        values   = ["ec2.amazonaws.com"]
      }
    }
  }

  dynamic "statement" {
    for_each = var.session_manager ? [1] : []
    content {
      sid     = "SsmSessionToOwnBuilder"
      actions = ["ssm:StartSession"]
      resources = [
        "${local.ec2_own}:instance/*",
        "arn:${local.partition}:ssm:${var.region}::document/AWS-StartPortForwardingSession",
      ]
    }
  }

  dynamic "statement" {
    for_each = var.session_manager ? [1] : []
    content {
      sid     = "SsmEndOwnSession"
      actions = ["ssm:TerminateSession", "ssm:ResumeSession"]
      # A session id starts with the caller's role-session-name: build-ami.yml sets packer-<run id>.
      resources = ["arn:${local.partition}:ssm:${var.region}:${local.account}:session/packer-*"]
    }
  }

  dynamic "statement" {
    for_each = var.session_manager ? [1] : []
    content {
      sid       = "SsmWaitForAgent"
      actions   = ["ssm:DescribeInstanceInformation"]
      resources = ["*"] # no resource-level permissions
    }
  }
}

resource "aws_iam_role_policy" "build" {
  name   = "packer-ami-build"
  role   = aws_iam_role.build.id
  policy = data.aws_iam_policy_document.build.json
}
