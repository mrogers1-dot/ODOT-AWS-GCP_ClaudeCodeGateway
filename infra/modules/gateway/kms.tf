# The environment's KMS key (design: D7). It encrypts the environment's log groups,
# database, secrets, and alert topics. RDS and Secrets Manager use it through grants they
# create, so the policy doesn't name them. With use_customer_managed_key: false there's no
# key, and those resources use AWS-managed keys.

resource "aws_kms_key" "this" {
  count = local.use_customer_managed_key ? 1 : 0

  description         = "${local.name}: logs, database, secrets, and alert topics"
  enable_key_rotation = true
  tags                = { Name = local.name }

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # Lets IAM policies in the account grant use of the key.
        Sid       = "AccountAdministers"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${local.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        # Only for this environment's log groups: the gateway's and the database's.
        Sid       = "CloudWatchLogsForThisEnvironment"
        Effect    = "Allow"
        Principal = { Service = "logs.${local.region}.amazonaws.com" }
        Action    = ["kms:Encrypt*", "kms:Decrypt*", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:Describe*"]
        Resource  = "*"
        Condition = {
          ArnLike = {
            "kms:EncryptionContext:aws:logs:arn" = [
              "arn:aws:logs:${local.region}:${local.account_id}:log-group:${local.log_group_name}",
              "arn:aws:logs:${local.region}:${local.account_id}:log-group:/aws/rds/instance/${local.db_identifier}/*",
            ]
          }
        }
      },
      {
        # Alarms, EventBridge rules, and RDS event subscriptions publish to the encrypted
        # alert topics. Each service needs its own principal here, or SNS drops its
        # messages (SNS docs: "Enable compatibility between event sources from AWS
        # services and encrypted topics").
        Sid       = "AlarmsAndEventsPublishToTopics"
        Effect    = "Allow"
        Principal = { Service = ["cloudwatch.amazonaws.com", "events.amazonaws.com", "events.rds.amazonaws.com"] }
        Action    = ["kms:GenerateDataKey*", "kms:Decrypt"]
        Resource  = "*"
      },
    ]
  })
}

# The key for the resources that use it, or null for their AWS-managed key.
locals {
  kms_key_arn = local.use_customer_managed_key ? aws_kms_key.this[0].arn : null
}

resource "aws_kms_alias" "this" {
  count = local.use_customer_managed_key ? 1 : 0

  name          = "alias/${local.name}"
  target_key_id = aws_kms_key.this[0].key_id
}
