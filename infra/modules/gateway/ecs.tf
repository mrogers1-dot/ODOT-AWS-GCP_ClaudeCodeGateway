# The cluster, the task definition, and the configuration files its config-init container
# writes. Task 10.10 adds Container Insights, the containers, volumes, and the service.

resource "aws_ecs_cluster" "this" {
  name = local.name
}

resource "aws_ecs_task_definition" "this" {
  family                   = local.name
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = local.task_cpu
  memory                   = local.task_memory_mib
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn
  container_definitions    = jsonencode([])

  lifecycle {
    precondition {
      condition     = length(local.task_definition_missing) == 0
      error_message = "The task definition needs these settings, which are still null: ${join(", ", local.task_definition_missing)}. In config/settings.yaml, the comment next to each names the open question that decides it; config/managed-settings.yaml comes from task 11."
    }
    precondition {
      condition     = length(local.managed_keys_used) <= 1
      error_message = "config/managed-settings.yaml puts policy settings under ${join(" and ", local.managed_keys_used)}. The gateway refuses to start on a file with more than one of code, cli, and settings, so use one throughout."
    }
  }
}

# gateway.yaml and the Google credential file, which the config-init container writes for
# the others (design: Task definition). Both are null while a setting they need is, so the
# resources that don't use them still plan.
locals {
  # Every managed policy gets the default models, so sessions and background tasks start
  # on an allowed one (Requirement 5.10). A policy's own value stays, because task 11
  # brings each up to date. Content logging is off in every policy, whatever it says
  # (Requirement 9.8).
  default_model_env = {
    ANTHROPIC_DEFAULT_OPUS_MODEL   = local.models.default_opus
    ANTHROPIC_DEFAULT_SONNET_MODEL = local.models.default_sonnet
    ANTHROPIC_DEFAULT_HAIKU_MODEL  = local.models.default_haiku
  }
  content_logging_env = {
    for k in ["OTEL_LOG_USER_PROMPTS", "OTEL_LOG_ASSISTANT_RESPONSES", "OTEL_LOG_TOOL_DETAILS", "OTEL_LOG_TOOL_CONTENT", "OTEL_LOG_RAW_API_BODIES"] : k => "0"
  }

  # A policy's Claude Code settings are under code, cli, or settings, cli's earlier name.
  # The variables go under the one the file uses, or cli if no policy has any.
  managed_policies     = try(local.managed_settings.policies, [])
  managed_keys_used    = distinct(flatten([for p in local.managed_policies : [for k in ["code", "cli", "settings"] : k if contains(keys(p), k)]]))
  managed_settings_key = length(local.managed_keys_used) == 1 ? local.managed_keys_used[0] : "cli"
  managed = length(local.task_definition_missing) > 0 ? null : merge(local.managed_settings, {
    policies = [for p in local.managed_policies : merge(p, {
      (local.managed_settings_key) = merge(try(p[local.managed_settings_key], {}), {
        env = merge(local.default_model_env, try(p[local.managed_settings_key].env, {}), local.content_logging_env)
      })
    })]
  })

  gateway_yaml = length(local.task_definition_missing) > 0 ? null : templatefile("${path.module}/templates/gateway.yaml.tftpl", {
    name              = local.name
    public_url        = local.public_url
    trusted_proxies   = var.network.alb_subnet_cidrs
    allow_cidrs       = sort([for e in data.aws_ec2_managed_prefix_list.state_network.entries : e.cidr])
    oidc_issuer       = local.oidc_issuer
    oidc_client_id    = local.oidc_client_id
    oidc_options      = { for k, v in local.oidc_options : k => v if v != "" }
    session_ttl_hours = local.session_ttl_hours
    db_host           = aws_db_instance.this.address
    vertex_region     = local.vertex_region
    vertex_project_id = local.vertex_project_id
    bedrock           = local.bedrock
    models            = local.models.allowed
    managed           = local.managed
  })

  gcp_credentials_json = length(local.task_definition_missing) > 0 ? null : templatefile("${path.module}/templates/gcp-credentials.json.tftpl", {
    google_provider       = local.google_provider
    service_account_email = local.service_account_email
  })
}
