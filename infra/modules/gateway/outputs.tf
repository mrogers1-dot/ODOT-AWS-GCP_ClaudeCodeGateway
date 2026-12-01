# Read by the environment root, which passes them on as its own outputs.

output "alb_dns_name" {
  description = "The load balancer's DNS name. The environment's hostname is a CNAME to it in state DNS (docs/handoff-dns.md)."
  value       = aws_lb.this.dns_name
}

output "task_role_arn" {
  description = "The task role, which the federation spike's one-off task runs as."
  value       = aws_iam_role.task.arn
}

output "oidc_secret_arn" {
  description = "The OIDC client secret. Terraform writes no value; the operator sets it at the IdP handover."
  value       = aws_secretsmanager_secret.this["oidc-client-secret"].arn
}

output "acm_validation_records" {
  description = "The DNS records that validate the certificate. Publish each in public DNS and keep it there, because ACM checks it again at each renewal."
  value = [
    for o in aws_acm_certificate.this.domain_validation_options : {
      name  = o.resource_record_name
      type  = o.resource_record_type
      value = o.resource_record_value
    }
  ]
}
