# terraform test with a MOCKED aws provider: no credentials, no API call, nothing created.
# `command = apply` runs against the mocks only, so computed values (the secret's ARN) are
# known and can be compared. tests/policy/test_infra.py adds the checks a test cannot make
# (no aws_secretsmanager_secret_version resource anywhere, no key_name).
mock_provider "aws" {
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
  mock_data "aws_iam_policy_document" {
    defaults = {
      json          = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
      minified_json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }
  mock_resource "aws_secretsmanager_secret" {
    defaults = { arn = "arn:aws:secretsmanager:eu-west-1:123456789012:secret:rabbitmq-demo/definitions-AbCdEf" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/rabbitmq-demo-node" }
  }
  mock_resource "aws_iam_instance_profile" {
    defaults = { arn = "arn:aws:iam::123456789012:instance-profile/rabbitmq-demo-node" }
  }
}

override_data {
  target = data.aws_ami.rabbitmq[0]
  values = { id = "ami-0123456789abcdef0" }
}

variables {
  region       = "eu-west-1"
  vpc_id       = "vpc-0123456789abcdef0"
  subnet_id    = "subnet-0123456789abcdef0"
  client_cidrs = ["10.20.0.0/16", "10.30.1.0/24"]
}

run "node_hardening" {
  command = apply

  assert {
    condition     = aws_instance.node.metadata_options[0].http_tokens == "required"
    error_message = "IMDSv2 must be required"
  }
  assert {
    condition     = aws_instance.node.metadata_options[0].http_put_response_hop_limit == 1
    error_message = "IMDS hop limit 1 on the node"
  }
  assert {
    condition     = aws_instance.node.metadata_options[0].instance_metadata_tags == "enabled"
    error_message = "instance tags in IMDS (the bootstrap reads its secret name there)"
  }
  # No key_name: a mocked computed attribute gets a random value, so test_infra.py checks the
  # configuration instead.
  assert {
    condition     = aws_instance.node.associate_public_ip_address == false
    error_message = "no public IP"
  }
  assert {
    condition     = aws_instance.node.root_block_device[0].encrypted == true
    error_message = "the root volume is encrypted"
  }
  assert {
    condition     = length(aws_instance.node.ebs_block_device) == 1
    error_message = "exactly one data volume"
  }
  assert {
    condition = alltrue([
      for v in aws_instance.node.ebs_block_device :
      v.encrypted == true && v.device_name == "/dev/sdf" && v.volume_type == "gp3" && v.volume_size == 20 && v.delete_on_termination == false
    ])
    error_message = "the data volume: /dev/sdf, gp3, 20 GiB, encrypted, kept on termination"
  }
  assert {
    condition     = aws_instance.node.ami == "ami-0123456789abcdef0"
    error_message = "the AMI comes from the lookup when ami_id is empty"
  }
}

run "secret_wiring" {
  command = apply

  assert {
    condition     = aws_instance.node.tags["RabbitMQDefinitionsSecret"] == "rabbitmq-demo/definitions"
    error_message = "the instance tag carries the secret's name"
  }
  assert {
    condition     = aws_instance.node.tags["RabbitMQDefinitionsSecret"] == aws_secretsmanager_secret.defs.name
    error_message = "the tag and the secret agree"
  }
  assert {
    condition = anytrue([
      for s in data.aws_iam_policy_document.node.statement :
      toset(s.actions) == toset(["secretsmanager:GetSecretValue"]) && toset(s.resources) == toset([aws_secretsmanager_secret.defs.arn])
    ])
    error_message = "GetSecretValue on exactly the secret's ARN"
  }
  assert {
    condition = alltrue(flatten([
      for s in data.aws_iam_policy_document.node.statement : [
        for a in s.actions : !startswith(a, "secretsmanager:") || toset(s.resources) == toset([aws_secretsmanager_secret.defs.arn])
      ]
    ]))
    error_message = "no secretsmanager action on any other resource (no *)"
  }
  assert {
    condition = alltrue([
      for s in data.aws_iam_policy_document.node.statement :
      !contains(s.resources, "*") || toset(s.actions) == toset(["ec2:DescribeTags"])
    ])
    error_message = "resource * only for ec2:DescribeTags"
  }
  assert {
    condition     = length([for s in data.aws_iam_policy_document.node.statement : s if anytrue([for a in s.actions : startswith(a, "kms:")])]) == 0
    error_message = "no KMS permission without a customer-managed key"
  }
  assert {
    condition     = strcontains(aws_ssm_document.apply_definitions.content, "rmq-definitions-bootstrap.sh --force --source=secret")
    error_message = "the SSM document re-imports from the secret, never from a local file"
  }
}

run "network_is_amqp_only" {
  command = apply

  assert {
    condition     = length(aws_vpc_security_group_ingress_rule.amqp) == 2
    error_message = "one ingress rule per client CIDR"
  }
  assert {
    condition = alltrue([
      for r in aws_vpc_security_group_ingress_rule.amqp :
      r.from_port == 5672 && r.to_port == 5672 && r.ip_protocol == "tcp" && r.security_group_id == aws_security_group.node.id
    ])
    error_message = "ingress is tcp/5672 only"
  }
  assert {
    condition     = toset([for r in aws_vpc_security_group_ingress_rule.amqp : r.cidr_ipv4]) == toset(["10.20.0.0/16", "10.30.1.0/24"])
    error_message = "ingress sources are exactly client_cidrs"
  }
  assert {
    condition     = length(aws_vpc_security_group_egress_rule.https_anywhere) == 1 && aws_vpc_security_group_egress_rule.https_anywhere[0].from_port == 443 && aws_vpc_security_group_egress_rule.https_anywhere[0].to_port == 443
    error_message = "egress is 443 only"
  }
  assert {
    condition     = length(aws_vpc_endpoint.interface) == 0 && length(aws_security_group.endpoints) == 0
    error_message = "no endpoints by default"
  }
}

run "with_endpoints_and_cmk" {
  command = apply
  variables {
    create_vpc_endpoints = true
    kms_key_id           = "arn:aws:kms:eu-west-1:123456789012:key/00000000-0000-0000-0000-000000000000"
    ami_id               = "ami-0fedcba9876543210"
  }
  assert {
    condition     = length(aws_vpc_security_group_egress_rule.https_anywhere) == 0
    error_message = "no 0.0.0.0/0 egress with endpoints"
  }
  assert {
    condition     = aws_vpc_security_group_egress_rule.https_endpoints[0].referenced_security_group_id == aws_security_group.endpoints[0].id
    error_message = "egress goes to the endpoints' group"
  }
  assert {
    condition     = toset(keys(aws_vpc_endpoint.interface)) == toset(["ssm", "ssmmessages", "ec2messages", "secretsmanager", "ec2"])
    error_message = "the five interface endpoints"
  }
  assert {
    condition = anytrue([
      for s in data.aws_iam_policy_document.node.statement :
      toset(s.actions) == toset(["kms:Decrypt"]) && anytrue([
        for c in s.condition : c.variable == "kms:ViaService" && toset(c.values) == toset(["secretsmanager.eu-west-1.amazonaws.com"])
      ])
    ])
    error_message = "kms:Decrypt only via Secrets Manager"
  }
  assert {
    condition     = aws_secretsmanager_secret.defs.kms_key_id == "arn:aws:kms:eu-west-1:123456789012:key/00000000-0000-0000-0000-000000000000"
    error_message = "the secret uses the CMK"
  }
  assert {
    condition     = length(data.aws_ami.rabbitmq) == 0
    error_message = "an explicit ami_id skips the lookup"
  }
  # The runs share one (mocked) state, so this run UPDATES the node of the runs above: a
  # different AMI must not replace it (ignore_changes = [ami]; a replacement would bring a new,
  # blank data volume).
  assert {
    condition     = aws_instance.node.ami == "ami-0123456789abcdef0"
    error_message = "a new AMI must not replace the running node"
  }
}

run "rejects_open_broker" {
  command = plan
  variables {
    client_cidrs = ["0.0.0.0/0"]
  }
  expect_failures = [var.client_cidrs]
}

run "rejects_small_data_volume" {
  command = plan
  variables {
    data_volume_size = 4
  }
  expect_failures = [var.data_volume_size]
}
