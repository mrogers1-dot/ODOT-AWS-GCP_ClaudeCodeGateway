# All accepted and rejected traffic, retained for network.flow_log_retention_days
# (Requirement 14.9). Flow logs belong to neither environment, so they use CloudWatch
# Logs' default encryption rather than an environment's key.

resource "aws_cloudwatch_log_group" "flow_logs" {
  name              = "/vpc/${local.name}/flow-logs"
  retention_in_days = local.network.flow_log_retention_days
}

locals {
  # Built from the name, so the role policy is known at plan time and the tests can read it.
  flow_log_group_arn = "arn:aws:logs:${local.region}:${local.account_id}:log-group:/vpc/${local.name}/flow-logs"
}

# VPC Flow Logs delivers to CloudWatch Logs through a role in this account.
resource "aws_iam_role" "flow_logs" {
  name = "${local.name}-flow-logs"

  # Only flow logs in this account can use the role.
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "vpc-flow-logs.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = {
        StringEquals = { "aws:SourceAccount" = local.account_id }
        ArnLike      = { "aws:SourceArn" = "arn:aws:ec2:${local.region}:${local.account_id}:vpc-flow-log/*" }
      }
    }]
  })
}

# The permissions AWS documents for flow log delivery, limited to this log group. The
# log group already exists, so logs:CreateLogGroup isn't granted. DescribeLogGroups
# can't be limited to one log group.
resource "aws_iam_role_policy" "flow_logs" {
  name = "write-flow-logs"
  role = aws_iam_role.flow_logs.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "WriteFlowLogs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"]
        Resource = [local.flow_log_group_arn, "${local.flow_log_group_arn}:*"]
      },
      {
        Sid      = "FindLogGroup"
        Effect   = "Allow"
        Action   = "logs:DescribeLogGroups"
        Resource = "*"
      },
    ]
  })
}

resource "aws_flow_log" "this" {
  vpc_id               = aws_vpc.this.id
  traffic_type         = "ALL"
  log_destination_type = "cloud-watch-logs"
  log_destination      = aws_cloudwatch_log_group.flow_logs.arn
  iam_role_arn         = aws_iam_role.flow_logs.arn

  tags = { Name = "${local.name}-flow-logs" }

  # The role must be able to write before the first delivery.
  depends_on = [aws_iam_role_policy.flow_logs]
}
