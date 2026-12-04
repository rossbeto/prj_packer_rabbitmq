# terraform test with a MOCKED aws provider: no credentials, no API call, nothing created.
# `make test-terraform` runs it in the pinned TERRAFORM_IMAGE.
#
# A mocked aws_iam_policy_document renders no real JSON, so the assertions read the documents'
# INPUTS (the statement blocks), which come from the configuration and are not mocked. In the
# provider schema actions, resources, condition and values may come back as lists or sets: compare with toset() on both sides.
mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
  # The role and its policy validate that this is a JSON object; a random string is not.
  mock_data "aws_iam_policy_document" {
    defaults = {
      json          = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
      minified_json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }
}

variables {
  region            = "eu-west-1"
  github_repository = "example-org/packer-rabbitmq"
}

run "trust_is_exact" {
  command = plan

  assert {
    condition     = length(data.aws_iam_policy_document.trust.statement) == 1
    error_message = "the trust policy must have exactly one statement"
  }
  assert {
    condition     = data.aws_iam_policy_document.trust.statement[0].actions != null && toset(data.aws_iam_policy_document.trust.statement[0].actions) == toset(["sts:AssumeRoleWithWebIdentity"])
    error_message = "the role may only be assumed with a web identity"
  }
  assert {
    condition     = length(data.aws_iam_policy_document.trust.statement[0].condition) == 2
    error_message = "exactly two trust conditions: aud and sub"
  }
  assert {
    condition = alltrue([
      for c in data.aws_iam_policy_document.trust.statement[0].condition : c.test == "StringEquals"
    ])
    error_message = "every trust condition must be StringEquals (no StringLike)"
  }
  assert {
    condition = anytrue([
      for c in data.aws_iam_policy_document.trust.statement[0].condition :
      c.variable == "token.actions.githubusercontent.com:sub" && toset(c.values) == toset(["repo:example-org/packer-rabbitmq:environment:ami-build"])
    ])
    error_message = "sub must be exactly repo:<owner>/<repo>:environment:ami-build"
  }
  assert {
    condition = anytrue([
      for c in data.aws_iam_policy_document.trust.statement[0].condition :
      c.variable == "token.actions.githubusercontent.com:aud" && toset(c.values) == toset(["sts.amazonaws.com"])
    ])
    error_message = "aud must be sts.amazonaws.com"
  }
  assert {
    condition = alltrue(flatten([
      for c in data.aws_iam_policy_document.trust.statement[0].condition : [for v in c.values : !strcontains(v, "*")]
    ]))
    error_message = "no wildcard in any trust condition value"
  }
  assert {
    condition     = output.trusted_subject == "repo:example-org/packer-rabbitmq:environment:ami-build"
    error_message = "trusted_subject output"
  }
}

run "role_shape" {
  command = plan

  assert {
    condition     = aws_iam_role.build.path == null || aws_iam_role.build.path == "/"
    error_message = "the role has no path"
  }
  assert {
    condition     = aws_iam_role.build.max_session_duration == 3600
    error_message = "one-hour sessions"
  }
  assert {
    condition     = aws_iam_role.build.permissions_boundary == null
    error_message = "no permissions boundary unless one is given"
  }
  assert {
    condition     = length(aws_iam_openid_connect_provider.github) == 1
    error_message = "the provider is created by default"
  }
  assert {
    condition     = aws_iam_openid_connect_provider.github[0].url == "https://token.actions.githubusercontent.com"
    error_message = "the provider URL"
  }
  assert {
    condition     = toset(aws_iam_openid_connect_provider.github[0].client_id_list) == toset(["sts.amazonaws.com"])
    error_message = "the provider's audience"
  }
}

run "policy_scoping_defaults" {
  command = plan

  assert {
    condition = alltrue(flatten([
      for s in data.aws_iam_policy_document.build.statement : [
        for a in s.actions : !startswith(a, "iam:") && !startswith(a, "kms:") && !startswith(a, "ssm:")
      ]
    ]))
    error_message = "by default the policy grants no iam:, kms: or ssm: action"
  }
  assert {
    condition = alltrue(flatten([
      for s in data.aws_iam_policy_document.build.statement : [
        for a in s.actions : !strcontains(a, "*") || a == "ec2:Describe*" || s.effect == "Deny"
      ]
    ]))
    error_message = "the only wildcard action allowed is ec2:Describe* (and the region Deny)"
  }
  assert {
    condition = alltrue([
      for s in data.aws_iam_policy_document.build.statement :
      !contains(s.resources, "*") || s.sid == "Describe" || s.effect == "Deny"
    ])
    error_message = "resource * only for Describe* and the region Deny"
  }
  assert {
    condition = anytrue([
      for s in data.aws_iam_policy_document.build.statement :
      s.sid == "LaunchTaggedBuilder" && anytrue([
        for c in s.condition : c.variable == "aws:RequestTag/Project" && toset(c.values) == toset(["prj_packer_rabbitmq"])
      ])
    ])
    error_message = "RunInstances on instance/volume requires aws:RequestTag/Project"
  }
  assert {
    condition = anytrue([
      for s in data.aws_iam_policy_document.build.statement :
      s.sid == "OnlyOwnBuilder" && contains(s.actions, "ec2:TerminateInstances") && anytrue([
        for c in s.condition : c.variable == "ec2:ResourceTag/Project" && toset(c.values) == toset(["prj_packer_rabbitmq"])
      ])
    ])
    error_message = "TerminateInstances requires ec2:ResourceTag/Project"
  }
  assert {
    condition = length([
      for s in data.aws_iam_policy_document.build.statement : s.sid
      if contains(s.actions, "ec2:TerminateInstances") || contains(s.actions, "ec2:StopInstances")
    ]) == 1
    error_message = "Stop/Terminate appear only in the tag-scoped statement"
  }
  assert {
    condition = anytrue([
      for s in data.aws_iam_policy_document.build.statement :
      s.effect == "Deny" && anytrue([
        for c in s.condition : c.variable == "aws:RequestedRegion" && c.test == "StringNotEquals" && toset(c.values) == toset(["eu-west-1"])
      ])
    ])
    error_message = "EC2 outside the region is denied"
  }
}

run "create_provider_false" {
  command = plan
  variables {
    create_provider = false
  }
  assert {
    condition     = length(aws_iam_openid_connect_provider.github) == 0
    error_message = "no provider when create_provider = false"
  }
  assert {
    condition     = output.oidc_provider_arn == "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
    error_message = "the existing provider's ARN is derived"
  }
}

run "kms_and_session_manager" {
  command = plan
  variables {
    kms_key_arn     = "arn:aws:kms:eu-west-1:123456789012:key/00000000-0000-0000-0000-000000000000"
    session_manager = true
  }
  assert {
    condition = anytrue([
      for s in data.aws_iam_policy_document.build.statement :
      s.sid == "EbsKeyViaEc2" && toset(s.resources) == toset(["arn:aws:kms:eu-west-1:123456789012:key/00000000-0000-0000-0000-000000000000"]) && anytrue([
        for c in s.condition : c.variable == "kms:ViaService" && toset(c.values) == toset(["ec2.eu-west-1.amazonaws.com"])
      ])
    ])
    error_message = "KMS only on the given key, only via EC2 in the region"
  }
  assert {
    condition = anytrue([
      for s in data.aws_iam_policy_document.build.statement :
      s.sid == "PassTemporaryRoleToEc2" && anytrue([
        for c in s.condition : c.variable == "iam:PassedToService" && toset(c.values) == toset(["ec2.amazonaws.com"])
      ])
    ])
    error_message = "PassRole only to EC2"
  }
  assert {
    condition = alltrue(flatten([
      for s in data.aws_iam_policy_document.build.statement : [
        for r in s.resources : !startswith(r, "arn:aws:iam::") || endswith(r, "/packer-*")
      ]
    ]))
    error_message = "IAM only on Packer's temporary packer-* role and profile"
  }
}

run "rejects_wildcard_repository" {
  command = plan
  variables {
    github_repository = "example-org/*"
  }
  expect_failures = [var.github_repository]
}
