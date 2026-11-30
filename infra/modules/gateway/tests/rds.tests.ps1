# Checks what terraform test can't see about the gateway module's database (task 10.6):
# write-only values are always null in a plan, so where the password comes from is read
# from the code, as is the order that makes the log groups exist before the instance.
# rds.tftest.hcl checks the values.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '..\..\..\tests\TerraformCode.psm1') -Force
  $script:code = Get-TerraformCode (Split-Path $PSScriptRoot -Parent)
  $script:instance = @(Get-TerraformBlock $code 'resource\s+"aws_db_instance"\s+"this"')
}

Describe 'infra/modules/gateway database' {
  It 'sends the master password only through password_wo, from an ephemeral random_password' {
    # Requirement 4.8: the password never enters Terraform state.
    $instance.Count | Should -Be 1
    $instance[0] | Should -Match '(?m)^\s*password_wo\s*=\s*ephemeral\.random_password\.db\.result\s*$'
    $instance[0] | Should -Not -Match '(?m)^\s*password\s*='
    $instance[0] | Should -Not -Match '(?m)^\s*manage_master_user_password\s*='
  }

  It 'generates the password as an ephemeral value of 40 letters and digits' {
    # A managed random_password would keep the value in state.
    $code | Should -Not -Match 'resource\s+"random_password"'
    $generator = @(Get-TerraformBlock $code 'ephemeral\s+"random_password"\s+"db"')
    $generator.Count | Should -Be 1
    $generator[0] | Should -Match '(?m)^\s*length\s*=\s*40\s*$'
    $generator[0] | Should -Match '(?m)^\s*special\s*=\s*false\s*$' -Because 'gateway.yaml gets the password from an environment variable, where punctuation could need quoting'
  }

  It 'creates the database''s log groups before the instance' {
    # Otherwise RDS creates them first, with no retention or key, and the apply fails on them.
    $instance[0] | Should -Match '(?m)^\s*enabled_cloudwatch_logs_exports\s*=\s*keys\(aws_cloudwatch_log_group\.database\)\s*$'
  }
}
