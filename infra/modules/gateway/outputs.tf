# Read by the environment root, which passes them on as its own outputs.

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
