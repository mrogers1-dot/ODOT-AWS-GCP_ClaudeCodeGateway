# Checks what terraform test can't see about the gateway module's task execution role and
# task role (task 10.8): a plan shows the policies the module declares, not that there are
# no others. Requirements 8.2 and 8.3 give each role only its own permissions, so this
# reads the code for every policy attached to either role. iam.tftest.hcl checks the
# policies themselves.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '..\..\..\tests\TerraformCode.psm1') -Force
  $script:code = Get-TerraformCode (Split-Path $PSScriptRoot -Parent)

  # The address of every resource whose body names the role, such as
  # aws_iam_role_policy.task.
  function script:Get-PolicyFor([string] $Role) {
    foreach ($m in [regex]::Matches($code, '(?m)^\s*resource\s+"([^"]+)"\s+"([^"]+)"')) {
      $address = "$($m.Groups[1].Value).$($m.Groups[2].Value)"
      if ($address -eq "aws_iam_role.$Role") { continue }
      $body = @(Get-TerraformBlock $code ('resource\s+"' + [regex]::Escape($m.Groups[1].Value) + '"\s+"' + [regex]::Escape($m.Groups[2].Value) + '"'))[0]
      if ($body -match ('(?m)^\s*roles?\s*=.*\baws_iam_role\.' + $Role + '\b')) { $address }
    }
  }
}

Describe 'infra/modules/gateway IAM roles' {
  It 'gives the execution role only its one policy' {
    @(Get-PolicyFor 'execution') | Should -Be @('aws_iam_role_policy.execution')
  }

  It 'gives the task role only its token policy and the Bedrock fallback policy' {
    @(Get-PolicyFor 'task') | Sort-Object | Should -Be @('aws_iam_role_policy.bedrock', 'aws_iam_role_policy.task')
  }

  It 'attaches no managed or inline policy through the roles themselves' {
    foreach ($role in 'execution', 'task') {
      $body = @(Get-TerraformBlock $code ('resource\s+"aws_iam_role"\s+"' + $role + '"'))
      $body.Count | Should -Be 1
      $body[0] | Should -Not -Match '(?m)^\s*(managed_policy_arns\s*=|inline_policy\b)'
    }
  }

  It 'writes its policies with jsonencode(), which the tests can read' {
    # The mock provider returns a random string for aws_iam_policy_document's JSON.
    $code | Should -Not -Match 'data\s+"aws_iam_policy_document"'
  }
}
