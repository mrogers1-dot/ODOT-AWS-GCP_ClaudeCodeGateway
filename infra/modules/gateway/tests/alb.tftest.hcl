# Tests for the environment's load balancer, listener, target group, and access log bucket
# (task 10.5, design: Load balancer). Mock AWS provider, no AWS calls. alb.tests.ps1
# checks what a plan can't show: that there's no other listener, that the listener and the
# load balancer wait for the certificate and the bucket policy, and that the expiry rule
# covers every object.

# AWS computes these. Fixed values, so the tests can check what refers to what.
mock_provider "aws" {
  override_during = plan

  mock_resource "aws_lb" {
    defaults = { arn = "arn:aws:elasticloadbalancing:us-east-2:577881328002:loadbalancer/app/mock/1" }
  }
  mock_resource "aws_lb_target_group" {
    defaults = { arn = "arn:aws:elasticloadbalancing:us-east-2:577881328002:targetgroup/mock/1" }
  }
  mock_resource "aws_acm_certificate" {
    defaults = { arn = "arn:aws:acm:us-east-2:577881328002:certificate/cert-mock" }
  }
  mock_resource "aws_s3_bucket" {
    defaults = {
      id  = "claude-gateway-prod-alb-logs-577881328002"
      arn = "arn:aws:s3:::claude-gateway-prod-alb-logs-577881328002"
    }
  }
}

override_resource {
  target          = aws_security_group.alb
  override_during = plan
  values          = { id = "sg-alb" }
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

run "load_balancer" {
  command = plan

  assert {
    # Requirement 1.3: reachable only inside the state network.
    condition     = aws_lb.this.internal == true && aws_lb.this.load_balancer_type == "application" && aws_lb.this.ip_address_type == "ipv4"
    error_message = "The load balancer must be an internal, IPv4 application load balancer."
  }
  assert {
    condition     = toset(aws_lb.this.subnets) == toset(["subnet-alb-az1", "subnet-alb-az2"]) && toset(aws_lb.this.security_groups) == toset(["sg-alb"])
    error_message = "The load balancer must be in the two load balancer subnets, with only the load balancer security group."
  }
  assert {
    # Requirement 3.5: long streams with gaps between tokens aren't cut off.
    condition     = aws_lb.this.idle_timeout == 3600
    error_message = "The load balancer's idle timeout must be 3600 seconds."
  }
  assert {
    condition     = aws_lb.this.drop_invalid_header_fields == true
    error_message = "The load balancer must drop invalid header fields."
  }
  assert {
    # Requirement 10.5.
    condition     = aws_lb.this.enable_deletion_protection == true
    error_message = "The load balancer must have deletion protection on."
  }
  assert {
    condition     = aws_lb.this.name == "claude-gateway-prod-alb" && aws_lb.this.tags.Name == "claude-gateway-prod-alb"
    error_message = "The load balancer's name and Name tag must be claude-gateway-prod-alb."
  }
}

run "https_listener" {
  command = plan

  assert {
    # Requirement 2.2: TLS 1.3 and 1.2 only.
    condition = (
      aws_lb_listener.https.load_balancer_arn == "arn:aws:elasticloadbalancing:us-east-2:577881328002:loadbalancer/app/mock/1" &&
      aws_lb_listener.https.port == 443 && aws_lb_listener.https.protocol == "HTTPS" &&
      aws_lb_listener.https.ssl_policy == "ELBSecurityPolicy-TLS13-1-2-2021-06"
    )
    error_message = "The load balancer's listener must be HTTPS on 443 with ELBSecurityPolicy-TLS13-1-2-2021-06."
  }
  assert {
    # Through the validation resource, so the listener waits until the certificate is issued.
    condition     = aws_lb_listener.https.certificate_arn == aws_acm_certificate_validation.this.certificate_arn && aws_acm_certificate_validation.this.certificate_arn == "arn:aws:acm:us-east-2:577881328002:certificate/cert-mock"
    error_message = "The listener must use the environment's one certificate, once it's validated."
  }
  assert {
    condition = (
      length(aws_lb_listener.https.default_action) == 1 &&
      aws_lb_listener.https.default_action[0].type == "forward" &&
      aws_lb_listener.https.default_action[0].target_group_arn == "arn:aws:elasticloadbalancing:us-east-2:577881328002:targetgroup/mock/1"
    )
    error_message = "The listener's one default action must forward to the gateway's target group."
  }
  assert {
    condition     = aws_lb_listener.https.tags.Name == "claude-gateway-prod-https"
    error_message = "The listener's Name tag must be claude-gateway-prod-https."
  }
}

run "target_group" {
  command = plan

  assert {
    # Fargate tasks in awsvpc mode register by IP. TLS ends at the load balancer.
    condition = (
      aws_lb_target_group.gateway.target_type == "ip" && aws_lb_target_group.gateway.protocol == "HTTP" &&
      aws_lb_target_group.gateway.port == 8080 && aws_lb_target_group.gateway.vpc_id == "vpc-mock"
    )
    error_message = "The target group must take IP targets on HTTP 8080 in the network stack's VPC."
  }
  assert {
    # Requirement 3.4: a task gets traffic only once the gateway and its database are ready.
    condition = (
      aws_lb_target_group.gateway.health_check[0].enabled == true &&
      aws_lb_target_group.gateway.health_check[0].protocol == "HTTP" &&
      aws_lb_target_group.gateway.health_check[0].path == "/readyz" &&
      aws_lb_target_group.gateway.health_check[0].matcher == "200" &&
      aws_lb_target_group.gateway.health_check[0].interval == 15 &&
      aws_lb_target_group.gateway.health_check[0].healthy_threshold == 2 &&
      aws_lb_target_group.gateway.health_check[0].unhealthy_threshold == 3
    )
    error_message = "The health check must be GET /readyz expecting 200, every 15 s, healthy after 2 and unhealthy after 3."
  }
  assert {
    # Requirement 3.7: longer than the gateway's 25-second drain.
    condition     = tostring(aws_lb_target_group.gateway.deregistration_delay) == "30"
    error_message = "The target group's deregistration delay must be 30 seconds."
  }
  assert {
    condition     = aws_lb_target_group.gateway.name == "claude-gateway-prod-gateway" && aws_lb_target_group.gateway.tags.Name == "claude-gateway-prod-gateway"
    error_message = "The target group's name and Name tag must be claude-gateway-prod-gateway."
  }
}

# Requirement 9.6. The logs hold client IPs, paths, and status codes, not request bodies
# or auth headers.
run "access_log_bucket" {
  command = plan

  assert {
    condition     = aws_s3_bucket.alb_logs.bucket == "claude-gateway-prod-alb-logs-577881328002" && aws_s3_bucket.alb_logs.tags.Name == "claude-gateway-prod-alb-logs"
    error_message = "The bucket must be claude-gateway-prod-alb-logs-577881328002, with Name tag claude-gateway-prod-alb-logs."
  }
  assert {
    # With no prefix, logs land under AWSLogs/<account>/, the path the policy allows.
    condition = (
      length(aws_lb.this.access_logs) == 1 &&
      aws_lb.this.access_logs[0].enabled == true &&
      aws_lb.this.access_logs[0].bucket == "claude-gateway-prod-alb-logs-577881328002" &&
      (aws_lb.this.access_logs[0].prefix == null || aws_lb.this.access_logs[0].prefix == "")
    )
    error_message = "The load balancer must send its access logs to claude-gateway-prod-alb-logs-577881328002, with no prefix."
  }
  assert {
    # ACLs off, as on the state bucket. Log delivery doesn't need them.
    condition = (
      aws_s3_bucket_ownership_controls.alb_logs.bucket == "claude-gateway-prod-alb-logs-577881328002" &&
      aws_s3_bucket_ownership_controls.alb_logs.rule[0].object_ownership == "BucketOwnerEnforced"
    )
    error_message = "The bucket's object ownership must be BucketOwnerEnforced."
  }
  assert {
    # The only encryption Elastic Load Balancing can deliver logs to (design: D7).
    condition = (
      aws_s3_bucket_server_side_encryption_configuration.alb_logs.bucket == "claude-gateway-prod-alb-logs-577881328002" &&
      [for r in aws_s3_bucket_server_side_encryption_configuration.alb_logs.rule : r.apply_server_side_encryption_by_default[0].sse_algorithm] == ["AES256"]
    )
    error_message = "The bucket must use SSE-S3 (AES256) default encryption."
  }
  assert {
    condition = (
      aws_s3_bucket_public_access_block.alb_logs.bucket == "claude-gateway-prod-alb-logs-577881328002" &&
      aws_s3_bucket_public_access_block.alb_logs.block_public_acls == true &&
      aws_s3_bucket_public_access_block.alb_logs.block_public_policy == true &&
      aws_s3_bucket_public_access_block.alb_logs.ignore_public_acls == true &&
      aws_s3_bucket_public_access_block.alb_logs.restrict_public_buckets == true
    )
    error_message = "The bucket must have all four Block Public Access settings on."
  }
  assert {
    condition = (
      aws_s3_bucket_policy.alb_logs.bucket == "claude-gateway-prod-alb-logs-577881328002" &&
      length(jsondecode(aws_s3_bucket_policy.alb_logs.policy).Statement) == 2
    )
    error_message = "The bucket policy must have exactly two statements: deny without TLS, and allow log delivery."
  }
  assert {
    condition = length([
      for s in jsondecode(aws_s3_bucket_policy.alb_logs.policy).Statement : s
      if s.Effect == "Deny" && s.Principal == "*" && s.Action == "s3:*" &&
      toset(s.Resource) == toset(["arn:aws:s3:::claude-gateway-prod-alb-logs-577881328002", "arn:aws:s3:::claude-gateway-prod-alb-logs-577881328002/*"]) &&
      s.Condition == { Bool = { "aws:SecureTransport" = "false" } }
    ]) == 1
    error_message = "The bucket policy must deny every request without TLS, on the bucket and its objects."
  }
  assert {
    # AWS's current policy for every Region; the account in the path limits it to this
    # account's load balancers.
    condition = length([
      for s in jsondecode(aws_s3_bucket_policy.alb_logs.policy).Statement : s
      if s.Effect == "Allow" && s.Principal == { Service = "logdelivery.elasticloadbalancing.amazonaws.com" } &&
      s.Action == "s3:PutObject" && s.Resource == "arn:aws:s3:::claude-gateway-prod-alb-logs-577881328002/AWSLogs/577881328002/*" &&
      try(s.Condition, null) == null
    ]) == 1
    error_message = "The bucket policy must let Elastic Load Balancing log delivery put objects under AWSLogs/577881328002/ only."
  }
  assert {
    condition = (
      aws_s3_bucket_lifecycle_configuration.alb_logs.bucket == "claude-gateway-prod-alb-logs-577881328002" &&
      length(aws_s3_bucket_lifecycle_configuration.alb_logs.rule) == 1 &&
      aws_s3_bucket_lifecycle_configuration.alb_logs.rule[0].status == "Enabled" &&
      aws_s3_bucket_lifecycle_configuration.alb_logs.rule[0].expiration[0].days == 30
    )
    # That the rule's filter is empty, so it covers every object, is checked by
    # alb.tests.ps1: an unset filter prefix is computed, so a plan can't show it.
    error_message = "The bucket's one lifecycle rule must expire objects after logs.retention_days, 30."
  }
}

run "access_log_expiry_follows_the_settings" {
  command = plan

  variables {
    settings = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.prod, { logs = { retention_days = 7 } })
  }

  assert {
    condition     = aws_s3_bucket_lifecycle_configuration.alb_logs.rule[0].expiration[0].days == 7
    error_message = "The access logs' expiry must come from logs.retention_days."
  }
}
