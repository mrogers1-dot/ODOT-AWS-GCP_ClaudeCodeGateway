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
