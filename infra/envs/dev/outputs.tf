# The gateway module's outputs, for the operator: terraform output in this folder.

output "alb_dns_name" {
  description = "The load balancer's DNS name. The environment's hostname is a CNAME to it in state DNS (docs/handoff-dns.md)."
  value       = module.gateway.alb_dns_name
}

output "acm_validation_records" {
  description = "The DNS records that validate the certificate. Publish each in public DNS and keep it there, because ACM checks it again at each renewal."
  value       = module.gateway.acm_validation_records
}

output "task_role_arn" {
  description = "The task role, which the federation spike's one-off task runs as."
  value       = module.gateway.task_role_arn
}

output "oidc_secret_arn" {
  description = "The OIDC client secret. Terraform writes no value; the operator sets it at the IdP handover."
  value       = module.gateway.oidc_secret_arn
}
