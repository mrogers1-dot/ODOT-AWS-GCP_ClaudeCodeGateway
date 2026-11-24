# Checks the parts of the bootstrap stack that terraform test can't see: import blocks,
# lifecycle settings, and how the provider is configured. They're read from the .tf
# files. bootstrap.tftest.hcl checks the values these refer to.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  $stack = Split-Path $PSScriptRoot -Parent
  # Whole-line comments removed, so a commented-out block doesn't count.
  $script:code = (Get-ChildItem $stack -Filter *.tf | ForEach-Object { Get-Content -Raw $_.FullName }) -join "`n" -replace '(?m)^\s*#.*$', ''

  # Returns the body of every block whose header matches $Header, braces included.
  function Get-Block([string] $Header) {
    foreach ($m in [regex]::Matches($script:code, $Header + '\s*\{')) {
      $start = $m.Index + $m.Length - 1
      $depth = 0
      for ($i = $start; $i -lt $script:code.Length; $i++) {
        if ($script:code[$i] -eq '{') { $depth++ }
        elseif ($script:code[$i] -eq '}' -and --$depth -eq 0) { $script:code.Substring($start, $i - $start + 1); break }
      }
    }
  }
}

Describe 'infra/bootstrap' {
  It 'imports the outbound federation setting for this account instead of creating it' {
    # local.account_id is checked to be 577881328002 by bootstrap.tftest.hcl.
    $imports = @(Get-Block 'import' | Where-Object { $_ -match 'to\s*=\s*aws_iam_outbound_web_identity_federation\.this\b' })
    $imports.Count | Should -Be 1
    $imports[0] | Should -Match 'id\s*=\s*local\.account_id\b'
  }

  It 'protects <Type>.<Name> with prevent_destroy' -ForEach @(
    @{ Type = 'aws_iam_outbound_web_identity_federation'; Name = 'this' }
    @{ Type = 'aws_s3_bucket'; Name = 'state' }
  ) {
    $body = @(Get-Block "resource\s+`"$Type`"\s+`"$Name`"")
    $body.Count | Should -Be 1 -Because "$Type.$Name must be declared once"
    $body[0] | Should -Match 'lifecycle\s*\{[^}]*prevent_destroy\s*=\s*true'
  }

  It 'keeps its state in the state bucket, under claude-gateway/bootstrap.tfstate, with S3 locking' {
    # Backend blocks can't read the settings file, so the values are checked against it.
    $settings = Get-Content -Raw (Join-Path $PSScriptRoot '..\..\..\config\settings.yaml')
    $bucket = [regex]::Match($settings, '(?m)^\s*state_bucket:\s*(\S+)').Groups[1].Value
    $region = [regex]::Match($settings, '(?m)^aws:(?:\n|\r\n)(?:\s+.*(?:\n|\r\n))*?\s+region:\s*(\S+)').Groups[1].Value
    $bucket | Should -Not -BeNullOrEmpty
    $region | Should -Not -BeNullOrEmpty

    $backends = @(Get-Block 'backend\s+"s3"')
    $backends.Count | Should -Be 1
    $backends[0] | Should -Match "bucket\s*=\s*`"$([regex]::Escape($bucket))`""
    $backends[0] | Should -Match 'key\s*=\s*"claude-gateway/bootstrap\.tfstate"'
    $backends[0] | Should -Match "region\s*=\s*`"$([regex]::Escape($region))`""
    $backends[0] | Should -Match 'use_lockfile\s*=\s*true'
    $ssoProfile = [regex]::Match($settings, '(?m)^\s*sso_profile:\s*(\S+)').Groups[1].Value
    $backends[0] | Should -Match "profile\s*=\s*`"$([regex]::Escape($ssoProfile))`""
  }

  It 'configures one AWS provider with the default tags, region, and account from the settings' {
    $providers = @(Get-Block 'provider\s+"aws"')
    $providers.Count | Should -Be 1
    # bootstrap.tftest.hcl checks local.default_tags' contents.
    $providers[0] | Should -Match 'default_tags\s*\{\s*tags\s*=\s*local\.default_tags\s*\}'
    $providers[0] | Should -Match 'region\s*=\s*local\.settings\.aws\.region\b'
    # Stops an apply with credentials for any other account.
    $providers[0] | Should -Match 'allowed_account_ids\s*=\s*\[\s*local\.account_id\s*\]'
  }
}
