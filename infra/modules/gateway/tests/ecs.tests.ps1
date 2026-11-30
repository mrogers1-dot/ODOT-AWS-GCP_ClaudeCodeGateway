# Checks what terraform test can't see about the gateway module's ECS service (task
# 10.10): lifecycle settings and the order resources are created in. ecs.tftest.hcl checks
# the values.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '..\..\..\tests\TerraformCode.psm1') -Force
  $script:code = Get-TerraformCode (Split-Path $PSScriptRoot -Parent)
  $script:service = @(Get-TerraformBlock $code 'resource\s+"aws_ecs_service"\s+"this"')
}

Describe 'infra/modules/gateway ECS service' {
  It 'leaves the task count to autoscaling after creation' {
    # Design: desired_count is gateway.min_tasks at creation, then autoscaling's (task 10.11).
    $service.Count | Should -Be 1
    $lifecycle = @(Get-TerraformBlock $service[0] '(?m)^\s*lifecycle')
    $lifecycle.Count | Should -Be 1
    $lifecycle[0] | Should -Match 'ignore_changes\s*=\s*\[\s*desired_count\s*\]'
  }

  It 'is created after the HTTPS listener' {
    # ECS refuses to register tasks with a target group no load balancer listens for.
    $service[0] | Should -Match 'depends_on\s*=\s*\[\s*aws_lb_listener\.https\s*\]'
  }
}
