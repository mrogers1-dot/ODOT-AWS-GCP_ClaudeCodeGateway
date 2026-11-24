output "state_bucket" {
  description = "The S3 bucket that holds every stack's Terraform state."
  value       = aws_s3_bucket.state.bucket
}

output "repository_urls" {
  description = "ECR repository URLs, by repository name, for the images/*/build.ps1 scripts."
  value       = { for name, r in aws_ecr_repository.this : name => r.repository_url }
}

output "outbound_issuer_url" {
  description = "This account's outbound identity federation issuer, which the Google providers trust."
  value       = aws_iam_outbound_web_identity_federation.this.issuer_identifier
}
