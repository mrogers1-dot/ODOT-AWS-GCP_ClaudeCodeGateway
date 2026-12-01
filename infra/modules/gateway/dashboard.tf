# The environment's CloudWatch dashboard (design: Observability): the load balancer, the
# service, and the database at a glance. It watches the same resources as the alarms,
# through the dimensions monitoring.tf defines. CloudWatch places the widgets in order,
# two to a row.

locals {
  dashboard_widgets = [
    {
      title   = "Requests"
      metrics = [{ namespace = "AWS/ApplicationELB", metric = "RequestCount", dimensions = local.load_balancer_dimensions, stat = "Sum" }]
    },
    {
      title = "5xx responses"
      metrics = [
        { namespace = "AWS/ApplicationELB", metric = "HTTPCode_ELB_5XX_Count", dimensions = local.load_balancer_dimensions, stat = "Sum" },
        { namespace = "AWS/ApplicationELB", metric = "HTTPCode_Target_5XX_Count", dimensions = local.target_group_dimensions, stat = "Sum" },
      ]
    },
    {
      title   = "Healthy targets"
      metrics = [{ namespace = "AWS/ApplicationELB", metric = "HealthyHostCount", dimensions = local.target_group_dimensions, stat = "Minimum" }]
    },
    {
      title   = "Running tasks"
      metrics = [{ namespace = "ECS/ContainerInsights", metric = "RunningTaskCount", dimensions = local.service_dimensions, stat = "Minimum" }]
    },
    {
      title = "Task CPU and memory (%)"
      metrics = [
        { namespace = "AWS/ECS", metric = "CPUUtilization", dimensions = local.service_dimensions, stat = "Average" },
        { namespace = "AWS/ECS", metric = "MemoryUtilization", dimensions = local.service_dimensions, stat = "Average" },
      ]
    },
    {
      title   = "Database CPU (%)"
      metrics = [{ namespace = "AWS/RDS", metric = "CPUUtilization", dimensions = local.database_dimensions, stat = "Average" }]
    },
    {
      title   = "Database connections"
      metrics = [{ namespace = "AWS/RDS", metric = "DatabaseConnections", dimensions = local.database_dimensions, stat = "Maximum" }]
    },
    {
      title   = "Database free storage"
      metrics = [{ namespace = "AWS/RDS", metric = "FreeStorageSpace", dimensions = local.database_dimensions, stat = "Minimum" }]
    },
  ]
}

resource "aws_cloudwatch_dashboard" "this" {
  dashboard_name = local.name

  # Each metric in CloudWatch's array form: namespace, metric name, each dimension's name
  # and value, then its options.
  dashboard_body = jsonencode({
    widgets = [for w in local.dashboard_widgets : {
      type   = "metric"
      width  = 12
      height = 6
      properties = {
        title  = w.title
        view   = "timeSeries"
        region = local.region
        period = 60
        metrics = [for m in w.metrics : concat(
          [m.namespace, m.metric],
          flatten([for k, v in m.dimensions : [k, v]]),
          [{ stat = m.stat }],
        )]
      }
    }]
  })
}
