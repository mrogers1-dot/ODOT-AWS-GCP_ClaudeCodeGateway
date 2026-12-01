# The service's autoscaling (design: ECS service and task). Terraform sets the service's
# desired count only at creation (ecs.tf); from then on these policies move it.

# Requirement 3.3: between gateway.min_tasks and gateway.max_tasks. config/validate.ps1
# keeps the minimum at 1 or more, so the service never scales to zero, and Production's
# at 2 or more.
resource "aws_appautoscaling_target" "this" {
  service_namespace  = "ecs"
  scalable_dimension = "ecs:service:DesiredCount"
  resource_id        = "service/${aws_ecs_cluster.this.name}/${aws_ecs_service.this.name}"
  min_capacity       = local.min_tasks
  max_capacity       = local.max_tasks

  tags = { Name = local.name }
}

# Requirement 3.11: target tracking on average CPU and memory, below where a task reaches
# its limit on concurrent upstream requests. Each policy adds tasks within a minute of
# load and removes them after 5 minutes without it. The service scales out when either
# policy asks, and in only when both allow it.
resource "aws_appautoscaling_policy" "this" {
  for_each = {
    cpu    = { metric = "ECSServiceAverageCPUUtilization", target = 60 }
    memory = { metric = "ECSServiceAverageMemoryUtilization", target = 70 }
  }

  name               = "${local.name}-${each.key}"
  policy_type        = "TargetTrackingScaling"
  service_namespace  = aws_appautoscaling_target.this.service_namespace
  scalable_dimension = aws_appautoscaling_target.this.scalable_dimension
  resource_id        = aws_appautoscaling_target.this.resource_id

  target_tracking_scaling_policy_configuration {
    predefined_metric_specification {
      predefined_metric_type = each.value.metric
    }
    target_value       = each.value.target
    scale_in_cooldown  = 300
    scale_out_cooldown = 60
  }
}
