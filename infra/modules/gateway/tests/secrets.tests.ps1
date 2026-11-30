# Checks what terraform test can't see about the gateway module's secrets (task 10.7):
# write-only values are always null in a plan, so where each value comes from is read from
# the code, as is the absence of a value for the OIDC client secret. secrets.tftest.hcl
# checks the values.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '..\..\..\tests\TerraformCode.psm1') -Force
  $script:code = Get-TerraformCode (Split-Path $PSScriptRoot -Parent)
  $script:jwt = @(Get-TerraformBlock $code 'resource\s+"aws_secretsmanager_secret_version"\s+"jwt"')
}

Describe 'infra/modules/gateway secrets' {
  It 'writes the JWT secret only through secret_string_wo, from an ephemeral random_password' {
    # Requirement 7.3: the value never enters Terraform state.
    $jwt.Count | Should -Be 1
    $jwt[0] | Should -Match '(?m)^\s*secret_id\s*=\s*aws_secretsmanager_secret\.this\["jwt-secret"\]\.id\s*$'
    $jwt[0] | Should -Match '(?m)^\s*secret_string_wo\s*=\s*ephemeral\.random_password\.jwt\.result\s*$'
  }

  It 'generates the JWT secret as an ephemeral value of 48 letters and digits' {
    $generator = @(Get-TerraformBlock $code 'ephemeral\s+"random_password"\s+"jwt"')
    $generator.Count | Should -Be 1
    # 48 × log2(62) is about 285 bits, more than the 32 bytes Requirement 7.1 asks for.
    $generator[0] | Should -Match '(?m)^\s*length\s*=\s*48\s*$'
    $generator[0] | Should -Match '(?m)^\s*special\s*=\s*false\s*$' -Because 'gateway.yaml gets the secret from an environment variable, where punctuation could need quoting'
  }

  It 'writes the database password secret with the database''s own value and version' {
    $db = @(Get-TerraformBlock $code 'resource\s+"aws_secretsmanager_secret_version"\s+"db_password"')
    $db.Count | Should -Be 1
    $db[0] | Should -Match '(?m)^\s*secret_id\s*=\s*aws_secretsmanager_secret\.this\["db-password"\]\.id\s*$'
    $db[0] | Should -Match '(?m)^\s*secret_string_wo\s*=\s*ephemeral\.random_password\.db\.result\s*$'
    # The version expression must be the instance's, whatever it is.
    $instance = @(Get-TerraformBlock $code 'resource\s+"aws_db_instance"\s+"this"')
    $instance.Count | Should -Be 1
    $instance[0] -match '(?m)^\s*password_wo_version\s*=\s*(\S+)\s*$' | Should -BeTrue
    $db[0] | Should -Match ('(?m)^\s*secret_string_wo_version\s*=\s*' + [regex]::Escape($Matches[1]) + '\s*$')
  }

  It 'writes the database password secret only after the database has the password' {
    # So a failed database apply can't leave the secret with a password the database
    # never had, and no targeted apply writes one without the other.
    $db = @(Get-TerraformBlock $code 'resource\s+"aws_secretsmanager_secret_version"\s+"db_password"')
    $db[0] | Should -Match 'depends_on\s*=\s*\[\s*aws_db_instance\.this\s*\]'
  }

  It 'gives the OIDC client secret no value, and sets no secret''s value in state' {
    # The operator enters the OIDC client secret at the IdP handover (design: IdP owners).
    $versions = @([regex]::Matches($code, '(?m)^\s*resource\s+"aws_secretsmanager_secret_version"\s+"([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
    $versions | Sort-Object | Should -Be @('db_password', 'jwt')
    foreach ($body in Get-TerraformBlock $code 'resource\s+"aws_secretsmanager_secret_version"\s+"[^"]+"') {
      $body | Should -Not -Match 'oidc-client-secret'
      $body | Should -Not -Match '(?m)^\s*(secret_string|secret_binary)\s*='
      $body | Should -Not -Match '(?m)^\s*(count|for_each)\s*='
    }
  }

  It 'never rotates a secret automatically' {
    # Requirement 4.8: the gateway reads the database password only at boot.
    $code | Should -Not -Match 'resource\s+"aws_secretsmanager_secret_rotation"'
  }
}
