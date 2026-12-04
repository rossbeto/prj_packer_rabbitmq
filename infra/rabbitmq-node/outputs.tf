output "instance_id" {
  description = "The node."
  value       = aws_instance.node.id
}

output "private_ip" {
  description = "AMQP endpoint for the clients: amqp://<user>@<private_ip>:5672/<vhost>."
  value       = aws_instance.node.private_ip
}

output "ami_id" {
  description = "The AMI the node was launched from."
  value       = aws_instance.node.ami
}

output "secret_arn" {
  description = "Upload definitions.json here: make defs defs-upload SECRET=<this>."
  value       = aws_secretsmanager_secret.defs.arn
}

output "apply_definitions_document" {
  description = "SSM document that re-imports the definitions from the secret."
  value       = aws_ssm_document.apply_definitions.name
}

output "ssm_session_command" {
  description = "A shell on the node (Session Manager; needs the session-manager-plugin)."
  value       = "aws ssm start-session --region ${var.region} --target ${aws_instance.node.id}"
}

output "management_port_forward_command" {
  description = "The management UI/API (loopback-only on the node) at http://127.0.0.1:15672 on this machine."
  value       = "aws ssm start-session --region ${var.region} --target ${aws_instance.node.id} --document-name AWS-StartPortForwardingSession --parameters portNumber=15672,localPortNumber=15672"
}

output "amqp_port_forward_command" {
  description = "AMQP at 127.0.0.1:5672 on this machine, for scripts/client-roundtrip.py from outside the VPC."
  value       = "aws ssm start-session --region ${var.region} --target ${aws_instance.node.id} --document-name AWS-StartPortForwardingSession --parameters portNumber=5672,localPortNumber=5672"
}

output "apply_definitions_command" {
  description = "Re-import after a rotation, or when the first boot found the secret empty."
  value       = "aws ssm send-command --region ${var.region} --document-name ${aws_ssm_document.apply_definitions.name} --instance-ids ${aws_instance.node.id}"
}
