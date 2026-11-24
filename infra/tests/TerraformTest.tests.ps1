# Tests for Invoke-TerraformTest, which test.ps1 uses to run terraform test in each stack.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot 'TerraformTest.psm1') -Force

  # A stack set up with an S3 backend, like one an operator has applied. Terraform's
  # record of that backend, in the stack's .terraform folder, names an AWS profile, and
  # reading the record fails unless the profile is defined. Here it never is. The stack
  # needs no providers, so the test downloads nothing.
  $script:stack = Join-Path $TestDrive 'stack'
  New-Item -ItemType Directory (Join-Path $stack 'tests'), (Join-Path $stack '.terraform') | Out-Null
  $backend = @{ bucket = 'fixture'; key = 'fixture.tfstate'; region = 'us-east-2'; profile = 'claude-gateway-test-undefined-profile' }
  Set-Content (Join-Path $stack 'main.tf') @(
    'terraform {'
    '  backend "s3" {'
    ($backend.GetEnumerator() | ForEach-Object { "    $($_.Key) = `"$($_.Value)`"" })
    '  }'
    '}'
    'output "ok" { value = true }'
  )
  Set-Content (Join-Path $stack '.terraform\terraform.tfstate') (@{ version = 3; backend = @{ type = 's3'; config = $backend; hash = 0 } } | ConvertTo-Json -Depth 4)
  Set-Content (Join-Path $stack 'tests\ok.tftest.hcl') @(
    'run "ok" {'
    '  command = plan'
    '  assert {'
    '    condition     = output.ok'
    '    error_message = "ok must be true."'
    '  }'
    '}'
  )
  # An AWS config with no profiles, so the test doesn't depend on the user's.
  $script:emptyAwsConfig = Join-Path $TestDrive 'empty-aws-config'
  Set-Content $emptyAwsConfig ''
}

Describe 'Invoke-TerraformTest' {
  BeforeEach {
    $script:saved = @{ AWS_CONFIG_FILE = $env:AWS_CONFIG_FILE; TF_DATA_DIR = $env:TF_DATA_DIR }
    $env:AWS_CONFIG_FILE = $emptyAwsConfig
    # Unset, as in a normal session: Terraform then reads the stack's own .terraform folder.
    Remove-Item env:TF_DATA_DIR -ErrorAction SilentlyContinue
  }
  AfterEach {
    foreach ($name in $saved.Keys) {
      if ($null -eq $saved[$name]) { Remove-Item "env:$name" -ErrorAction SilentlyContinue }
      else { Set-Item "env:$name" $saved[$name] }
    }
  }

  It 'runs a stack''s tests without its backend record, so they need no AWS profile' {
    $result = Invoke-TerraformTest -Root $stack -DataDir (Join-Path $TestDrive 'data')
    $result.Failed | Should -BeNullOrEmpty -Because ($result.Output -join "`n")
  }

  It 'reports a failing terraform test' {
    $failing = Join-Path $TestDrive 'failing'
    New-Item -ItemType Directory (Join-Path $failing 'tests') | Out-Null
    Set-Content (Join-Path $failing 'main.tf') 'output "ok" { value = false }'
    Copy-Item (Join-Path $stack 'tests\ok.tftest.hcl') (Join-Path $failing 'tests')
    $result = Invoke-TerraformTest -Root $failing -DataDir (Join-Path $TestDrive 'data')
    $result.Failed | Should -Be 'test'
    $result.Output -join "`n" | Should -Match 'ok must be true'
  }

  It 'leaves TF_DATA_DIR as it was' {
    # An absolute path, so a Terraform that used it wouldn't read the stack's folder.
    $before = Join-Path $TestDrive 'caller-data'
    $env:TF_DATA_DIR = $before
    $null = Invoke-TerraformTest -Root $stack -DataDir (Join-Path $TestDrive 'data')
    $env:TF_DATA_DIR | Should -Be $before
  }
}
