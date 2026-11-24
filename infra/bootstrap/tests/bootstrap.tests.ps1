# Checks the parts of the bootstrap stack that terraform test can't see: import blocks,
# lifecycle settings, and how the provider is configured. They're read from the .tf
# files. bootstrap.tftest.hcl checks the values these refer to.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '..\..\tests\TerraformCode.psm1') -Force
  # Comments removed, so a commented-out block doesn't count.
  $script:code = Get-TerraformCode (Split-Path $PSScriptRoot -Parent)
  $script:settings = Read-Settings
}

Describe 'infra/bootstrap' {
  It 'imports the outbound federation setting for this account instead of creating it' {
    # local.account_id is checked to be 577881328002 by bootstrap.tftest.hcl.
    $imports = @(Get-TerraformBlock $code 'import' | Where-Object { $_ -match 'to\s*=\s*aws_iam_outbound_web_identity_federation\.this\b' })
    $imports.Count | Should -Be 1
    $imports[0] | Should -Match 'id\s*=\s*local\.account_id\b'
  }

  It 'protects <Type>.<Name> with prevent_destroy' -ForEach @(
    @{ Type = 'aws_iam_outbound_web_identity_federation'; Name = 'this' }
    @{ Type = 'aws_s3_bucket'; Name = 'state' }
  ) {
    $body = @(Get-TerraformBlock $code "resource\s+`"$Type`"\s+`"$Name`"")
    $body.Count | Should -Be 1 -Because "$Type.$Name must be declared once"
    $body[0] | Should -Match 'lifecycle\s*\{[^}]*prevent_destroy\s*=\s*true'
  }

  It 'keeps its state in the state bucket, under claude-gateway/bootstrap.tfstate, with S3 locking' {
    # Backend blocks can't read the settings file, so the values are checked against it.
    $backends = @(Get-TerraformBlock $code 'backend\s+"s3"')
    $backends.Count | Should -Be 1
    $backends[0] | Should -Match "bucket\s*=\s*`"$([regex]::Escape($settings.aws.state_bucket))`""
    $backends[0] | Should -Match 'key\s*=\s*"claude-gateway/bootstrap\.tfstate"'
    $backends[0] | Should -Match "region\s*=\s*`"$([regex]::Escape($settings.aws.region))`""
    $backends[0] | Should -Match 'use_lockfile\s*=\s*true'
    $backends[0] | Should -Match "profile\s*=\s*`"$([regex]::Escape($settings.aws.sso_profile))`""
  }

  It 'configures one AWS provider with the default tags, region, and account from the settings' {
    $providers = @(Get-TerraformBlock $code 'provider\s+"aws"')
    $providers.Count | Should -Be 1
    # bootstrap.tftest.hcl checks local.default_tags' contents.
    $providers[0] | Should -Match 'default_tags\s*\{\s*tags\s*=\s*local\.default_tags\s*\}'
    $providers[0] | Should -Match 'region\s*=\s*local\.settings\.aws\.region\b'
    # Stops an apply with credentials for any other account.
    $providers[0] | Should -Match 'allowed_account_ids\s*=\s*\[\s*local\.account_id\s*\]'
  }
}
