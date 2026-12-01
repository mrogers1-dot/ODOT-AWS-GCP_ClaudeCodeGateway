# Tests for the environment's CloudWatch dashboard (task 10.12, design: Observability).
# Mock AWS and random providers, no AWS calls. The dashboard is read back from its JSON.

mock_provider "aws" {
  override_during = plan
}

mock_provider "random" {}

# The load balancer metrics' dimensions. Each ARN is set too, because the listener and the
# service check that theirs are well formed.
override_resource {
  target          = aws_lb.this
  override_during = plan
  values = {
    arn        = "arn:aws:elasticloadbalancing:us-east-2:577881328002:loadbalancer/app/claude-gateway-prod-alb/abc123"
    arn_suffix = "app/claude-gateway-prod-alb/abc123"
  }
}
override_resource {
  target          = aws_lb_target_group.gateway
  override_during = plan
  values = {
    arn        = "arn:aws:elasticloadbalancing:us-east-2:577881328002:targetgroup/claude-gateway-prod-gateway/def456"
    arn_suffix = "targetgroup/claude-gateway-prod-gateway/def456"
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

# Design: request count, 5xx, healthy targets, running tasks, CPU and memory, and RDS CPU,
# connections, and storage. Each widget is reduced to its title and its metrics, each
# metric written as "namespace metric dimension value ... statistic".
run "dashboard" {
  command = plan

  assert {
    condition     = aws_cloudwatch_dashboard.this.dashboard_name == "claude-gateway-prod"
    error_message = "The dashboard must be claude-gateway-prod."
  }
  assert {
    condition = { for w in jsondecode(aws_cloudwatch_dashboard.this.dashboard_body).widgets : w.properties.title => [
      for m in w.properties.metrics : join(" ", concat([for x in m : x if can(tostring(x))], [try(m[length(m) - 1].stat, w.properties.stat)]))
      ] } == {
      "Requests" = [
        "AWS/ApplicationELB RequestCount LoadBalancer app/claude-gateway-prod-alb/abc123 Sum",
      ]
      "5xx responses" = [
        "AWS/ApplicationELB HTTPCode_ELB_5XX_Count LoadBalancer app/claude-gateway-prod-alb/abc123 Sum",
        "AWS/ApplicationELB HTTPCode_Target_5XX_Count LoadBalancer app/claude-gateway-prod-alb/abc123 TargetGroup targetgroup/claude-gateway-prod-gateway/def456 Sum",
      ]
      "Healthy targets" = [
        "AWS/ApplicationELB HealthyHostCount LoadBalancer app/claude-gateway-prod-alb/abc123 TargetGroup targetgroup/claude-gateway-prod-gateway/def456 Minimum",
      ]
      "Running tasks" = [
        "ECS/ContainerInsights RunningTaskCount ClusterName claude-gateway-prod ServiceName claude-gateway-prod Minimum",
      ]
      "Task CPU and memory (%)" = [
        "AWS/ECS CPUUtilization ClusterName claude-gateway-prod ServiceName claude-gateway-prod Average",
        "AWS/ECS MemoryUtilization ClusterName claude-gateway-prod ServiceName claude-gateway-prod Average",
      ]
      "Database CPU (%)" = [
        "AWS/RDS CPUUtilization DBInstanceIdentifier claude-gateway-prod Average",
      ]
      "Database connections" = [
        "AWS/RDS DatabaseConnections DBInstanceIdentifier claude-gateway-prod Maximum",
      ]
      "Database free storage" = [
        "AWS/RDS FreeStorageSpace DBInstanceIdentifier claude-gateway-prod Minimum",
      ]
    }
    error_message = "The dashboard must show requests, 5xx responses, healthy targets, running tasks, task CPU and memory, and the database's CPU, connections, and free storage, for this environment's resources."
  }
  assert {
    condition = alltrue([for w in jsondecode(aws_cloudwatch_dashboard.this.dashboard_body).widgets : (
      w.type == "metric" && w.properties.region == "us-east-2" && w.properties.view == "timeSeries"
    )])
    error_message = "Every widget must be a time series of metrics in us-east-2."
  }
}

run "development_dashboard" {
  command = plan

  variables {
    environment = "dev"
    settings    = yamldecode(file("tests/fixture-settings.yaml")).environments.dev
  }

  override_resource {
    target          = aws_lb.this
    override_during = plan
    values = {
      arn        = "arn:aws:elasticloadbalancing:us-east-2:577881328002:loadbalancer/app/claude-gateway-dev-alb/abc123"
      arn_suffix = "app/claude-gateway-dev-alb/abc123"
    }
  }
  override_resource {
    target          = aws_lb_target_group.gateway
    override_during = plan
    values = {
      arn        = "arn:aws:elasticloadbalancing:us-east-2:577881328002:targetgroup/claude-gateway-dev-gateway/def456"
      arn_suffix = "targetgroup/claude-gateway-dev-gateway/def456"
    }
  }

  assert {
    condition = (
      aws_cloudwatch_dashboard.this.dashboard_name == "claude-gateway-dev" &&
      strcontains(aws_cloudwatch_dashboard.this.dashboard_body, "\"DBInstanceIdentifier\",\"claude-gateway-dev\"") &&
      !strcontains(aws_cloudwatch_dashboard.this.dashboard_body, "claude-gateway-prod")
    )
    error_message = "Development's dashboard must be claude-gateway-dev and show only its own resources."
  }
}
