# Tests for the environment's KMS key (task 10.2, design: D7 and IAM). Mock AWS provider,
# no AWS calls.

# The key's ID is computed by AWS, so the mock gives it a fixed one the tests can compare.
mock_provider "aws" {
  override_during = plan

  mock_resource "aws_kms_key" {
    defaults = { key_id = "key-mock", arn = "arn:aws:kms:us-east-2:577881328002:key/key-mock" }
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

run "alias_and_rotation" {
  command = plan

  assert {
    condition     = aws_kms_alias.this[0].name == "alias/claude-gateway-prod"
    error_message = "The key's alias must be alias/claude-gateway-prod (design: D7)."
  }
  assert {
    condition     = aws_kms_alias.this[0].target_key_id == aws_kms_key.this[0].key_id
    error_message = "The alias must point at the environment's key."
  }
  assert {
    condition     = aws_kms_key.this[0].enable_key_rotation == true
    error_message = "The key must rotate automatically (design: D7)."
  }
  assert {
    condition     = try(aws_kms_key.this[0].tags.Name, null) == "claude-gateway-prod"
    error_message = "The key's Name tag must be claude-gateway-prod (design: Tags)."
  }
}

# Design, D7: a module variable switches an environment back to AWS-managed keys.
run "no_key_with_aws_managed_keys" {
  command = plan

  variables {
    settings = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.prod, { use_customer_managed_key = false })
  }

  assert {
    condition     = length(aws_kms_key.this) == 0 && length(aws_kms_alias.this) == 0
    error_message = "With use_customer_managed_key: false, the environment must have no KMS key and no alias."
  }
}

# Design, IAM: "KMS key policy". Statements are found by what they grant, not by Sid.
run "key_policy" {
  command = plan

  variables {
    # So the test can tell the environment's log groups from another environment's.
    environment = "dev"
    settings    = yamldecode(file("tests/fixture-settings.yaml")).environments.dev
  }

  assert {
    condition     = length(jsondecode(aws_kms_key.this[0].policy).Statement) == 3
    error_message = "The key policy must have exactly three statements: the account root, CloudWatch Logs, and the services that publish to the alert topics."
  }
  assert {
    condition     = alltrue([for s in jsondecode(aws_kms_key.this[0].policy).Statement : s.Effect == "Allow" && s.Resource == "*"])
    error_message = "Every statement must allow, on the key itself (Resource \"*\")."
  }
  assert {
    # The root statement lets IAM policies in the account grant use of the key.
    condition = length([
      for s in jsondecode(aws_kms_key.this[0].policy).Statement : s
      if try(s.Principal.AWS, null) == "arn:aws:iam::577881328002:root" && s.Action == "kms:*" && try(s.Condition, null) == null
    ]) == 1
    error_message = "The account root, arn:aws:iam::577881328002:root, must administer the key with kms:* and no condition."
  }
  assert {
    condition = length([
      for s in jsondecode(aws_kms_key.this[0].policy).Statement : s
      if try(s.Principal.Service, null) == "logs.us-east-2.amazonaws.com" &&
      toset(s.Action) == toset(["kms:Encrypt*", "kms:Decrypt*", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:Describe*"]) &&
      keys(s.Condition) == ["ArnLike"] && keys(s.Condition.ArnLike) == ["kms:EncryptionContext:aws:logs:arn"] &&
      toset(s.Condition.ArnLike["kms:EncryptionContext:aws:logs:arn"]) == toset([
        "arn:aws:logs:us-east-2:577881328002:log-group:/ecs/claude-gateway-dev",
        "arn:aws:logs:us-east-2:577881328002:log-group:/aws/rds/instance/claude-gateway-dev/*",
      ])
    ]) == 1
    error_message = "CloudWatch Logs in us-east-2 may use the key only for this environment's log groups, /ecs/claude-gateway-dev and /aws/rds/instance/claude-gateway-dev/*, through the encryption context."
  }
  assert {
    # The SNS docs' service principals for encrypted topics: CloudWatch alarms, EventBridge
    # rules, and RDS event subscriptions. Without its own, RDS's notifications are dropped.
    condition = length([
      for s in jsondecode(aws_kms_key.this[0].policy).Statement : s
      if toset(try(s.Principal.Service, [])) == toset(["cloudwatch.amazonaws.com", "events.amazonaws.com", "events.rds.amazonaws.com"]) &&
      toset(s.Action) == toset(["kms:GenerateDataKey*", "kms:Decrypt"]) && try(s.Condition, null) == null
    ]) == 1
    error_message = "CloudWatch alarms, EventBridge, and RDS events must have kms:GenerateDataKey* and kms:Decrypt, so they can publish to the encrypted alert topics."
  }
}
