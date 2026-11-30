# The environment's certificate (design: D2 and Certificate): an ACM public certificate
# for exactly the gateway's hostname, validated by a CNAME in public DNS so ACM renews it
# on its own (Requirement 2.7).

resource "aws_acm_certificate" "this" {
  domain_name       = local.hostname
  validation_method = "DNS"
  key_algorithm     = "RSA_2048"

  tags = { Name = local.name }
}

# Waits until ACM sees the validation CNAME. The record goes in public DNS, outside this
# project, from the acm_validation_records output (task 14); the apply finishes once it's
# published. It stays published, because ACM checks it again at each renewal.
resource "aws_acm_certificate_validation" "this" {
  certificate_arn = aws_acm_certificate.this.arn
}
