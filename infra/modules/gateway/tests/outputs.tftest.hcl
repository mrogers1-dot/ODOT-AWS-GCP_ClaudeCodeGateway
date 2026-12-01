# Tests for the gateway module's outputs (task 10.13, design: Terraform layout), which the
# environment roots pass on. acm.tftest.hcl checks acm_validation_records. Mock AWS and
# random providers, no AWS calls.

mock_provider "aws" {
  override_during = plan
}

mock_provider "random" {}

# AWS computes these. A fixed value for each, so the tests can check which one each output
# is. Every override sets the resource's ARN, because anything that names it checks it's
# well formed.
override_resource {
  target          = aws_lb.this
  override_during = plan
  values = {
    arn      = "arn:aws:elasticloadbalancing:us-east-2:577881328002:loadbalancer/app/claude-gateway-prod-alb/abc123"
    dns_name = "internal-claude-gateway-prod-alb-123456789.us-east-2.elb.amazonaws.com"
  }
}
override_resource {
  target          = aws_iam_role.task
  override_during = plan
  values          = { arn = "arn:aws:iam::577881328002:role/claude-gateway-prod-task" }
}
override_resource {
  target          = aws_secretsmanager_secret.this["oidc-client-secret"]
  override_during = plan
  values          = { arn = "arn:aws:secretsmanager:us-east-2:577881328002:secret:claude-gateway-prod/oidc-client-secret-BBBBBB" }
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

run "outputs" {
  command = plan

  assert {
    # The target of the hostname's CNAME in state DNS (task 14, docs/handoff-dns.md).
    condition     = output.alb_dns_name == "internal-claude-gateway-prod-alb-123456789.us-east-2.elb.amazonaws.com"
    error_message = "alb_dns_name must be the load balancer's DNS name."
  }
  assert {
    # What the federation spike's one-off task runs as (tasks 13 and 17).
    condition     = output.task_role_arn == "arn:aws:iam::577881328002:role/claude-gateway-prod-task"
    error_message = "task_role_arn must be the task role's ARN."
  }
  assert {
    # Where the operator puts the OIDC client secret's value (task 14).
    condition     = output.oidc_secret_arn == "arn:aws:secretsmanager:us-east-2:577881328002:secret:claude-gateway-prod/oidc-client-secret-BBBBBB"
    error_message = "oidc_secret_arn must be the OIDC client secret's ARN, not another secret's."
  }
}
