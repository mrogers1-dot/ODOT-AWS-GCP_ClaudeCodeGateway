# The cluster and the task definition. Task 10.10 adds Container Insights, the
# containers, volumes, and the service.

resource "aws_ecs_cluster" "this" {
  name = local.name
}

resource "aws_ecs_task_definition" "this" {
  family                   = local.name
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = local.task_cpu
  memory                   = local.task_memory_mib
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn
  container_definitions    = jsonencode([])

  lifecycle {
    precondition {
      condition     = length(local.task_definition_missing) == 0
      error_message = "The task definition needs these settings, which are still null in config/settings.yaml: ${join(", ", local.task_definition_missing)}. The comment next to each names the open question that decides it."
    }
  }
}
