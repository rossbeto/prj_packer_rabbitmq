# Optional interface endpoints (create_vpc_endpoints = true): the node then needs no NAT and
# its egress goes only to these. ec2 is for the DescribeTags fallback. Interface endpoints are
# billed per hour per AZ: off by default for a demo.
# Not here: an S3 gateway endpoint (SSM agent self-update, patch baselines), logs (only with
# the CloudWatch agent: install_cloudwatch_agent in the bake), kms (only with kms_key_id).
locals {
  endpoint_services = var.create_vpc_endpoints ? toset(["ssm", "ssmmessages", "ec2messages", "secretsmanager", "ec2"]) : toset([])
  endpoint_subnets  = length(var.endpoint_subnet_ids) > 0 ? var.endpoint_subnet_ids : [var.subnet_id]
}

resource "aws_security_group" "endpoints" {
  count       = var.create_vpc_endpoints ? 1 : 0
  name        = "${var.name}-endpoints"
  description = "Interface endpoints for the RabbitMQ node: HTTPS from the node only"
  vpc_id      = var.vpc_id
  tags        = { Name = "${var.name}-endpoints" }
}

resource "aws_vpc_security_group_ingress_rule" "endpoints_from_node" {
  count                        = var.create_vpc_endpoints ? 1 : 0
  security_group_id            = aws_security_group.endpoints[0].id
  description                  = "HTTPS from the RabbitMQ node"
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  referenced_security_group_id = aws_security_group.node.id
}

resource "aws_vpc_endpoint" "interface" {
  for_each            = local.endpoint_services
  vpc_id              = var.vpc_id
  service_name        = "com.amazonaws.${var.region}.${each.key}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = local.endpoint_subnets
  security_group_ids  = [aws_security_group.endpoints[0].id]
  private_dns_enabled = true # the SDKs and the agent keep their default hostnames
  tags                = { Name = "${var.name}-${each.key}" }
}
