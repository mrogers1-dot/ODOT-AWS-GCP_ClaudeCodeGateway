# Tests for the environment's ECS cluster, task definition, and service (task 10.10,
# design: ECS service and task). Mock AWS and random providers, no AWS calls. The
# containers are read back from the task definition's JSON and found by name.

mock_provider "aws" {
  override_during = plan

  mock_resource "aws_kms_key" {
    defaults = { key_id = "key-mock", arn = "arn:aws:kms:us-east-2:577881328002:key/key-mock" }
  }
  mock_resource "aws_db_instance" {
    defaults = { address = "claude-gateway.abc123.us-east-2.rds.amazonaws.com" }
  }
  mock_resource "aws_lb_target_group" {
    defaults = { arn = "arn:aws:elasticloadbalancing:us-east-2:577881328002:targetgroup/mock/1" }
  }
  mock_resource "aws_ecs_cluster" {
    defaults = { arn = "arn:aws:ecs:us-east-2:577881328002:cluster/mock" }
  }
  mock_resource "aws_ecs_task_definition" {
    defaults = { arn = "arn:aws:ecs:us-east-2:577881328002:task-definition/mock:1" }
  }
}

mock_provider "random" {}

# AWS computes these. A fixed value for each, so the tests can check which secret each
# variable comes from.
override_resource {
  target          = aws_secretsmanager_secret_version.jwt
  override_during = plan
  values          = { secret_arn = "arn:aws:secretsmanager:us-east-2:577881328002:secret:claude-gateway-prod/jwt-secret-AAAAAA" }
}
override_resource {
  target          = aws_secretsmanager_secret.this["oidc-client-secret"]
  override_during = plan
  values          = { arn = "arn:aws:secretsmanager:us-east-2:577881328002:secret:claude-gateway-prod/oidc-client-secret-BBBBBB" }
}
override_resource {
  target          = aws_secretsmanager_secret_version.db_password
  override_during = plan
  values          = { secret_arn = "arn:aws:secretsmanager:us-east-2:577881328002:secret:claude-gateway-prod/db-password-CCCCCC" }
}
override_resource {
  target          = aws_security_group.service
  override_during = plan
  values          = { id = "sg-service" }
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

run "cluster" {
  command = plan

  assert {
    # Requirement 9.2.
    condition = (
      aws_ecs_cluster.this.name == "claude-gateway-prod" &&
      aws_ecs_cluster.this.tags.Name == "claude-gateway-prod" &&
      [for s in aws_ecs_cluster.this.setting : { name = s.name, value = s.value }] == [{ name = "containerInsights", value = "enabled" }]
    )
    error_message = "The cluster must be claude-gateway-prod, Name-tagged, with Container Insights on."
  }
}

run "task_definition" {
  command = plan

  assert {
    # Requirement 3.9: Anthropic's reference size, from the settings.
    condition = (
      aws_ecs_task_definition.this.family == "claude-gateway-prod" &&
      aws_ecs_task_definition.this.tags.Name == "claude-gateway-prod" &&
      aws_ecs_task_definition.this.cpu == "1024" && aws_ecs_task_definition.this.memory == "2048" &&
      aws_ecs_task_definition.this.requires_compatibilities == toset(["FARGATE"]) &&
      aws_ecs_task_definition.this.network_mode == "awsvpc" &&
      [for p in aws_ecs_task_definition.this.runtime_platform : { os = p.operating_system_family, cpu = p.cpu_architecture }] == [{ os = "LINUX", cpu = "X86_64" }]
    )
    error_message = "The task definition must be claude-gateway-prod, Name-tagged, Fargate, awsvpc, X86_64 Linux, with 1024 CPU and 2048 MiB from the settings."
  }
  assert {
    # Task-scoped and ephemeral: bind mounts with no host path, EFS, or Docker volume.
    condition = (
      toset([for v in aws_ecs_task_definition.this.volume : v.name]) == toset(["run-config", "run-gcp", "tmp"]) &&
      alltrue([for v in aws_ecs_task_definition.this.volume : v.host_path == null && length(v.efs_volume_configuration) == 0 && length(v.docker_volume_configuration) == 0])
    )
    error_message = "The task must have exactly the run-config, run-gcp, and tmp volumes, each ephemeral."
  }
}

# Design, ECS service and task. The production fixture has the Bedrock fallback on.
run "containers" {
  command = plan

  assert {
    condition     = [for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name] == ["config-init", "token-refresher", "gateway"]
    error_message = "The task must have exactly config-init, token-refresher, and gateway."
  }
  assert {
    # Requirement 3.2: by digest, from the shared repositories.
    condition = { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c.image } == {
      "config-init"     = "577881328002.dkr.ecr.us-east-2.amazonaws.com/claude-gateway-token-refresher@sha256:2222222222222222222222222222222222222222222222222222222222222222"
      "token-refresher" = "577881328002.dkr.ecr.us-east-2.amazonaws.com/claude-gateway-token-refresher@sha256:2222222222222222222222222222222222222222222222222222222222222222"
      "gateway"         = "577881328002.dkr.ecr.us-east-2.amazonaws.com/claude-gateway@sha256:1111111111111111111111111111111111111111111111111111111111111111"
    }
    error_message = "config-init and token-refresher must run the token-refresher image, and gateway the gateway image, each by the settings' digest."
  }
  assert {
    # Requirement 8.8.
    condition     = alltrue([for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.user == "65532" && c.readonlyRootFilesystem == true && try(c.privileged, false) == false])
    error_message = "Every container must run as UID 65532 with a read-only root filesystem, unprivileged."
  }
  assert {
    # Requirement 9.1: one log group, a stream prefix per image.
    condition = { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c.logConfiguration } == {
      for name, prefix in { "config-init" = "token-refresher", "token-refresher" = "token-refresher", "gateway" = "gateway" } : name => {
        logDriver                         = "awslogs"
        options                           = { "awslogs-group" = "/ecs/claude-gateway-prod", "awslogs-region" = "us-east-2", "awslogs-stream-prefix" = prefix }
      }
    }
    error_message = "Every container must log with awslogs to /ecs/claude-gateway-prod, with the stream prefix of its image."
  }
}

run "config_init" {
  command = plan

  assert {
    condition = (
      { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["config-init"].command == ["write-config"] &&
      { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["config-init"].essential == false &&
      try({ for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["config-init"].dependsOn, []) == []
    )
    error_message = "config-init must run write-config first, as a non-essential container, so the others can wait for it to succeed."
  }
  assert {
    condition = { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["config-init"].mountPoints == [
      { sourceVolume = "run-config", containerPath = "/run/gateway", readOnly = false },
      { sourceVolume = "run-gcp", containerPath = "/run/gcp", readOnly = false },
    ]
    error_message = "config-init must write run-config at /run/gateway and run-gcp at /run/gcp."
  }
  assert {
    # Rendered by task 10.9; no secrets.
    condition = { for e in { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["config-init"].environment : e.name => e.value } == {
      GATEWAY_YAML         = local.gateway_yaml
      GCP_CREDENTIALS_JSON = local.gcp_credentials_json
    }
    error_message = "config-init must get exactly GATEWAY_YAML and GCP_CREDENTIALS_JSON, the rendered files."
  }
}

run "token_refresher" {
  command = plan

  assert {
    condition = (
      { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["token-refresher"].command == ["refresh"] &&
      { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["token-refresher"].dependsOn == [{ containerName = "config-init", condition = "SUCCESS" }] &&
      { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["token-refresher"].mountPoints == [
        { sourceVolume = "run-gcp", containerPath = "/run/gcp", readOnly = false },
      ]
    )
    error_message = "token-refresher must run refresh after config-init succeeds, writing only run-gcp at /run/gcp."
  }
  assert {
    # Requirement 8.3: the audience the task role allows.
    condition = { for e in { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["token-refresher"].environment : e.name => e.value } == {
      GCP_TOKEN_AUDIENCE = "https://iam.googleapis.com/projects/100000000001/locations/global/workloadIdentityPools/aws-dot-web-internal/providers/claude-gateway-prod"
    }
    error_message = "token-refresher must get exactly GCP_TOKEN_AUDIENCE, Production's Google audience."
  }
  assert {
    # Requirement 5.7: fails once the token is missing or 30 minutes old.
    condition = { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["token-refresher"].healthCheck == {
      command     = ["CMD", "healthcheck"]
      interval    = 30
      timeout     = 5
      retries     = 3
      startPeriod = 60
    }
    error_message = "token-refresher's health check must run healthcheck every 30 s, with a 5 s timeout, 3 retries, and a 60 s start period."
  }
}

run "gateway" {
  command = plan

  assert {
    condition = (
      { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["gateway"].entryPoint == ["claude"] &&
      { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["gateway"].command == ["gateway", "--config", "/run/gateway/gateway.yaml"] &&
      { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["gateway"].essential == true &&
      { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["gateway"].stopTimeout == 30 &&
      { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["gateway"].portMappings == [{ containerPort = 8080, protocol = "tcp" }]
    )
    error_message = "gateway must run claude gateway --config /run/gateway/gateway.yaml, essential, on port 8080, with 30 s to stop."
  }
  assert {
    condition = { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["gateway"].mountPoints == [
      { sourceVolume = "run-config", containerPath = "/run/gateway", readOnly = true },
      { sourceVolume = "run-gcp", containerPath = "/run/gcp", readOnly = true },
      { sourceVolume = "tmp", containerPath = "/tmp", readOnly = false },
    ]
    error_message = "gateway must read run-config and run-gcp, and write only tmp at /tmp."
  }
  assert {
    condition = { for e in { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["gateway"].environment : e.name => e.value } == {
      CLAUDE_CONFIG_DIR              = "/tmp/.claude"
      HOME                           = "/tmp"
      NODE_EXTRA_CA_CERTS            = "/etc/claude/rds-global-bundle.pem"
      GOOGLE_APPLICATION_CREDENTIALS = "/run/gcp/credentials.json"
    }
    error_message = "gateway must get exactly the design's four environment variables."
  }
  assert {
    # Requirement 7.1: from Secrets Manager, through the task definition.
    # The JWT secret holds JSON with the current and previous keys, and ECS injects each
    # key on its own (Requirement 7.5; design: Secrets).
    condition = { for s in { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["gateway"].secrets : s.name => s.valueFrom } == {
      GATEWAY_JWT_SECRET          = "arn:aws:secretsmanager:us-east-2:577881328002:secret:claude-gateway-prod/jwt-secret-AAAAAA:current::"
      GATEWAY_JWT_SECRET_PREVIOUS = "arn:aws:secretsmanager:us-east-2:577881328002:secret:claude-gateway-prod/jwt-secret-AAAAAA:previous::"
      OIDC_CLIENT_SECRET          = "arn:aws:secretsmanager:us-east-2:577881328002:secret:claude-gateway-prod/oidc-client-secret-BBBBBB"
      GATEWAY_DB_PASSWORD         = "arn:aws:secretsmanager:us-east-2:577881328002:secret:claude-gateway-prod/db-password-CCCCCC"
    }
    error_message = "gateway must get the JWT secret's current and previous keys, and the other two secrets, from the environment's secrets."
  }
  assert {
    # The only container with secrets.
    condition     = alltrue([for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : try(c.secrets, []) == [] if c.name != "gateway"])
    error_message = "Only the gateway container may get secrets."
  }
}

# Requirement 5.16: with the fallback on, tasks keep serving through Bedrock if tokens stop.
run "token_refresher_with_the_bedrock_fallback" {
  command = plan

  assert {
    condition = (
      { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["token-refresher"].essential == false &&
      { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["token-refresher"].restartPolicy == { enabled = true, ignoredExitCodes = [0], restartAttemptPeriod = 60 }
    )
    error_message = "With the fallback on, token-refresher must be non-essential, restarted if it exits with anything but 0."
  }
  assert {
    condition = { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["gateway"].dependsOn == [
      { containerName = "config-init", condition = "SUCCESS" },
      { containerName = "token-refresher", condition = "START" },
    ]
    error_message = "With the fallback on, gateway must start after config-init succeeds and token-refresher starts."
  }
}

# Requirement 5.7: with the fallback off, a refresher that can't get tokens stops the task.
run "token_refresher_without_the_bedrock_fallback" {
  command = plan

  variables {
    environment = "dev"
    settings    = yamldecode(file("tests/fixture-settings.yaml")).environments.dev
  }

  assert {
    condition = (
      { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["token-refresher"].essential == true &&
      try({ for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["token-refresher"].restartPolicy, null) == null
    )
    error_message = "With the fallback off, token-refresher must be essential, with no restart policy."
  }
  assert {
    condition = { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["gateway"].dependsOn == [
      { containerName = "config-init", condition = "SUCCESS" },
      { containerName = "token-refresher", condition = "HEALTHY" },
    ]
    error_message = "With the fallback off, gateway must start after config-init succeeds and token-refresher is healthy."
  }
  assert {
    # Development's own images, log group, and audience.
    condition = (
      { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["gateway"].image == "577881328002.dkr.ecr.us-east-2.amazonaws.com/claude-gateway@sha256:3333333333333333333333333333333333333333333333333333333333333333" &&
      { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["gateway"].logConfiguration.options["awslogs-group"] == "/ecs/claude-gateway-dev" &&
      { for c in jsondecode(aws_ecs_task_definition.this.container_definitions) : c.name => c }["token-refresher"].environment[0].value == "https://iam.googleapis.com/projects/100000000001/locations/global/workloadIdentityPools/aws-dot-web-internal/providers/claude-gateway-dev"
    )
    error_message = "Development's task must use its own image digests, log group, and Google audience."
  }
}

# Design, ECS service and task: Service.
run "service" {
  command = plan

  assert {
    # Requirement 3.1.
    condition = (
      aws_ecs_service.this.name == "claude-gateway-prod" && aws_ecs_service.this.tags.Name == "claude-gateway-prod" &&
      aws_ecs_service.this.cluster == aws_ecs_cluster.this.arn &&
      aws_ecs_service.this.task_definition == aws_ecs_task_definition.this.arn &&
      aws_ecs_service.this.launch_type == "FARGATE" && aws_ecs_service.this.platform_version == "LATEST"
    )
    error_message = "The service must be claude-gateway-prod, Name-tagged, running the task definition on Fargate LATEST in the environment's cluster."
  }
  assert {
    condition = [for n in aws_ecs_service.this.network_configuration : {
      subnets = n.subnets, security_groups = n.security_groups, assign_public_ip = n.assign_public_ip
      }] == [{
      subnets          = toset(["subnet-app-az1", "subnet-app-az2"])
      security_groups  = toset(["sg-service"])
      assign_public_ip = false
    }]
    error_message = "Tasks must run in the two app subnets, with only the service security group and no public IP."
  }
  assert {
    condition = [for l in aws_ecs_service.this.load_balancer : {
      target_group_arn = l.target_group_arn, container_name = l.container_name, container_port = l.container_port
      }] == [{
      target_group_arn = "arn:aws:elasticloadbalancing:us-east-2:577881328002:targetgroup/mock/1"
      container_name   = "gateway"
      container_port   = 8080
    }]
    error_message = "The service must register the gateway container's port 8080 with the target group."
  }
  assert {
    # Requirements 3.3, 3.10, and 3.12.
    condition = (
      aws_ecs_service.this.desired_count == 2 &&
      aws_ecs_service.this.deployment_minimum_healthy_percent == 100 &&
      aws_ecs_service.this.deployment_maximum_percent == 200 &&
      [for b in aws_ecs_service.this.deployment_circuit_breaker : { enable = b.enable, rollback = b.rollback }] == [{ enable = true, rollback = true }] &&
      aws_ecs_service.this.availability_zone_rebalancing == "ENABLED" &&
      aws_ecs_service.this.health_check_grace_period_seconds == 60
    )
    error_message = "The service must start at min_tasks, never drop below its running count in a deployment, roll back a failed one, rebalance across zones, and allow 60 s before health checks count."
  }
  assert {
    # Requirement 8.6.
    condition     = aws_ecs_service.this.enable_execute_command == false
    error_message = "The service must have ECS Exec off."
  }
  assert {
    # Design: Tags. Running tasks don't inherit the provider's default tags, so the service
    # gives them its own, and ECS adds its cluster and service tags.
    condition     = aws_ecs_service.this.propagate_tags == "SERVICE" && aws_ecs_service.this.enable_ecs_managed_tags == true
    error_message = "The service must give its tags to its tasks (propagate_tags = \"SERVICE\") and turn on ECS managed tags."
  }
}

run "development_service" {
  command = plan

  variables {
    environment = "dev"
    settings    = yamldecode(file("tests/fixture-settings.yaml")).environments.dev
  }

  assert {
    condition     = aws_ecs_service.this.name == "claude-gateway-dev" && aws_ecs_service.this.desired_count == 1 && aws_ecs_service.this.enable_execute_command == false
    error_message = "Development's service must be claude-gateway-dev, start at its own min_tasks, and have ECS Exec off too."
  }
}
