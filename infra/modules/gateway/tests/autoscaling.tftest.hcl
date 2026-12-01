# Tests for the ECS service's autoscaling (task 10.11, design: ECS service and task).
# Mock AWS and random providers, no AWS calls.

mock_provider "aws" {}

mock_provider "random" {}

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

run "scalable_target" {
  command = plan

  assert {
    # The environment's own service, by cluster and service name.
    condition = (
      aws_appautoscaling_target.this.service_namespace == "ecs" &&
      aws_appautoscaling_target.this.scalable_dimension == "ecs:service:DesiredCount" &&
      aws_appautoscaling_target.this.resource_id == "service/claude-gateway-prod/claude-gateway-prod"
    )
    error_message = "The scalable target must be the desired count of service claude-gateway-prod in cluster claude-gateway-prod."
  }
  assert {
    # Requirements 3.3 and 13.6: Production keeps 2 tasks and may add 2 more.
    condition     = aws_appautoscaling_target.this.min_capacity == 2 && aws_appautoscaling_target.this.max_capacity == 4
    error_message = "Production's scalable target must run between gateway.min_tasks (2) and gateway.max_tasks (4)."
  }
  assert {
    condition     = aws_appautoscaling_target.this.tags.Name == "claude-gateway-prod"
    error_message = "The scalable target's Name tag must be claude-gateway-prod (design: Tags)."
  }
}

run "development_scalable_target" {
  command = plan

  variables {
    environment = "dev"
    settings    = yamldecode(file("tests/fixture-settings.yaml")).environments.dev
  }

  assert {
    condition = (
      aws_appautoscaling_target.this.resource_id == "service/claude-gateway-dev/claude-gateway-dev" &&
      aws_appautoscaling_target.this.min_capacity == 1 &&
      aws_appautoscaling_target.this.max_capacity == 2
    )
    error_message = "Development's scalable target must be its own service, between its own gateway.min_tasks (1) and gateway.max_tasks (2)."
  }
}

run "target_tracking_on_cpu_and_memory" {
  command = plan

  assert {
    condition     = toset(keys(aws_appautoscaling_policy.this)) == toset(["cpu", "memory"])
    error_message = "There must be exactly two scaling policies, cpu and memory."
  }
  assert {
    # Requirement 3.11, design: average CPU 60%, below where a task reaches its limit on
    # concurrent upstream requests.
    condition = (
      aws_appautoscaling_policy.this["cpu"].name == "claude-gateway-prod-cpu" &&
      aws_appautoscaling_policy.this["cpu"].target_tracking_scaling_policy_configuration[0].predefined_metric_specification[0].predefined_metric_type == "ECSServiceAverageCPUUtilization" &&
      aws_appautoscaling_policy.this["cpu"].target_tracking_scaling_policy_configuration[0].target_value == 60
    )
    error_message = "The cpu policy, claude-gateway-prod-cpu, must track the service's average CPU at 60%."
  }
  assert {
    # Requirement 3.11, design: average memory 70%.
    condition = (
      aws_appautoscaling_policy.this["memory"].name == "claude-gateway-prod-memory" &&
      aws_appautoscaling_policy.this["memory"].target_tracking_scaling_policy_configuration[0].predefined_metric_specification[0].predefined_metric_type == "ECSServiceAverageMemoryUtilization" &&
      aws_appautoscaling_policy.this["memory"].target_tracking_scaling_policy_configuration[0].target_value == 70
    )
    error_message = "The memory policy, claude-gateway-prod-memory, must track the service's average memory at 70%."
  }
  assert {
    condition = alltrue([for p in aws_appautoscaling_policy.this : (
      p.policy_type == "TargetTrackingScaling" &&
      p.service_namespace == "ecs" &&
      p.scalable_dimension == "ecs:service:DesiredCount" &&
      p.resource_id == "service/claude-gateway-prod/claude-gateway-prod"
    )])
    error_message = "Both policies must be target tracking on the environment's scalable target."
  }
  assert {
    # Design: adds tasks within a minute of load, and removes them only after 5 minutes
    # without it. Scale-in stays on, so the service comes back down to its minimum.
    condition = alltrue([for p in aws_appautoscaling_policy.this : (
      p.target_tracking_scaling_policy_configuration[0].scale_in_cooldown == 300 &&
      p.target_tracking_scaling_policy_configuration[0].scale_out_cooldown == 60 &&
      p.target_tracking_scaling_policy_configuration[0].disable_scale_in != true
    )])
    error_message = "Both policies must have a 300 s scale-in cooldown and a 60 s scale-out cooldown, with scale-in on."
  }
}
