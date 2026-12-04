output "build_role_arn" {
  description = "Set it as the repository variable AWS_BUILD_ROLE_ARN (docs/ci.md)."
  value       = aws_iam_role.build.arn
}

output "oidc_provider_arn" {
  description = "The GitHub OIDC provider the role trusts."
  value       = local.provider_arn
}

output "trusted_subject" {
  description = "The only `sub` claim the role accepts."
  value       = local.subject
}
