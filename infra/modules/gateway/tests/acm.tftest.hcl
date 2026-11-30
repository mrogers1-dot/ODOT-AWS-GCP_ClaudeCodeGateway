# Tests for the environment's certificate (task 10.4, design: D2 and Certificate). Mock AWS
# provider, no AWS calls.

# AWS computes these. Values the configuration sets replace the defaults, so an extra
# alternative name in the code still shows in the plan.
mock_provider "aws" {
  override_during = plan

  mock_resource "aws_acm_certificate" {
    defaults = {
      arn                       = "arn:aws:acm:us-east-2:577881328002:certificate/cert-mock"
      subject_alternative_names = []
      domain_validation_options = [{
        domain_name           = "claude-gateway.internal.dot.state.oh.us"
        resource_record_name  = "_abc123.claude-gateway.internal.dot.state.oh.us."
        resource_record_type  = "CNAME"
        resource_record_value = "_def456.mock.acm-validations.aws."
      }]
    }
  }
}

variables {
  environment      = "prod"
  project          = yamldecode(file("tests/fixture-settings.yaml")).project
  aws              = yamldecode(file("tests/fixture-settings.yaml")).aws
  netops           = yamldecode(file("tests/fixture-settings.yaml")).netops
  gcp              = yamldecode(file("tests/fixture-settings.yaml")).gcp
  oidc             = yamldecode(file("tests/fixture-settings.yaml")).oidc
  settings         = yamldecode(file("tests/fixture-settings.yaml")).environments.prod
  managed_settings = yamldecode(file("tests/fixture-managed-settings.yaml"))
  network = {
    vpc_id           = "vpc-mock"
    app_subnet_ids   = ["subnet-app-az1", "subnet-app-az2"]
    alb_subnet_ids   = ["subnet-alb-az1", "subnet-alb-az2"]
    alb_subnet_cidrs = ["10.231.230.128/26", "10.231.231.128/26"]
    data_subnet_ids  = ["subnet-data-az1", "subnet-data-az2"]
  }
}

run "certificate" {
  command = plan

  assert {
    # Requirements 2.1 and 13.2: exactly the gateway's hostname, which *.dot.state.oh.us doesn't cover.
    condition     = aws_acm_certificate.this.domain_name == "claude-gateway.internal.dot.state.oh.us"
    error_message = "The certificate must be for claude-gateway.internal.dot.state.oh.us."
  }
  assert {
    condition     = length(setsubtract(coalesce(aws_acm_certificate.this.subject_alternative_names, []), ["claude-gateway.internal.dot.state.oh.us"])) == 0
    error_message = "The certificate must name no hostname but the environment's own."
  }
  assert {
    # Requirement 2.7: ACM public certificate, DNS-validated, so ACM renews it.
    condition     = aws_acm_certificate.this.validation_method == "DNS"
    error_message = "The certificate must use DNS validation."
  }
  assert {
    condition     = aws_acm_certificate.this.key_algorithm == "RSA_2048"
    error_message = "The certificate's key must be RSA 2048, for the widest client support."
  }
  assert {
    condition     = aws_acm_certificate.this.tags.Name == "claude-gateway-prod"
    error_message = "The certificate's Name tag must be claude-gateway-prod (design: Tags)."
  }
}

run "development_certificate" {
  command = plan

  variables {
    environment = "dev"
    settings    = yamldecode(file("tests/fixture-settings.yaml")).environments.dev
  }

  assert {
    condition     = aws_acm_certificate.this.domain_name == "claude-gateway-dev.internal.dot.state.oh.us" && aws_acm_certificate.this.tags.Name == "claude-gateway-dev"
    error_message = "Development's certificate must be for claude-gateway-dev.internal.dot.state.oh.us, from its own settings section."
  }
}

run "validation_waits_for_this_certificate" {
  command = plan

  assert {
    # The apply waits here until the validation CNAME is in public DNS (task 14).
    condition     = aws_acm_certificate_validation.this.certificate_arn == "arn:aws:acm:us-east-2:577881328002:certificate/cert-mock"
    error_message = "The validation resource must wait for the environment's own certificate."
  }
}

run "validation_records_output" {
  command = plan

  assert {
    # What docs/handoff-dns.md asks to be published (task 14).
    condition = output.acm_validation_records == [{
      name  = "_abc123.claude-gateway.internal.dot.state.oh.us."
      type  = "CNAME"
      value = "_def456.mock.acm-validations.aws."
    }]
    error_message = "acm_validation_records must list each validation record's name, type, and value."
  }
}
