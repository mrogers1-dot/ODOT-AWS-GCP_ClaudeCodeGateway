# The environment's log group. Task 10.12 adds its retention and key, the alert topics,
# and the alarms.

resource "aws_cloudwatch_log_group" "gateway" {
  name = "/ecs/${local.name}"
}
