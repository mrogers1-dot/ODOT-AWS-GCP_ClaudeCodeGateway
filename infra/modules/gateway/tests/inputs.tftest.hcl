# Tests for the gateway module's inputs (task 10.1): a settings value that's still null
# stops only the resources that use it. The mock AWS provider makes no AWS calls, so these
# run anywhere: terraform -chdir=infra/modules/gateway test, or test.ps1.

mock_provider "aws" {}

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

run "valid_inputs_plan_in_full" {
  command = plan

  assert {
    condition     = aws_ecs_task_definition.this.family == "claude-gateway-prod"
    error_message = "With every setting decided, the plan must include the task definition claude-gateway-prod."
  }
  assert {
    condition     = aws_iam_role.task.name == "claude-gateway-prod-task"
    error_message = "With every setting decided, the plan must include the task role claude-gateway-prod-task."
  }
}

run "environment_must_be_prod_or_dev" {
  command = plan

  variables {
    environment = "staging"
  }

  expect_failures = [var.environment]
}

run "null_oidc_client_id_stops_the_task_definition" {
  command = plan

  variables {
    settings = merge(var.settings, { oidc = { client_id = null } })
  }

  expect_failures = [aws_ecs_task_definition.this]

  assert {
    condition     = local.task_definition_missing == ["environments.prod.oidc.client_id"]
    error_message = "The task definition's error must name environments.prod.oidc.client_id, and only it."
  }
}

# Every GCP, IdP, model, and image digest value null, as in config/settings.yaml today.
run "pending_values" {
  command = plan

  module {
    source = "./tests/pending"
  }
}

run "pending_values_are_each_named" {
  command = plan

  variables {
    gcp              = run.pending_values.gcp
    oidc             = run.pending_values.oidc
    settings         = run.pending_values.settings
    managed_settings = null
  }

  # Only the task role fails: Terraform doesn't plan the task definition, which names the
  # role, once the role has failed. So the task definition's list is checked directly.
  expect_failures = [aws_iam_role.task]

  assert {
    condition = toset(local.task_definition_missing) == toset([
      "oidc.issuer",
      "oidc.scopes",
      "oidc.allowed_email_domains",
      "oidc.groups_claim",
      "oidc.userinfo_fallback",
      "config/managed-settings.yaml",
      "gcp.pool_project_number",
      "gcp.workload_identity_pool_id",
      "environments.prod.oidc.client_id",
      "environments.prod.gcp.vertex_project_id",
      "environments.prod.gcp.workload_identity_provider_id",
      "environments.prod.gcp.service_account_email",
      "environments.prod.gcp.vertex_region",
      "environments.prod.models.allowed",
      "environments.prod.models.default_opus",
      "environments.prod.models.default_sonnet",
      "environments.prod.models.default_haiku",
      "environments.prod.gateway.gateway_image_digest",
      "environments.prod.gateway.refresher_image_digest",
    ])
    error_message = "The task definition must name each OIDC, Google, Vertex AI, model, image digest, and managed settings value that's null: ${join(", ", local.task_definition_missing)}."
  }
  assert {
    # Rendered only once every value they need is decided.
    condition     = local.gateway_yaml == null && local.gcp_credentials_json == null
    error_message = "gateway.yaml and the Google credential file must be null while a value they need is."
  }
  assert {
    condition = toset(local.task_role_missing) == toset([
      "gcp.pool_project_number",
      "gcp.workload_identity_pool_id",
      "environments.prod.gcp.workload_identity_provider_id",
    ])
    error_message = "The task role must name each Google audience setting that's null."
  }
}

# The network check (task 12) applies these resources before any GCP or IdP value is
# known (tasks.md, "Decisions this plan makes", item 2).
run "network_check_resources_plan_with_pending_values" {
  command = plan

  variables {
    gcp              = run.pending_values.gcp
    oidc             = run.pending_values.oidc
    settings         = run.pending_values.settings
    managed_settings = null
  }

  plan_options {
    target = [
      aws_kms_key.this,
      aws_cloudwatch_log_group.gateway,
      aws_security_group.alb,
      aws_security_group.service,
      aws_security_group.database,
      aws_vpc_security_group_egress_rule.service_https_out,
      aws_iam_role.execution,
      aws_iam_role_policy.execution,
      aws_ecs_cluster.this,
    ]
  }

  assert {
    condition     = aws_ecs_cluster.this.name == "claude-gateway-prod"
    error_message = "The network check's plan must include the cluster claude-gateway-prod."
  }
  assert {
    # Its one-off task pulls an image and writes logs, so the role needs its policy.
    condition     = aws_iam_role_policy.execution.role == "claude-gateway-prod-exec"
    error_message = "The network check's plan must include the execution role's policy."
  }
  assert {
    # Terraform removes a new group's default egress rule, so without this rule the task
    # could reach nothing.
    condition     = aws_vpc_security_group_egress_rule.service_https_out.from_port == 443
    error_message = "The network check's plan must include the tasks' HTTPS egress rule, service_https_out."
  }
}

# docs/handoff-dns.md requests each environment's certificate early, with only this target,
# so its validation record can be published before the environment is deployed.
run "certificate_plans_alone_with_pending_values" {
  command = plan

  variables {
    environment      = "dev"
    gcp              = run.pending_values.gcp
    oidc             = run.pending_values.oidc
    settings         = merge(run.pending_values.settings, { hostname = "claude-gateway-dev.internal.dot.state.oh.us" })
    managed_settings = null
  }

  plan_options {
    target = [aws_acm_certificate.this]
  }

  assert {
    condition     = aws_acm_certificate.this.domain_name == "claude-gateway-dev.internal.dot.state.oh.us" && aws_acm_certificate.this.validation_method == "DNS"
    error_message = "The certificate alone must plan, for the hostname, validated by DNS, while the GCP and IdP settings are null."
  }
}

# docs/handoff-dns.md creates each environment's load balancer early, with only these
# targets, so its hostname CNAME can be published and its certificate attached before the
# environment is deployed. The listener brings the load balancer, its security group, the
# target group, the certificate, and the access log bucket and its policy; the bucket's
# other settings and the security group's rule are their own resources.
run "load_balancer_plans_with_pending_values" {
  command = plan

  variables {
    gcp              = run.pending_values.gcp
    oidc             = run.pending_values.oidc
    settings         = run.pending_values.settings
    managed_settings = null
  }

  plan_options {
    target = [
      aws_lb_listener.https,
      aws_vpc_security_group_ingress_rule.alb_https_from_state_network,
      aws_s3_bucket_server_side_encryption_configuration.alb_logs,
      aws_s3_bucket_ownership_controls.alb_logs,
      aws_s3_bucket_lifecycle_configuration.alb_logs,
    ]
  }

  assert {
    condition     = aws_lb.this.name == "claude-gateway-prod-alb" && aws_lb.this.internal && aws_lb_listener.https.port == 443
    error_message = "The load balancer's plan must include the internal load balancer claude-gateway-prod-alb and its HTTPS listener."
  }
  assert {
    condition     = aws_vpc_security_group_ingress_rule.alb_https_from_state_network.from_port == 443
    error_message = "Without its HTTPS rule from the state network, the load balancer's group would admit nothing."
  }
  assert {
    condition     = aws_s3_bucket_lifecycle_configuration.alb_logs.rule[0].expiration[0].days == 30
    error_message = "The access log bucket must expire logs after logs.retention_days from the start."
  }
}