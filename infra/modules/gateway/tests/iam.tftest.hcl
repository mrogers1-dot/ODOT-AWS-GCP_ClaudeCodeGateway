# Tests for the environment's task execution role and task role (task 10.8, design: IAM).
# Mock AWS and random providers, no AWS calls. Statements are found by what they grant,
# not by Sid.

mock_provider "aws" {
  override_during = plan

  mock_resource "aws_kms_key" {
    defaults = { key_id = "key-mock", arn = "arn:aws:kms:us-east-2:577881328002:key/key-mock" }
  }
  mock_resource "aws_cloudwatch_log_group" {
    defaults = { arn = "arn:aws:logs:us-east-2:577881328002:log-group:/ecs/claude-gateway-prod" }
  }
}

mock_provider "random" {}

# AWS computes these. A fixed value for each, so the tests can check the policy names
# exactly these three.
override_resource {
  target          = aws_secretsmanager_secret.this["jwt-secret"]
  override_during = plan
  values          = { arn = "arn:aws:secretsmanager:us-east-2:577881328002:secret:claude-gateway-prod/jwt-secret-AAAAAA" }
}
override_resource {
  target          = aws_secretsmanager_secret.this["oidc-client-secret"]
  override_during = plan
  values          = { arn = "arn:aws:secretsmanager:us-east-2:577881328002:secret:claude-gateway-prod/oidc-client-secret-BBBBBB" }
}
override_resource {
  target          = aws_secretsmanager_secret.this["db-password"]
  override_during = plan
  values          = { arn = "arn:aws:secretsmanager:us-east-2:577881328002:secret:claude-gateway-prod/db-password-CCCCCC" }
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

run "execution_role" {
  command = plan

  assert {
    condition     = aws_iam_role.execution.name == "claude-gateway-prod-exec" && aws_iam_role.execution.tags.Name == "claude-gateway-prod-exec"
    error_message = "The execution role must be named, and Name-tagged, claude-gateway-prod-exec."
  }
  assert {
    # Design, IAM: only ECS tasks in this account.
    condition = jsondecode(aws_iam_role.execution.assume_role_policy).Statement == [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = "577881328002" } }
    }]
    error_message = "Only ecs-tasks.amazonaws.com in account 577881328002 may assume the execution role."
  }
}

# Design, IAM, and Requirement 8.2: image pulls, the environment's log group, and its
# secrets, nothing more.
run "execution_role_policy" {
  command = plan

  assert {
    condition     = aws_iam_role_policy.execution.role == "claude-gateway-prod-exec"
    error_message = "The execution role's policy must be on claude-gateway-prod-exec."
  }
  assert {
    condition = (
      length(jsondecode(aws_iam_role_policy.execution.policy).Statement) == 5 &&
      alltrue([for s in jsondecode(aws_iam_role_policy.execution.policy).Statement : s.Effect == "Allow"])
    )
    error_message = "The execution role's policy must have exactly five Allow statements: the ECR token, image pulls, log writes, secret reads, and the key through Secrets Manager."
  }
  assert {
    # GetAuthorizationToken can't be limited to a repository.
    condition = length([
      for s in jsondecode(aws_iam_role_policy.execution.policy).Statement : s
      if flatten([s.Action]) == ["ecr:GetAuthorizationToken"] && s.Resource == "*" && try(s.Condition, null) == null
    ]) == 1
    error_message = "ecr:GetAuthorizationToken must be allowed on *, alone in its statement."
  }
  assert {
    condition = length([
      for s in jsondecode(aws_iam_role_policy.execution.policy).Statement : s
      if toset(flatten([s.Action])) == toset(["ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer"]) &&
      toset(flatten([s.Resource])) == toset([
        "arn:aws:ecr:us-east-2:577881328002:repository/claude-gateway",
        "arn:aws:ecr:us-east-2:577881328002:repository/claude-gateway-token-refresher",
      ]) && try(s.Condition, null) == null
    ]) == 1
    error_message = "Image pulls (ecr:BatchGetImage, ecr:GetDownloadUrlForLayer) must be allowed on exactly the two shared repositories."
  }
  assert {
    condition = length([
      for s in jsondecode(aws_iam_role_policy.execution.policy).Statement : s
      if toset(flatten([s.Action])) == toset(["logs:CreateLogStream", "logs:PutLogEvents"]) &&
      toset(flatten([s.Resource])) == toset([
        "arn:aws:logs:us-east-2:577881328002:log-group:/ecs/claude-gateway-prod",
        "arn:aws:logs:us-east-2:577881328002:log-group:/ecs/claude-gateway-prod:*",
      ]) && try(s.Condition, null) == null
    ]) == 1
    error_message = "Log writes (logs:CreateLogStream, logs:PutLogEvents) must be allowed on the environment's log group and its streams only."
  }
  assert {
    condition = length([
      for s in jsondecode(aws_iam_role_policy.execution.policy).Statement : s
      if flatten([s.Action]) == ["secretsmanager:GetSecretValue"] &&
      toset(flatten([s.Resource])) == toset([
        "arn:aws:secretsmanager:us-east-2:577881328002:secret:claude-gateway-prod/jwt-secret-AAAAAA",
        "arn:aws:secretsmanager:us-east-2:577881328002:secret:claude-gateway-prod/oidc-client-secret-BBBBBB",
        "arn:aws:secretsmanager:us-east-2:577881328002:secret:claude-gateway-prod/db-password-CCCCCC",
      ]) && try(s.Condition, null) == null
    ]) == 1
    error_message = "secretsmanager:GetSecretValue must be allowed on exactly the environment's three secrets."
  }
  assert {
    condition = length([
      for s in jsondecode(aws_iam_role_policy.execution.policy).Statement : s
      if flatten([s.Action]) == ["kms:Decrypt"] &&
      flatten([s.Resource]) == ["arn:aws:kms:us-east-2:577881328002:key/key-mock"] &&
      try(s.Condition, null) == { StringEquals = { "kms:ViaService" = "secretsmanager.us-east-2.amazonaws.com" } }
    ]) == 1
    error_message = "kms:Decrypt must be allowed on the environment's key only, and only through Secrets Manager in us-east-2."
  }
}

# Design, D7: with AWS-managed keys, Secrets Manager's own key needs no permission here.
run "execution_role_policy_with_aws_managed_keys" {
  command = plan

  variables {
    settings = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.prod, { use_customer_managed_key = false })
  }

  assert {
    condition = (
      length(jsondecode(aws_iam_role_policy.execution.policy).Statement) == 4 &&
      length([for s in jsondecode(aws_iam_role_policy.execution.policy).Statement : s if anytrue([for a in flatten([s.Action]) : startswith(a, "kms:")])]) == 0
    )
    error_message = "With use_customer_managed_key: false, the execution role's policy must have no KMS statement."
  }
}

run "task_role" {
  command = plan

  assert {
    # A fixed name: each environment's Google provider trusts this ARN.
    condition     = aws_iam_role.task.name == "claude-gateway-prod-task" && aws_iam_role.task.tags.Name == "claude-gateway-prod-task"
    error_message = "The task role must be named, and Name-tagged, claude-gateway-prod-task."
  }
  assert {
    # Design, IAM: the execution role's trust plus aws:SourceArn.
    condition = jsondecode(aws_iam_role.task.assume_role_policy).Statement == [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = {
        StringEquals = { "aws:SourceAccount" = "577881328002" }
        ArnLike      = { "aws:SourceArn" = "arn:aws:ecs:us-east-2:577881328002:*" }
      }
    }]
    error_message = "Only ECS tasks in account 577881328002, from ECS in us-east-2, may assume the task role."
  }
}

# Requirement 8.3: AWS tokens for this environment's Google provider only, RS256, at most
# an hour.
run "task_role_token_policy" {
  command = plan

  assert {
    condition     = aws_iam_role_policy.task.role == "claude-gateway-prod-task"
    error_message = "The token policy must be on claude-gateway-prod-task."
  }
  assert {
    condition = (
      length(jsondecode(aws_iam_role_policy.task.policy).Statement) == 1 &&
      jsondecode(aws_iam_role_policy.task.policy).Statement[0].Effect == "Allow" &&
      jsondecode(aws_iam_role_policy.task.policy).Statement[0].Action == "sts:GetWebIdentityToken" &&
      jsondecode(aws_iam_role_policy.task.policy).Statement[0].Resource == "*"
    )
    error_message = "The token policy must allow sts:GetWebIdentityToken, and nothing else."
  }
  assert {
    condition = jsondecode(aws_iam_role_policy.task.policy).Statement[0].Condition == {
      "ForAllValues:StringEquals" = { "sts:IdentityTokenAudience" = "https://iam.googleapis.com/projects/100000000001/locations/global/workloadIdentityPools/aws-dot-web-internal/providers/claude-gateway-prod" }
      "Null"                      = { "sts:IdentityTokenAudience" = "false" }
      "NumericLessThanEquals"     = { "sts:DurationSeconds" = 3600 }
      "StringEquals"              = { "sts:SigningAlgorithm" = "RS256" }
    }
    error_message = "The token policy must require Production's Google audience, RS256, and at most 3600 seconds (design: IAM)."
  }
}

# Requirements 8.4 and 13.7: Development's role asks for Development's audience only.
# Requirement 5.15: with bedrock.enabled false, no Bedrock permission at all.
run "development_task_role" {
  command = plan

  variables {
    environment = "dev"
    settings    = yamldecode(file("tests/fixture-settings.yaml")).environments.dev
  }

  assert {
    condition     = aws_iam_role.execution.name == "claude-gateway-dev-exec" && aws_iam_role.task.name == "claude-gateway-dev-task" && aws_iam_role_policy.task.role == "claude-gateway-dev-task"
    error_message = "Development's roles must be claude-gateway-dev-exec and claude-gateway-dev-task."
  }
  assert {
    condition     = jsondecode(aws_iam_role_policy.task.policy).Statement[0].Condition["ForAllValues:StringEquals"]["sts:IdentityTokenAudience"] == "https://iam.googleapis.com/projects/100000000001/locations/global/workloadIdentityPools/aws-dot-web-internal/providers/claude-gateway-dev"
    error_message = "Development's token policy must name Development's Google provider only."
  }
  assert {
    # The development fixture has bedrock.enabled: false.
    condition = (
      length(aws_iam_role_policy.bedrock) == 0 &&
      length([for s in jsondecode(aws_iam_role_policy.task.policy).Statement : s if anytrue([for a in flatten([s.Action]) : startswith(a, "bedrock:")])]) == 0
    )
    error_message = "With bedrock.enabled: false, the task role must have no Bedrock permission (Requirement 5.15)."
  }
}

# Requirement 5.14 and design, IAM: invoke and count tokens with Claude, through US
# inference profiles only. The production fixture has bedrock.enabled: true.
run "bedrock_fallback" {
  command = plan

  assert {
    condition     = length(aws_iam_role_policy.bedrock) == 1 && aws_iam_role_policy.bedrock[0].role == "claude-gateway-prod-task"
    error_message = "With bedrock.enabled: true, the task role must have the Bedrock fallback policy."
  }
  assert {
    condition = toset([for s in jsondecode(aws_iam_role_policy.bedrock[0].policy).Statement : {
      Effect   = s.Effect
      Action   = toset(flatten([s.Action]))
      Resource = toset(flatten([s.Resource]))
      }]) == toset([
      {
        Effect = "Allow"
        Action = toset(["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"])
        Resource = toset([
          "arn:aws:bedrock:us-east-2:577881328002:inference-profile/us.anthropic.*",
          "arn:aws:bedrock:us-*::foundation-model/anthropic.*",
        ])
      },
      {
        Effect   = "Allow"
        Action   = toset(["bedrock:CountTokens"])
        Resource = toset(["arn:aws:bedrock:us-*::foundation-model/anthropic.*"])
      },
    ])
    error_message = "The Bedrock policy must be exactly the design's two statements: invoke through us.anthropic.* profiles in us-east-2 and US Claude models, and count tokens with US Claude models."
  }
  assert {
    condition     = alltrue([for s in jsondecode(aws_iam_role_policy.bedrock[0].policy).Statement : try(s.Condition, null) == null])
    error_message = "The Bedrock statements have no conditions."
  }
}

# The gateway calls Bedrock in bedrock.region, so the profiles it may use are there.
run "bedrock_fallback_follows_its_region" {
  command = plan

  variables {
    settings = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.prod, { bedrock = { enabled = true, region = "us-west-2" } })
  }

  assert {
    condition = contains(
      flatten([for s in jsondecode(aws_iam_role_policy.bedrock[0].policy).Statement : flatten([s.Resource])]),
      "arn:aws:bedrock:us-west-2:577881328002:inference-profile/us.anthropic.*"
    )
    error_message = "With bedrock.region: us-west-2, the task role may use the us.anthropic.* profiles in us-west-2."
  }
}
