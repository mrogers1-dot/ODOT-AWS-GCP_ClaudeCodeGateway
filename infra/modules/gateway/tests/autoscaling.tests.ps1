# Checks what terraform test can't see about the gateway module's autoscaling (task
# 10.11): the order resources are created in. autoscaling.tftest.hcl checks the values.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '..\..\..\tests\TerraformCode.psm1') -Force
  $script:code = Get-TerraformCode (Split-Path $PSScriptRoot -Parent)
  $script:target = @(Get-TerraformBlock $code 'resource\s+"aws_appautoscaling_target"\s+"this"')
}

Describe 'infra/modules/gateway autoscaling' {
  It 'registers the scalable target after the service exists' {
    # Application Auto Scaling refuses a target for a service that doesn't exist yet. The
    # cluster and service share one name, so a plan shows the same resource_id whichever
    # it's built from; only references to both make Terraform wait for them.
    $target.Count | Should -Be 1
    $target[0] | Should -Match 'resource_id\s*=\s*"service/\$\{aws_ecs_cluster\.this\.name\}/\$\{aws_ecs_service\.this\.name\}"'
  }
}
