# The cluster, the task definition, and the configuration files its config-init container
# writes. Task 10.10 adds Container Insights, the containers, volumes, and the service.

resource "aws_ecs_cluster" "this" {
  name = local.name

  # Requirement 9.2, and the data Requirement 3.9's size review uses.
  setting {
    name  = "containerInsights"
    value = "enabled"
  }

  tags = { Name = local.name }
}

resource "aws_ecs_task_definition" "this" {
  family                   = local.name
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = local.task_cpu
  memory                   = local.task_memory_mib
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn
  container_definitions    = jsonencode([local.config_init_container, local.token_refresher_container, local.gateway_container])

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  # Task-scoped and ephemeral: Fargate bind mounts with no host path, gone when the task
  # stops. config-init writes the first two for the other containers.
  volume {
    name = "run-config"
  }
  volume {
    name = "run-gcp"
  }
  volume {
    name = "tmp"
  }

  tags = { Name = local.name }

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

# Design, ECS service and task: Service.
resource "aws_ecs_service" "this" {
  name             = local.name
  cluster          = aws_ecs_cluster.this.arn
  task_definition  = aws_ecs_task_definition.this.arn
  launch_type      = "FARGATE"
  platform_version = "LATEST"

  # Requirement 3.3: gateway.min_tasks at creation, then autoscaling's (task 10.11).
  desired_count = local.min_tasks

  # Requirement 3.1: the app subnets, no public IP.
  network_configuration {
    subnets          = var.network.app_subnet_ids
    security_groups  = [aws_security_group.service.id]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.gateway.arn
    container_name   = "gateway"
    container_port   = 8080
  }
  health_check_grace_period_seconds = 60

  # A deployment adds new tasks before it stops old ones, and rolls back if they never
  # become healthy (Requirement 3.10).
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200
  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  # Requirement 3.12: tasks move back once a recovered zone is usable.
  availability_zone_rebalancing = "ENABLED"

  # Requirement 8.6, in both environments.
  enable_execute_command = false

  # Design, Tags: running tasks don't inherit the provider's default tags, so they get the
  # service's, and ECS adds its own aws:ecs:clusterName and aws:ecs:serviceName.
  propagate_tags          = "SERVICE"
  enable_ecs_managed_tags = true
  tags                    = { Name = local.name }

  lifecycle {
    ignore_changes = [desired_count]
  }

  # ECS refuses to register tasks with a target group no load balancer listens for.
  depends_on = [aws_lb_listener.https]
}

# The task's three containers (design: Task definition), one local each.
locals {
  # By digest (Requirement 3.2). Null while the digest is, which the task definition's
  # precondition reports.
  registry        = "${local.account_id}.dkr.ecr.${local.region}.amazonaws.com"
  gateway_image   = local.gateway_image_digest == null ? null : "${local.registry}/${local.repositories.gateway}@${local.gateway_image_digest}"
  refresher_image = local.refresher_image_digest == null ? null : "${local.registry}/${local.repositories.refresher}@${local.refresher_image_digest}"

  # Requirement 8.8: every container runs as distroless's nonroot user, the owner of the
  # shared directories in the token-refresher image, with a read-only root filesystem.
  container_base = {
    user                   = "65532"
    readonlyRootFilesystem = true
  }
  # Requirement 9.1: the environment's log group, one stream prefix per image.
  log_configuration = { for prefix in ["gateway", "token-refresher"] : prefix => {
    logDriver = "awslogs"
    options = {
      "awslogs-group"         = aws_cloudwatch_log_group.gateway.name
      "awslogs-region"        = local.region
      "awslogs-stream-prefix" = prefix
    }
  } }

  # Writes gateway.yaml and the Google credential file, then exits 0, which the others
  # wait for. Non-essential, as a container others wait on to succeed must be.
  config_init_container = merge(local.container_base, {
    name      = "config-init"
    image     = local.refresher_image
    command   = ["write-config"]
    essential = false
    mountPoints = [
      { sourceVolume = "run-config", containerPath = "/run/gateway", readOnly = false },
      { sourceVolume = "run-gcp", containerPath = "/run/gcp", readOnly = false },
    ]
    environment = [
      { name = "GATEWAY_YAML", value = local.gateway_yaml },
      { name = "GCP_CREDENTIALS_JSON", value = local.gcp_credentials_json },
    ]
    logConfiguration = local.log_configuration["token-refresher"]
  })

  # Writes a fresh AWS token for Google every 15 minutes (Requirement 5.3). With the
  # Bedrock fallback off, it's essential, so a refresher that can't get tokens for 30
  # minutes stops the task and ECS replaces it (Requirement 5.7). With it on, it's not,
  # and a restart policy restarts it if it exits (Requirement 5.16).
  token_refresher_container = merge(local.container_base, {
    name        = "token-refresher"
    image       = local.refresher_image
    command     = ["refresh"]
    essential   = !local.bedrock.enabled
    dependsOn   = [{ containerName = "config-init", condition = "SUCCESS" }]
    mountPoints = [{ sourceVolume = "run-gcp", containerPath = "/run/gcp", readOnly = false }]
    environment = [{ name = "GCP_TOKEN_AUDIENCE", value = local.google_audience }]
    # healthcheck fails once the token is missing or 30 minutes old. The start period
    # covers one failed first call and its retry 60 s later.
    healthCheck = {
      command     = ["CMD", "healthcheck"]
      interval    = 30
      timeout     = 5
      retries     = 3
      startPeriod = 60
    }
    logConfiguration = local.log_configuration["token-refresher"]
    },
    # The restart policy, only with the fallback on. refresh exits 0 on SIGTERM, so a task
    # being stopped doesn't restart it. Written as a filtered for expression, because a
    # conditional can't choose between objects of different shapes.
    { for k, v in { restartPolicy = { enabled = true, ignoredExitCodes = [0], restartAttemptPeriod = 60 } } : k => v if local.bedrock.enabled },
  )

  # The gateway. Its entry point is named here, so the task doesn't depend on the image's.
  gateway_container = merge(local.container_base, {
    name         = "gateway"
    image        = local.gateway_image
    entryPoint   = ["claude"]
    command      = ["gateway", "--config", "/run/gateway/gateway.yaml"]
    essential    = true
    stopTimeout  = 30
    portMappings = [{ containerPort = 8080, protocol = "tcp" }]
    # With the fallback off, it starts only once there's a token. With it on, it doesn't
    # wait, so tasks still start while AWS issues no tokens (Requirement 5.16).
    dependsOn = [
      { containerName = "config-init", condition = "SUCCESS" },
      { containerName = "token-refresher", condition = local.bedrock.enabled ? "START" : "HEALTHY" },
    ]
    mountPoints = [
      { sourceVolume = "run-config", containerPath = "/run/gateway", readOnly = true },
      { sourceVolume = "run-gcp", containerPath = "/run/gcp", readOnly = true },
      { sourceVolume = "tmp", containerPath = "/tmp", readOnly = false },
    ]
    environment = [
      { name = "CLAUDE_CONFIG_DIR", value = "/tmp/.claude" },
      { name = "HOME", value = "/tmp" },
      { name = "NODE_EXTRA_CA_CERTS", value = "/etc/claude/rds-global-bundle.pem" },
      { name = "GOOGLE_APPLICATION_CREDENTIALS", value = "/run/gcp/credentials.json" },
    ]
    # Requirement 7.1. Taken from the secret versions Terraform writes, so no task starts
    # before they have values. The OIDC client secret's value is set by the operator. The
    # JWT secret holds JSON, and each of its two keys is injected on its own, so
    # gateway.yaml can list both (Requirement 7.5).
    secrets = [
      { name = "GATEWAY_JWT_SECRET", valueFrom = "${aws_secretsmanager_secret_version.jwt.secret_arn}:current::" },
      { name = "GATEWAY_JWT_SECRET_PREVIOUS", valueFrom = "${aws_secretsmanager_secret_version.jwt.secret_arn}:previous::" },
      { name = "OIDC_CLIENT_SECRET", valueFrom = aws_secretsmanager_secret.this["oidc-client-secret"].arn },
      { name = "GATEWAY_DB_PASSWORD", valueFrom = aws_secretsmanager_secret_version.db_password.secret_arn },
    ]
    logConfiguration = local.log_configuration["gateway"]
  })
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
