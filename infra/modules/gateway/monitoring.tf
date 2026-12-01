# The environment's logs, alert topics, alarms, and event notifications (design:
# Observability).

# The gateway's and the token refresher's logs (Requirement 9.1), encrypted with the
# environment's key (Requirement 8.7).
resource "aws_cloudwatch_log_group" "gateway" {
  name              = local.log_group_name
  retention_in_days = local.log_retention_days
  kms_key_id        = local.kms_key_arn

  tags = { Name = local.log_group_name }
}

# The alert topics (Requirement 9.4): critical for service-down conditions, warning for
# degraded ones and notices. Encrypted with the environment's key, or not at all with
# AWS-managed keys, because alarms and EventBridge can't publish to a topic under SNS's
# AWS-managed key (design: D7).
resource "aws_sns_topic" "this" {
  for_each = local.alert_emails

  name              = "${local.name}-${each.key}"
  kms_master_key_id = local.kms_key_arn

  # Part of the topic, so publishing works from the moment it exists. It replaces SNS's
  # default policy, which lets no AWS service publish.
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [{
        # The default policy's actions, delegated to IAM policies in the account.
        Sid       = "AccountManages"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${local.account_id}:root" }
        Action    = ["sns:GetTopicAttributes", "sns:SetTopicAttributes", "sns:AddPermission", "sns:RemovePermission", "sns:DeleteTopic", "sns:Subscribe", "sns:ListSubscriptionsByTopic", "sns:Publish"]
        Resource  = local.topic_arns[each.key]
      }],
      [for sid, p in local.topic_publishers : {
        Sid       = sid
        Effect    = "Allow"
        Principal = { Service = p.service }
        Action    = "sns:Publish"
        Resource  = local.topic_arns[each.key]
        Condition = {
          ArnLike      = { "aws:SourceArn" = p.source }
          StringEquals = { "aws:SourceAccount" = local.account_id }
        }
      }],
    )
  })

  tags = { Name = "${local.name}-${each.key}" }
}

locals {
  # Built from the names, because a topic's policy can't refer to the topic itself. Alarms,
  # rules, and their targets name the topics by their resources.
  topic_arns = { for k in keys(local.alert_emails) : k => "arn:aws:sns:${local.region}:${local.account_id}:${local.name}-${k}" }

  # The only services that may publish, each only from this environment's own sources: its
  # alarms and EventBridge rules, by name prefix, and its database. Names, not resources,
  # because the alarms and rules name the topics.
  topic_publishers = {
    EnvironmentAlarmsPublish = {
      service = "cloudwatch.amazonaws.com"
      source  = "arn:aws:cloudwatch:${local.region}:${local.account_id}:alarm:${local.name}-*"
    }
    EnvironmentRulesPublish = {
      service = "events.amazonaws.com"
      source  = "arn:aws:events:${local.region}:${local.account_id}:rule/${local.name}-*"
    }
    EnvironmentDatabasePublishes = {
      service = "events.rds.amazonaws.com"
      source  = "arn:aws:rds:${local.region}:${local.account_id}:db:${local.db_identifier}"
    }
  }
}

# One email subscription per address in the settings. AWS emails each new address a link,
# and alerts reach it only once it's clicked.
resource "aws_sns_topic_subscription" "email" {
  for_each = { for pair in flatten([
    for topic, emails in local.alert_emails : [for email in emails : { topic = topic, email = email }]
  ]) : "${pair.topic} ${pair.email}" => pair }

  topic_arn = aws_sns_topic.this[each.value.topic].arn
  protocol  = "email"
  endpoint  = each.value.email
}
