# The environment's task execution role, which ECS uses to start its tasks, and its task
# role, which the containers use (design: IAM). Each names only this environment's
# resources (Requirements 8.4 and 13.7). Each policy is inline, so it belongs to its one
# role, and written with jsonencode() so the tests can read it (task 10.2).

resource "aws_iam_role" "execution" {
  name = "${local.name}-exec"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.account_id } }
    }]
  })

  tags = { Name = "${local.name}-exec" }
}

# Requirement 8.2: what ECS needs to start the environment's tasks, and nothing of the
# other environment's (Requirements 8.4 and 13.7).
resource "aws_iam_role_policy" "execution" {
  name = "start-tasks"
  role = aws_iam_role.execution.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      {
        # Design, IAM: ECR's sign-in token can't be limited to a repository.
        Sid      = "EcrToken"
        Effect   = "Allow"
        Action   = "ecr:GetAuthorizationToken"
        Resource = "*"
      },
      {
        # Design, IAM: image pulls from the two shared repositories only.
        Sid      = "PullImages"
        Effect   = "Allow"
        Action   = ["ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer"]
        Resource = [for r in values(local.repositories) : "arn:aws:ecr:${local.region}:${local.account_id}:repository/${r}"]
      },
      {
        # Design, IAM: the environment's log group, and its streams.
        Sid      = "WriteLogs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = [aws_cloudwatch_log_group.gateway.arn, "${aws_cloudwatch_log_group.gateway.arn}:*"]
      },
      {
        # Design, IAM: the environment's three secrets, which the task definition injects.
        Sid      = "ReadSecrets"
        Effect   = "Allow"
        Action   = "secretsmanager:GetSecretValue"
        Resource = [for s in aws_secretsmanager_secret.this : s.arn]
      },
      ],
      # Design, IAM: the environment's key, only for Secrets Manager to decrypt its
      # secrets. AWS-managed keys need no statement.
      local.use_customer_managed_key ? [{
        Sid       = "DecryptSecrets"
        Effect    = "Allow"
        Action    = "kms:Decrypt"
        Resource  = local.kms_key_arn
        Condition = { StringEquals = { "kms:ViaService" = "secretsmanager.${local.region}.amazonaws.com" } }
      }] : [],
    )
  })
}

# A fixed name, because each environment's Google provider trusts this role's ARN.
resource "aws_iam_role" "task" {
  name = "${local.name}-task"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
      # Design, IAM: the execution role's trust, plus aws:SourceArn.
      Condition = {
        StringEquals = { "aws:SourceAccount" = local.account_id }
        ArnLike      = { "aws:SourceArn" = "arn:aws:ecs:${local.region}:${local.account_id}:*" }
      }
    }]
  })

  tags = { Name = "${local.name}-task" }

  lifecycle {
    precondition {
      condition     = length(local.task_role_missing) == 0
      error_message = "The task role's Google audience needs these settings, which are still null in config/settings.yaml: ${join(", ", local.task_role_missing)}. The comment next to each names the open question that decides it."
    }
  }
}

# Requirement 8.3: AWS tokens only for this environment's Google provider, signed RS256,
# lasting at most an hour (design: IAM). Google accepts only RS256 or ES256, and AWS offers
# RS256 or ES384.
resource "aws_iam_role_policy" "task" {
  name = "google-token"
  role = aws_iam_role.task.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "GoogleToken"
      Effect   = "Allow"
      Action   = "sts:GetWebIdentityToken"
      Resource = "*"
      Condition = {
        # Every audience requested must be this one, and one must be requested.
        "ForAllValues:StringEquals" = { "sts:IdentityTokenAudience" = local.google_audience }
        "Null"                      = { "sts:IdentityTokenAudience" = "false" }
        "NumericLessThanEquals"     = { "sts:DurationSeconds" = 3600 }
        "StringEquals"              = { "sts:SigningAlgorithm" = "RS256" }
      }
    }]
  })
}

# Requirements 5.14 and 5.15: the Bedrock fallback's permissions, only while it's on. The
# gateway signs Bedrock requests with this role (design: D11).
resource "aws_iam_role_policy" "bedrock" {
  count = local.bedrock.enabled ? 1 : 0

  name = "bedrock-fallback"
  role = aws_iam_role.task.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # Design, IAM: Claude through the US cross-region inference profiles, in the region
        # the gateway calls, and the US models those profiles route to.
        Sid    = "InvokeClaudeInTheUs"
        Effect = "Allow"
        Action = ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"]
        Resource = [
          "arn:aws:bedrock:${local.bedrock.region}:${local.account_id}:inference-profile/us.anthropic.*",
          "arn:aws:bedrock:us-*::foundation-model/anthropic.*",
        ]
      },
      {
        # Design, IAM: the free CountTokens call, for the input of an abandoned request.
        Sid      = "CountClaudeTokens"
        Effect   = "Allow"
        Action   = "bedrock:CountTokens"
        Resource = "arn:aws:bedrock:us-*::foundation-model/anthropic.*"
      },
    ]
  })
}
