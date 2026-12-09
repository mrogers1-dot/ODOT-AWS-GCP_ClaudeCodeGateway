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

# Design, Observability: the alarms table, one definition per alarm. Thresholds that depend
# on the environment come from its task counts and instance class (rds.tf). A definition
# with a pattern counts matching lines in the log group into its own metric. Metric
# filters can't be limited to a log stream, so each pattern is one only its container
# logs.
locals {
  # The log-based alarms' metrics, one namespace per environment.
  log_metric_namespace = "${var.project.name}/${var.environment}"

  load_balancer_dimensions = { LoadBalancer = aws_lb.this.arn_suffix }
  target_group_dimensions  = { LoadBalancer = aws_lb.this.arn_suffix, TargetGroup = aws_lb_target_group.gateway.arn_suffix }
  service_dimensions       = { ClusterName = aws_ecs_cluster.this.name, ServiceName = aws_ecs_service.this.name }
  database_dimensions      = { DBInstanceIdentifier = aws_db_instance.this.identifier }

  # What a definition doesn't say: no dimensions, no metric filter, and no notice when it
  # returns to OK.
  alarm_defaults = { dimensions = null, pattern = null, notify_ok = false }

  alarms = { for k, a in merge(
    {
      # Requirement 9.3. No data from the load balancer or Container Insights means no
      # service, so it counts as breaching.
      no-healthy-targets = {
        description = "No gateway task is passing the load balancer's health check, so developers can't reach the gateway."
        topic       = "critical"
        namespace   = "AWS/ApplicationELB"
        metric      = "HealthyHostCount"
        dimensions  = local.target_group_dimensions
        statistic   = "Minimum"
        comparison  = "LessThanThreshold"
        threshold   = 1
        period      = 60
        periods     = 2
        missing     = "breaching"
      }
      below-minimum-healthy = {
        description = "Fewer gateway tasks are healthy than gateway.min_tasks (${local.min_tasks}) for 5 minutes."
        topic       = "warning"
        namespace   = "AWS/ApplicationELB"
        metric      = "HealthyHostCount"
        dimensions  = local.target_group_dimensions
        statistic   = "Minimum"
        comparison  = "LessThanThreshold"
        threshold   = local.min_tasks
        period      = 60
        periods     = 5
        missing     = "breaching"
      }
      # Requirement 9.3. Each is published only when it's above 0.
      alb-5xx = {
        description = "The load balancer itself answered 5xx 10 or more times in 5 minutes, usually because no task could take the request."
        topic       = "critical"
        namespace   = "AWS/ApplicationELB"
        metric      = "HTTPCode_ELB_5XX_Count"
        dimensions  = local.load_balancer_dimensions
        statistic   = "Sum"
        comparison  = "GreaterThanOrEqualToThreshold"
        threshold   = 10
        period      = 300
        periods     = 1
        missing     = "notBreaching"
      }
      gateway-5xx = {
        description = "The gateway answered 5xx 20 or more times in 5 minutes. Its logs say why."
        topic       = "warning"
        namespace   = "AWS/ApplicationELB"
        metric      = "HTTPCode_Target_5XX_Count"
        dimensions  = local.target_group_dimensions
        statistic   = "Sum"
        comparison  = "GreaterThanOrEqualToThreshold"
        threshold   = 20
        period      = 300
        periods     = 1
        missing     = "notBreaching"
      }
      # Requirement 9.3.
      tasks-below-minimum = {
        description = "Fewer gateway tasks are running than gateway.min_tasks (${local.min_tasks}) for 5 minutes."
        topic       = "warning"
        namespace   = "ECS/ContainerInsights"
        metric      = "RunningTaskCount"
        dimensions  = local.service_dimensions
        statistic   = "Minimum"
        comparison  = "LessThanThreshold"
        threshold   = local.min_tasks
        period      = 60
        periods     = 5
        missing     = "breaching"
      }
      # No data here isn't a reason to raise the maximum.
      at-scaling-maximum = {
        description = "The service has run at gateway.max_tasks (${local.max_tasks}) for 30 minutes. Time to raise it in config/settings.yaml."
        topic       = "warning"
        namespace   = "ECS/ContainerInsights"
        metric      = "RunningTaskCount"
        dimensions  = local.service_dimensions
        statistic   = "Minimum"
        comparison  = "GreaterThanOrEqualToThreshold"
        threshold   = local.max_tasks
        period      = 60
        periods     = 30
        missing     = "notBreaching"
      }
      # From the log group. No matching line means no data, which isn't breaching.
      upstream-request-limit = {
        description = "A gateway task reached its limit on concurrent upstream requests, so requests are queuing."
        topic       = "warning"
        pattern     = "\"client requests are open\""
        namespace   = local.log_metric_namespace
        metric      = "UpstreamRequestLimitReached"
        statistic   = "Sum"
        comparison  = "GreaterThanOrEqualToThreshold"
        threshold   = 1
        period      = 300
        periods     = 1
        missing     = "notBreaching"
      }
      # Requirements 5.7 and 9.3: only the token refresher logs this.
      token-refresh-failing = {
        description = "The token refresher failed to get an AWS token for Google twice in 15 minutes. Vertex AI stops working when the current token expires."
        topic       = "critical"
        pattern     = "\"TOKEN_REFRESH_FAILED\""
        namespace   = local.log_metric_namespace
        metric      = "TokenRefreshFailed"
        statistic   = "Sum"
        comparison  = "GreaterThanOrEqualToThreshold"
        threshold   = 2
        period      = 900
        periods     = 1
        missing     = "notBreaching"
      }
      google-token-warning = {
        description = "The gateway logged that Google issued an access token close to expiry."
        topic       = "warning"
        pattern     = "\"Google issued an access token that expires in\""
        namespace   = local.log_metric_namespace
        metric      = "GoogleTokenExpiryWarning"
        statistic   = "Sum"
        comparison  = "GreaterThanOrEqualToThreshold"
        threshold   = 1
        period      = 900
        periods     = 1
        missing     = "notBreaching"
      }
      # Requirement 9.3. Storage 5 GiB; connections 60% and memory 10% of the class's.
      rds-cpu = {
        description = "The database's CPU has been above 80% for 15 minutes. If it stays high, move to a larger class."
        topic       = "warning"
        namespace   = "AWS/RDS"
        metric      = "CPUUtilization"
        dimensions  = local.database_dimensions
        statistic   = "Average"
        comparison  = "GreaterThanThreshold"
        threshold   = 80
        period      = 60
        periods     = 15
        missing     = "missing"
      }
      rds-storage = {
        description = "The database has less than 5 GiB of free storage for 5 minutes."
        topic       = "warning"
        namespace   = "AWS/RDS"
        metric      = "FreeStorageSpace"
        dimensions  = local.database_dimensions
        statistic   = "Minimum"
        comparison  = "LessThanThreshold"
        threshold   = 5 * 1073741824
        period      = 60
        periods     = 5
        missing     = "missing"
      }
      rds-connections = {
        description = "The database has had more than 60% of its approximate connection limit (${local.connections_available}) open for 5 minutes."
        topic       = "warning"
        namespace   = "AWS/RDS"
        metric      = "DatabaseConnections"
        dimensions  = local.database_dimensions
        statistic   = "Maximum"
        comparison  = "GreaterThanThreshold"
        threshold   = floor(local.connections_available * 60 / 100)
        period      = 60
        periods     = 5
        missing     = "missing"
      }
      rds-memory = {
        description = "The database has had less than 10% of its memory free for 15 minutes."
        topic       = "warning"
        namespace   = "AWS/RDS"
        metric      = "FreeableMemory"
        dimensions  = local.database_dimensions
        statistic   = "Minimum"
        comparison  = "LessThanThreshold"
        threshold   = floor(local.instance_class.memory_gib * 1073741824 / 10)
        period      = 60
        periods     = 15
        missing     = "missing"
      }
    },
    # Requirement 9.13, where gateway.min_tasks is 2 or more: one per load balancer zone.
    # ELB removes a zone's node a while after the zone's last target is gone (about 2
    # hours, seen December 8, 2026), and then losing the other zone stops the service
    # (Requirement 1.7). The metric counts the targets in the zone, and a zone with none
    # registered publishes nothing, so missing data counts as breaching.
    { for k, a in {
      for i, subnet in data.aws_subnet.alb : "no-healthy-task-az${i + 1}" => {
        description = "No gateway task in ${subnet.availability_zone} has passed the load balancer's health check for 15 minutes. ECS should start one there; if the zone stays empty, ELB removes its load balancer node, and losing the other zone would then stop the service."
        topic       = "warning"
        namespace   = "AWS/ApplicationELB"
        metric      = "HealthyHostCount"
        dimensions  = merge(local.target_group_dimensions, { AvailabilityZone = subnet.availability_zone })
        statistic   = "Minimum"
        comparison  = "LessThanThreshold"
        threshold   = 1
        period      = 60
        periods     = 15
        missing     = "breaching"
      }
    } : k => a if local.min_tasks >= 2 },
    # Requirement 9.11, only while the fallback is on: warns when Bedrock starts serving
    # and again when Vertex AI takes requests back. The pattern is a placeholder until
    # task 15.3 takes the real one from the Development failover test. Written as a
    # filtered for expression, because a conditional can't choose between objects of
    # different shapes.
    { for k, a in {
      bedrock-fallback-used = {
        description = "The gateway sent requests to the Bedrock fallback, so Vertex AI is failing and model spend is on the AWS bill. An OK notice follows when Vertex AI serves again."
        topic       = "warning"
        pattern     = "{ $.upstream = \"bedrock-fallback\" }"
        namespace   = local.log_metric_namespace
        metric      = "BedrockFallbackUsed"
        statistic   = "Sum"
        comparison  = "GreaterThanOrEqualToThreshold"
        threshold   = 1
        period      = 300
        periods     = 1
        missing     = "notBreaching"
        notify_ok   = true
      }
    } : k => a if local.bedrock.enabled },
  ) : k => merge(local.alarm_defaults, a) }
}

resource "aws_cloudwatch_log_metric_filter" "this" {
  for_each = { for k, a in local.alarms : k => a if a.pattern != null }

  name           = "${local.name}-${each.key}"
  log_group_name = aws_cloudwatch_log_group.gateway.name
  pattern        = each.value.pattern

  metric_transformation {
    name      = each.value.metric
    namespace = each.value.namespace
    value     = "1"
  }
}

resource "aws_cloudwatch_metric_alarm" "this" {
  for_each = local.alarms

  # The topic policies admit alarms by this prefix.
  alarm_name        = "${local.name}-${each.key}"
  alarm_description = each.value.description

  namespace           = each.value.namespace
  metric_name         = each.value.metric
  dimensions          = each.value.dimensions
  statistic           = each.value.statistic
  comparison_operator = each.value.comparison
  threshold           = each.value.threshold
  period              = each.value.period
  evaluation_periods  = each.value.periods
  treat_missing_data  = each.value.missing

  actions_enabled = true
  alarm_actions   = [aws_sns_topic.this[each.value.topic].arn]
  ok_actions      = each.value.notify_ok ? [aws_sns_topic.this[each.value.topic].arn] : []

  tags = { Name = "${local.name}-${each.key}" }
}

# Event notifications (Requirement 9.4, design: Observability). RDS publishes its own
# events; the rest come through EventBridge rules on the default bus. The topic policies
# admit rules by the environment's name prefix and the database by its identifier.

# The database's events. A failure is critical; failover, low storage, maintenance, and
# notification events are warnings.
resource "aws_db_event_subscription" "this" {
  for_each = {
    db-failure = { topic = "critical", categories = ["failure"] }
    db-events  = { topic = "warning", categories = ["failover", "low storage", "maintenance", "notification"] }
  }

  name             = "${local.name}-${each.key}"
  sns_topic        = aws_sns_topic.this[each.value.topic].arn
  source_type      = "db-instance"
  source_ids       = [aws_db_instance.this.identifier]
  event_categories = each.value.categories
  enabled          = true

  tags = { Name = "${local.name}-${each.key}" }
}

locals {
  event_rules = merge(
    {
      # A deployment the circuit breaker rolled back (Requirement 3.10).
      deployment-failed = {
        description = "${local.name}: an ECS deployment failed and was rolled back."
        topic       = "critical"
        pattern = {
          source        = ["aws.ecs"]
          "detail-type" = ["ECS Deployment State Change"]
          resources     = [aws_ecs_service.this.arn]
          detail        = { eventName = ["SERVICE_DEPLOYMENT_FAILED"] }
        }
      }
      # Design, Certificate (Requirement 2.6): ACM renewed the certificate, so every
      # developer sees the trust prompt again and the fingerprint is republished, or a
      # renewal needs help before the certificate expires.
      certificate = {
        description = "${local.name}: the certificate was renewed, is approaching expiry, or needs action to renew."
        topic       = "warning"
        pattern = {
          source        = ["aws.acm"]
          "detail-type" = ["ACM Certificate Available", "ACM Certificate Approaching Expiration", "ACM Certificate Renewal Action Required"]
          resources     = [aws_acm_certificate.this.arn]
        }
      }
    },
    # Requirement 8.12, only where alerts.inspector_findings is true (Production): active
    # Critical and High findings on images in either repository. Written as a filtered
    # for expression, because a conditional can't choose between objects of different
    # shapes.
    { for k, r in {
      inspector-findings = {
        description = "Inspector reported an active Critical or High finding on a claude-gateway image."
        topic       = "warning"
        pattern = {
          source        = ["aws.inspector2"]
          "detail-type" = ["Inspector2 Finding"]
          detail = {
            severity  = ["CRITICAL", "HIGH"]
            status    = ["ACTIVE"]
            resources = { details = { awsEcrContainerImage = { repositoryName = [{ prefix = var.project.name }] } } }
          }
        }
      }
    } : k => r if local.inspector_findings },
  )
}

resource "aws_cloudwatch_event_rule" "this" {
  for_each = local.event_rules

  name          = "${local.name}-${each.key}"
  description   = each.value.description
  event_pattern = jsonencode(each.value.pattern)
  state         = "ENABLED"

  tags = { Name = "${local.name}-${each.key}" }
}

resource "aws_cloudwatch_event_target" "this" {
  for_each = local.event_rules

  rule = aws_cloudwatch_event_rule.this[each.key].name
  arn  = aws_sns_topic.this[each.value.topic].arn
}