# Tests for the environment's logs, alert topics, alarms, and event notifications (task
# 10.12, design: Observability). Mock AWS and random providers, no AWS calls.

mock_provider "aws" {
  override_during = plan

  mock_resource "aws_kms_key" {
    defaults = { key_id = "key-mock", arn = "arn:aws:kms:us-east-2:577881328002:key/key-mock" }
  }
}

mock_provider "random" {}

# AWS computes these. A fixed value for each, so the tests can check what publishes where.
override_resource {
  target          = aws_sns_topic.this["critical"]
  override_during = plan
  values          = { arn = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-critical" }
}
override_resource {
  target          = aws_sns_topic.this["warning"]
  override_during = plan
  values          = { arn = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-warning" }
}
# The load balancer alarms' dimensions. Each ARN is set too, because the listener and the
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
# The resources the event rules match.
override_resource {
  target          = aws_ecs_service.this
  override_during = plan
  values          = { arn = "arn:aws:ecs:us-east-2:577881328002:service/claude-gateway-prod/claude-gateway-prod" }
}
override_resource {
  target          = aws_acm_certificate.this
  override_during = plan
  values          = { arn = "arn:aws:acm:us-east-2:577881328002:certificate/cert-mock" }
}
# The load balancer subnets' zones, which the per-zone alarms are keyed by.
override_data {
  target = data.aws_subnet.alb[0]
  values = { availability_zone = "us-east-2a" }
}
override_data {
  target = data.aws_subnet.alb[1]
  values = { availability_zone = "us-east-2b" }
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

# Requirements 9.1 and 8.7.
run "log_group" {
  command = plan

  assert {
    condition = (
      aws_cloudwatch_log_group.gateway.name == "/ecs/claude-gateway-prod" &&
      aws_cloudwatch_log_group.gateway.retention_in_days == 30 &&
      aws_cloudwatch_log_group.gateway.kms_key_id == "arn:aws:kms:us-east-2:577881328002:key/key-mock" &&
      aws_cloudwatch_log_group.gateway.tags.Name == "/ecs/claude-gateway-prod"
    )
    error_message = "The log group must be /ecs/claude-gateway-prod, kept for logs.retention_days (30), encrypted with the environment's key, and Name-tagged."
  }
}

run "log_retention_follows_the_settings" {
  command = plan

  variables {
    settings = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.prod, { logs = { retention_days = 90 } })
  }

  assert {
    condition     = aws_cloudwatch_log_group.gateway.retention_in_days == 90
    error_message = "The log group's retention must come from logs.retention_days."
  }
}

# Requirements 9.4 and 8.7.
run "alert_topics" {
  command = plan

  assert {
    condition     = toset(keys(aws_sns_topic.this)) == toset(["critical", "warning"])
    error_message = "There must be exactly two alert topics, critical and warning."
  }
  assert {
    condition = alltrue([for k, t in aws_sns_topic.this : (
      t.name == "claude-gateway-prod-${k}" &&
      t.kms_master_key_id == "arn:aws:kms:us-east-2:577881328002:key/key-mock" &&
      t.tags.Name == "claude-gateway-prod-${k}"
    )])
    error_message = "The topics must be claude-gateway-prod-critical and claude-gateway-prod-warning, encrypted with the environment's key, and Name-tagged."
  }
}

# Requirement 9.4: one email subscription per address in the settings.
run "email_subscriptions" {
  command = plan

  variables {
    settings = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.prod, {
      alerts = {
        critical_emails    = ["one@example.test", "two@example.test"]
        warning_emails     = ["two@example.test"]
        inspector_findings = true
      }
    })
  }

  assert {
    condition = toset([for s in aws_sns_topic_subscription.email : {
      topic_arn = s.topic_arn, protocol = s.protocol, endpoint = s.endpoint
      }]) == toset([
      { topic_arn = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-critical", protocol = "email", endpoint = "one@example.test" },
      { topic_arn = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-critical", protocol = "email", endpoint = "two@example.test" },
      { topic_arn = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-warning", protocol = "email", endpoint = "two@example.test" },
    ])
    error_message = "Each address in alerts.critical_emails and alerts.warning_emails must have one email subscription to its topic, and no other subscription may exist."
  }
}

# Design: D7. With AWS-managed keys, the log group uses CloudWatch's own encryption and the
# topics aren't encrypted.
run "with_aws_managed_keys" {
  command = plan

  variables {
    settings = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.prod, { use_customer_managed_key = false })
  }

  assert {
    condition     = aws_cloudwatch_log_group.gateway.kms_key_id == null && alltrue([for t in aws_sns_topic.this : t.kms_master_key_id == null])
    error_message = "With use_customer_managed_key: false, neither the log group nor the topics may name a key."
  }
}

# Each topic's access policy: the account manages it, and only this environment's alarms,
# EventBridge rules, and database may publish to it. Statements are found by principal.
run "topic_policies" {
  command = plan

  variables {
    # So the test can tell this environment's sources from another environment's.
    environment = "dev"
    settings    = yamldecode(file("tests/fixture-settings.yaml")).environments.dev
  }

  assert {
    condition     = alltrue([for t in aws_sns_topic.this : length(jsondecode(t.policy).Statement) == 4])
    error_message = "Each topic policy must have exactly four statements: the account, CloudWatch alarms, EventBridge rules, and RDS events."
  }
  assert {
    condition = alltrue([for k, t in aws_sns_topic.this : alltrue([
      for s in jsondecode(t.policy).Statement : s.Effect == "Allow" && s.Resource == "arn:aws:sns:us-east-2:577881328002:claude-gateway-dev-${k}"
    ])])
    error_message = "Every statement must allow, on its own topic only."
  }
  assert {
    # Like the default topic policy, but delegated to IAM in this account.
    condition = alltrue([for t in aws_sns_topic.this : length([
      for s in jsondecode(t.policy).Statement : s
      if try(s.Principal.AWS, null) == "arn:aws:iam::577881328002:root" && try(s.Condition, null) == null &&
      toset(flatten([s.Action])) == toset(["sns:GetTopicAttributes", "sns:SetTopicAttributes", "sns:AddPermission", "sns:RemovePermission", "sns:DeleteTopic", "sns:Subscribe", "sns:ListSubscriptionsByTopic", "sns:Publish"])
    ]) == 1])
    error_message = "The account root, arn:aws:iam::577881328002:root, must have the default topic policy's actions, and no condition."
  }
  assert {
    condition = alltrue([for t in aws_sns_topic.this : alltrue([
      for service, source in {
        "cloudwatch.amazonaws.com" = "arn:aws:cloudwatch:us-east-2:577881328002:alarm:claude-gateway-dev-*"
        "events.amazonaws.com"     = "arn:aws:events:us-east-2:577881328002:rule/claude-gateway-dev-*"
        "events.rds.amazonaws.com" = "arn:aws:rds:us-east-2:577881328002:db:claude-gateway-dev"
        } : length([
          for s in jsondecode(t.policy).Statement : s
          if try(s.Principal.Service, null) == service && s.Action == "sns:Publish" &&
          s.Condition == { ArnLike = { "aws:SourceArn" = source }, StringEquals = { "aws:SourceAccount" = "577881328002" } }
      ]) == 1
    ])])
    error_message = "Each topic must let only sns:Publish from this environment's alarms (alarm:claude-gateway-dev-*), EventBridge rules (rule/claude-gateway-dev-*), and database (db:claude-gateway-dev), in this account."
  }
}

# Design, Observability: the alarms table. Production, with the Bedrock fallback on, has
# every alarm. Each alarm is reduced to strings, so a failure shows which one differs.
run "alarms" {
  command = plan

  assert {
    condition = { for k, a in aws_cloudwatch_metric_alarm.this : k => {
      metric     = "${a.namespace} ${a.metric_name} ${a.statistic}"
      dimensions = a.dimensions == null ? "{}" : jsonencode(a.dimensions)
      rule       = "${a.comparison_operator} ${a.threshold} over ${a.evaluation_periods} x ${a.period}s"
      missing    = a.treat_missing_data
      alarm_to   = join(",", sort(a.alarm_actions))
      ok_to      = a.ok_actions == null ? "" : join(",", sort(a.ok_actions))
      } } == {
      # Requirement 9.3: no healthy targets, and fewer than the minimum. No data means no
      # service, so it counts as breaching.
      no-healthy-targets = {
        metric     = "AWS/ApplicationELB HealthyHostCount Minimum"
        dimensions = jsonencode({ LoadBalancer = "app/claude-gateway-prod-alb/abc123", TargetGroup = "targetgroup/claude-gateway-prod-gateway/def456" })
        rule       = "LessThanThreshold 1 over 2 x 60s"
        missing    = "breaching"
        alarm_to   = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-critical"
        ok_to      = ""
      }
      below-minimum-healthy = {
        metric     = "AWS/ApplicationELB HealthyHostCount Minimum"
        dimensions = jsonencode({ LoadBalancer = "app/claude-gateway-prod-alb/abc123", TargetGroup = "targetgroup/claude-gateway-prod-gateway/def456" })
        rule       = "LessThanThreshold 2 over 5 x 60s"
        missing    = "breaching"
        alarm_to   = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-warning"
        ok_to      = ""
      }
      # Requirement 9.13, where gateway.min_tasks is 2 or more: a zone with no healthy task
      # for 15 minutes, before ELB removes the zone's load balancer node. A zone with no
      # registered target publishes no data, so missing data counts as breaching.
      no-healthy-task-az1 = {
        metric     = "AWS/ApplicationELB HealthyHostCount Minimum"
        dimensions = jsonencode({ AvailabilityZone = "us-east-2a", LoadBalancer = "app/claude-gateway-prod-alb/abc123", TargetGroup = "targetgroup/claude-gateway-prod-gateway/def456" })
        rule       = "LessThanThreshold 1 over 15 x 60s"
        missing    = "breaching"
        alarm_to   = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-warning"
        ok_to      = ""
      }
      no-healthy-task-az2 = {
        metric     = "AWS/ApplicationELB HealthyHostCount Minimum"
        dimensions = jsonencode({ AvailabilityZone = "us-east-2b", LoadBalancer = "app/claude-gateway-prod-alb/abc123", TargetGroup = "targetgroup/claude-gateway-prod-gateway/def456" })
        rule       = "LessThanThreshold 1 over 15 x 60s"
        missing    = "breaching"
        alarm_to   = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-warning"
        ok_to      = ""
      }
      # Requirement 9.3: elevated 5xx. Each is published only when it's above 0.
      alb-5xx = {
        metric     = "AWS/ApplicationELB HTTPCode_ELB_5XX_Count Sum"
        dimensions = jsonencode({ LoadBalancer = "app/claude-gateway-prod-alb/abc123" })
        rule       = "GreaterThanOrEqualToThreshold 10 over 1 x 300s"
        missing    = "notBreaching"
        alarm_to   = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-critical"
        ok_to      = ""
      }
      gateway-5xx = {
        metric     = "AWS/ApplicationELB HTTPCode_Target_5XX_Count Sum"
        dimensions = jsonencode({ LoadBalancer = "app/claude-gateway-prod-alb/abc123", TargetGroup = "targetgroup/claude-gateway-prod-gateway/def456" })
        rule       = "GreaterThanOrEqualToThreshold 20 over 1 x 300s"
        missing    = "notBreaching"
        alarm_to   = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-warning"
        ok_to      = ""
      }
      # Requirement 9.3: fewer running tasks than the minimum. At the maximum for 30
      # minutes means it's time to raise it; no data there isn't a reason to.
      tasks-below-minimum = {
        metric     = "ECS/ContainerInsights RunningTaskCount Minimum"
        dimensions = jsonencode({ ClusterName = "claude-gateway-prod", ServiceName = "claude-gateway-prod" })
        rule       = "LessThanThreshold 2 over 5 x 60s"
        missing    = "breaching"
        alarm_to   = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-warning"
        ok_to      = ""
      }
      at-scaling-maximum = {
        metric     = "ECS/ContainerInsights RunningTaskCount Minimum"
        dimensions = jsonencode({ ClusterName = "claude-gateway-prod", ServiceName = "claude-gateway-prod" })
        rule       = "GreaterThanOrEqualToThreshold 4 over 30 x 60s"
        missing    = "notBreaching"
        alarm_to   = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-warning"
        ok_to      = ""
      }
      # From the log group's metric filters. No matching log line means no data.
      upstream-request-limit = {
        metric     = "claude-gateway/prod UpstreamRequestLimitReached Sum"
        dimensions = "{}"
        rule       = "GreaterThanOrEqualToThreshold 1 over 1 x 300s"
        missing    = "notBreaching"
        alarm_to   = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-warning"
        ok_to      = ""
      }
      # Requirements 5.7 and 9.3.
      token-refresh-failing = {
        metric     = "claude-gateway/prod TokenRefreshFailed Sum"
        dimensions = "{}"
        rule       = "GreaterThanOrEqualToThreshold 2 over 1 x 900s"
        missing    = "notBreaching"
        alarm_to   = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-critical"
        ok_to      = ""
      }
      google-token-warning = {
        metric     = "claude-gateway/prod GoogleTokenExpiryWarning Sum"
        dimensions = "{}"
        rule       = "GreaterThanOrEqualToThreshold 1 over 1 x 900s"
        missing    = "notBreaching"
        alarm_to   = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-warning"
        ok_to      = ""
      }
      # Requirement 9.11: warns when Bedrock starts serving, and again when it stops.
      bedrock-fallback-used = {
        metric     = "claude-gateway/prod BedrockFallbackUsed Sum"
        dimensions = "{}"
        rule       = "GreaterThanOrEqualToThreshold 1 over 1 x 300s"
        missing    = "notBreaching"
        alarm_to   = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-warning"
        ok_to      = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-warning"
      }
      # Requirement 9.3: RDS CPU, free storage (5 GiB), connections (60% of db.t4g.small's
      # 180), and memory (10% of its 2 GiB).
      rds-cpu = {
        metric     = "AWS/RDS CPUUtilization Average"
        dimensions = jsonencode({ DBInstanceIdentifier = "claude-gateway-prod" })
        rule       = "GreaterThanThreshold 80 over 15 x 60s"
        missing    = "missing"
        alarm_to   = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-warning"
        ok_to      = ""
      }
      rds-storage = {
        metric     = "AWS/RDS FreeStorageSpace Minimum"
        dimensions = jsonencode({ DBInstanceIdentifier = "claude-gateway-prod" })
        rule       = "LessThanThreshold 5368709120 over 5 x 60s"
        missing    = "missing"
        alarm_to   = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-warning"
        ok_to      = ""
      }
      rds-connections = {
        metric     = "AWS/RDS DatabaseConnections Maximum"
        dimensions = jsonencode({ DBInstanceIdentifier = "claude-gateway-prod" })
        rule       = "GreaterThanThreshold 108 over 5 x 60s"
        missing    = "missing"
        alarm_to   = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-warning"
        ok_to      = ""
      }
      rds-memory = {
        metric     = "AWS/RDS FreeableMemory Minimum"
        dimensions = jsonencode({ DBInstanceIdentifier = "claude-gateway-prod" })
        rule       = "LessThanThreshold 214748364 over 15 x 60s"
        missing    = "missing"
        alarm_to   = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-warning"
        ok_to      = ""
      }
    }
    error_message = "The alarms must be exactly the design's Observability table, with Production's thresholds."
  }
  assert {
    # The topic policies admit alarms by this prefix.
    condition = alltrue([for k, a in aws_cloudwatch_metric_alarm.this : (
      a.alarm_name == "claude-gateway-prod-${k}" && a.tags.Name == a.alarm_name &&
      a.actions_enabled == true && length(a.alarm_description) > 0 &&
      length(coalesce(a.insufficient_data_actions, [])) == 0
    )])
    error_message = "Each alarm must be named claude-gateway-prod-<alarm>, Name-tagged, enabled, described, and send nothing on insufficient data."
  }
}

# Development's thresholds come from its own task counts and instance class
# (db.t4g.micro: 80 connections, 1 GiB), and it has no Bedrock alarm with the fallback off.
run "development_alarms" {
  command = plan

  variables {
    environment = "dev"
    settings    = yamldecode(file("tests/fixture-settings.yaml")).environments.dev
  }

  assert {
    condition = toset(keys(aws_cloudwatch_metric_alarm.this)) == toset([
      "no-healthy-targets", "below-minimum-healthy", "alb-5xx", "gateway-5xx", "tasks-below-minimum", "at-scaling-maximum",
      "upstream-request-limit", "token-refresh-failing", "google-token-warning", "rds-cpu", "rds-storage", "rds-connections", "rds-memory",
    ])
    error_message = "Development, with the Bedrock fallback off, must have every alarm but bedrock-fallback-used."
  }
  assert {
    condition = { for k in ["below-minimum-healthy", "tasks-below-minimum", "at-scaling-maximum", "rds-connections", "rds-memory"] : k => aws_cloudwatch_metric_alarm.this[k].threshold } == {
      below-minimum-healthy = 1
      tasks-below-minimum   = 1
      at-scaling-maximum    = 2
      rds-connections       = 48
      rds-memory            = 107374182
    }
    error_message = "Development's thresholds must follow its min_tasks (1), max_tasks (2), and db.t4g.micro (48 connections, 107374182 bytes)."
  }
  assert {
    condition = (
      aws_cloudwatch_metric_alarm.this["tasks-below-minimum"].dimensions == tomap({ ClusterName = "claude-gateway-dev", ServiceName = "claude-gateway-dev" }) &&
      aws_cloudwatch_metric_alarm.this["rds-cpu"].dimensions == tomap({ DBInstanceIdentifier = "claude-gateway-dev" }) &&
      aws_cloudwatch_metric_alarm.this["token-refresh-failing"].namespace == "claude-gateway/dev" &&
      aws_cloudwatch_metric_alarm.this["token-refresh-failing"].alarm_name == "claude-gateway-dev-token-refresh-failing"
    )
    error_message = "Development's alarms must watch its own service, database, and metric namespace, and carry its own prefix."
  }
}

# Requirement 9.11: the Bedrock alarm follows the setting, not the environment.
run "no_bedrock_alarm_while_the_fallback_is_off" {
  command = plan

  variables {
    settings = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.prod, { bedrock = { enabled = false, region = "us-east-2" } })
  }

  assert {
    condition     = !contains(keys(aws_cloudwatch_metric_alarm.this), "bedrock-fallback-used") && !contains(keys(aws_cloudwatch_log_metric_filter.this), "bedrock-fallback-used")
    error_message = "With bedrock.enabled false, there must be no Bedrock alarm and no Bedrock metric filter."
  }
}

# The log-based alarms' metric filters, on the whole log group: CloudWatch metric filters
# can't be limited to a log stream. The Bedrock pattern is a placeholder until task 15.3.
run "log_metric_filters" {
  command = plan

  assert {
    condition = { for k, f in aws_cloudwatch_log_metric_filter.this : k => {
      name      = f.name
      log_group = f.log_group_name
      pattern   = f.pattern
      metric    = "${f.metric_transformation[0].namespace} ${f.metric_transformation[0].name} ${f.metric_transformation[0].value}"
      } } == {
      upstream-request-limit = {
        name      = "claude-gateway-prod-upstream-request-limit"
        log_group = "/ecs/claude-gateway-prod"
        pattern   = "\"client requests are open\""
        metric    = "claude-gateway/prod UpstreamRequestLimitReached 1"
      }
      token-refresh-failing = {
        name      = "claude-gateway-prod-token-refresh-failing"
        log_group = "/ecs/claude-gateway-prod"
        pattern   = "\"TOKEN_REFRESH_FAILED\""
        metric    = "claude-gateway/prod TokenRefreshFailed 1"
      }
      google-token-warning = {
        name      = "claude-gateway-prod-google-token-warning"
        log_group = "/ecs/claude-gateway-prod"
        pattern   = "\"Google issued an access token that expires in\""
        metric    = "claude-gateway/prod GoogleTokenExpiryWarning 1"
      }
      bedrock-fallback-used = {
        name      = "claude-gateway-prod-bedrock-fallback-used"
        log_group = "/ecs/claude-gateway-prod"
        pattern   = "{ $.upstream = \"bedrock-fallback\" }"
        metric    = "claude-gateway/prod BedrockFallbackUsed 1"
      }
    }
    error_message = "Each log-based alarm must have a metric filter on /ecs/claude-gateway-prod with the design's pattern, counting 1 per match into its alarm's metric."
  }
}

# Requirement 9.4: RDS events for the environment's instance. A failure is critical; the
# rest, including failover and low storage, are warnings.
run "rds_event_subscriptions" {
  command = plan

  assert {
    condition = { for k, s in aws_db_event_subscription.this : k => {
      name       = s.name
      topic      = s.sns_topic
      source     = "${s.source_type} ${join(",", sort(s.source_ids))}"
      categories = toset(s.event_categories)
      enabled    = s.enabled
      tag        = s.tags.Name
      } } == {
      db-failure = {
        name       = "claude-gateway-prod-db-failure"
        topic      = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-critical"
        source     = "db-instance claude-gateway-prod"
        categories = toset(["failure"])
        enabled    = true
        tag        = "claude-gateway-prod-db-failure"
      }
      db-events = {
        name       = "claude-gateway-prod-db-events"
        topic      = "arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-warning"
        source     = "db-instance claude-gateway-prod"
        categories = toset(["failover", "low storage", "maintenance", "notification"])
        enabled    = true
        tag        = "claude-gateway-prod-db-events"
      }
    }
    error_message = "The database's failure events must go to the critical topic, and its failover, low storage, maintenance, and notification events to the warning topic."
  }
}

# Requirements 9.4, 2.6, and 8.12: the EventBridge rules, each with its topic as the only
# target. Patterns are compared decoded, so formatting doesn't matter.
run "event_rules" {
  command = plan

  assert {
    condition = { for k, r in aws_cloudwatch_event_rule.this : k => {
      name    = r.name
      pattern = jsondecode(r.event_pattern)
      state   = r.state
      tag     = r.tags.Name
      } } == {
      # A deployment the circuit breaker rolled back.
      deployment-failed = {
        name = "claude-gateway-prod-deployment-failed"
        pattern = {
          source        = ["aws.ecs"]
          "detail-type" = ["ECS Deployment State Change"]
          resources     = ["arn:aws:ecs:us-east-2:577881328002:service/claude-gateway-prod/claude-gateway-prod"]
          detail        = { eventName = ["SERVICE_DEPLOYMENT_FAILED"] }
        }
        state = "ENABLED"
        tag   = "claude-gateway-prod-deployment-failed"
      }
      # Design, Certificate: a renewal means every developer sees the trust prompt again.
      certificate = {
        name = "claude-gateway-prod-certificate"
        pattern = {
          source        = ["aws.acm"]
          "detail-type" = ["ACM Certificate Available", "ACM Certificate Approaching Expiration", "ACM Certificate Renewal Action Required"]
          resources     = ["arn:aws:acm:us-east-2:577881328002:certificate/cert-mock"]
        }
        state = "ENABLED"
        tag   = "claude-gateway-prod-certificate"
      }
      # Design, Container images: active Critical and High findings on either repository.
      inspector-findings = {
        name = "claude-gateway-prod-inspector-findings"
        pattern = {
          source        = ["aws.inspector2"]
          "detail-type" = ["Inspector2 Finding"]
          detail = {
            severity  = ["CRITICAL", "HIGH"]
            status    = ["ACTIVE"]
            resources = { details = { awsEcrContainerImage = { repositoryName = [{ prefix = "claude-gateway" }] } } }
          }
        }
        state = "ENABLED"
        tag   = "claude-gateway-prod-inspector-findings"
      }
    }
    error_message = "The event rules must match failed deployments of claude-gateway-prod, its certificate's renewal and expiry events, and active Critical and High Inspector findings on claude-gateway* repositories."
  }
  assert {
    condition = { for k, t in aws_cloudwatch_event_target.this : k => "${t.rule} -> ${t.arn}" } == {
      deployment-failed  = "claude-gateway-prod-deployment-failed -> arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-critical"
      certificate        = "claude-gateway-prod-certificate -> arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-warning"
      inspector-findings = "claude-gateway-prod-inspector-findings -> arn:aws:sns:us-east-2:577881328002:claude-gateway-prod-warning"
    }
    error_message = "Failed deployments must go to the critical topic, and certificate events and Inspector findings to the warning topic, one target each."
  }
}

# Requirement 8.12, design: only where alerts.inspector_findings is true (Production).
run "no_inspector_rule_when_its_setting_is_off" {
  command = plan

  variables {
    settings = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.prod, {
      alerts = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.prod.alerts, { inspector_findings = false })
    })
  }

  assert {
    condition     = toset(keys(aws_cloudwatch_event_rule.this)) == toset(["deployment-failed", "certificate"]) && toset(keys(aws_cloudwatch_event_target.this)) == toset(["deployment-failed", "certificate"])
    error_message = "With alerts.inspector_findings false, there must be no Inspector findings rule or target."
  }
}