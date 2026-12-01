# Checks the two environment roots (task 10.13), infra/envs/dev and infra/envs/prod:
#   - they differ only in the environment's name and the state key (Requirement 10.2), so
#     Production runs exactly what Development tested;
#   - what terraform test can't see in each: the backend, the provider block, and what the
#     module block passes. Each root's tests/root.tftest.hcl checks the values.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '..\tests\TerraformCode.psm1') -Force
  $script:settings = Read-Settings

  # Every file in a root but Terraform's working folder, by path relative to the root.
  function Get-RootFiles([string] $Root) {
    Get-ChildItem $Root -Recurse -File -Force |
      Where-Object { $_.FullName -notmatch '[\\/]\.terraform[\\/]' } |
      ForEach-Object { [IO.Path]::GetRelativePath($Root, $_.FullName) -replace '\\', '/' } |
      Sort-Object
  }

  # A file's text with the two allowed differences replaced by a placeholder, and line
  # endings made the same.
  function Get-NormalizedText([string] $Path) {
    (Get-Content -Raw $Path) -replace "`r`n", "`n" `
      -replace '(?m)^(\s*environment\s*=\s*)"(dev|prod)"', '$1"<env>"' `
      -replace 'claude-gateway/(dev|prod)\.tfstate', 'claude-gateway/<env>.tfstate'
  }
}

Describe 'infra/envs' {
  It 'has the same files in both roots' {
    $dev = @(Get-RootFiles (Join-Path $PSScriptRoot 'dev'))
    $prod = @(Get-RootFiles (Join-Path $PSScriptRoot 'prod'))
    $dev.Count | Should -BeGreaterThan 0
    $prod | Should -Be $dev
  }

  It 'differs between the roots only in the environment name and the state key' {
    # Includes each root's tests and provider lock file, so Production can't run a
    # provider version Development wasn't tested with.
    $different = foreach ($f in Get-RootFiles (Join-Path $PSScriptRoot 'dev')) {
      $prodFile = Join-Path $PSScriptRoot "prod/$f"
      if (-not (Test-Path $prodFile) -or (Get-NormalizedText (Join-Path $PSScriptRoot "dev/$f")) -ne (Get-NormalizedText $prodFile)) { $f }
    }
    $different | Should -BeNullOrEmpty
  }
}

Describe 'infra/envs/<_>' -ForEach 'dev', 'prod' {
  BeforeAll {
    $script:envName = $_
    $script:code = Get-TerraformCode (Join-Path $PSScriptRoot $envName)
    $script:module = @(Get-TerraformBlock $code 'module\s+"gateway"')
  }

  It 'names its own environment' {
    $code | Should -Match "(?m)^\s*environment\s*=\s*`"$envName`""
  }

  It 'keeps its state in the state bucket, under claude-gateway/<_>.tfstate, with S3 locking' {
    # Backend blocks can't read the settings file, so the values are checked against it.
    $backends = @(Get-TerraformBlock $code 'backend\s+"s3"')
    $backends.Count | Should -Be 1
    $backends[0] | Should -Match "bucket\s*=\s*`"$([regex]::Escape($settings.aws.state_bucket))`""
    $backends[0] | Should -Match "key\s*=\s*`"claude-gateway/$envName\.tfstate`""
    $backends[0] | Should -Match "region\s*=\s*`"$([regex]::Escape($settings.aws.region))`""
    $backends[0] | Should -Match "profile\s*=\s*`"$([regex]::Escape($settings.aws.sso_profile))`""
    $backends[0] | Should -Match 'use_lockfile\s*=\s*true'
  }

  It 'configures one AWS provider with the default tags, region, profile, and account from the settings' {
    $providers = @(Get-TerraformBlock $code 'provider\s+"aws"')
    $providers.Count | Should -Be 1
    # tests/root.tftest.hcl checks local.default_tags' contents.
    $providers[0] | Should -Match 'default_tags\s*\{\s*tags\s*=\s*local\.default_tags\s*\}'
    $providers[0] | Should -Match 'region\s*=\s*local\.settings\.aws\.region\b'
    $providers[0] | Should -Match 'profile\s*=\s*local\.settings\.aws\.sso_profile\b'
    # Stops an apply with credentials for any other account.
    $providers[0] | Should -Match 'allowed_account_ids\s*=\s*\[\s*local\.settings\.aws\.account_id\s*\]'
  }

  It 'decodes the settings file once' {
    # Design, Settings file: each root decodes it once and passes only the sections it needs.
    @([regex]::Matches($code, 'yamldecode\s*\(')).Count | Should -Be 2
    # The other decodes config/managed-settings.yaml.
    @([regex]::Matches($code, '(?<![-\w])settings\.yaml')).Count | Should -Be 1
  }

  It 'decodes config/managed-settings.yaml once it exists, and passes null until then' {
    # Until task 11 creates the file, a plan can't tell this from a null typed in, so
    # tests/root.tftest.hcl can't either.
    $code | Should -Match 'managed_settings\s*=\s*fileexists\(\s*local\.managed_settings_file\s*\)\s*\?\s*yamldecode\(\s*file\(\s*local\.managed_settings_file\s*\)\s*\)\s*:\s*null'
  }

  It 'reads the network stack''s state from where the network stack keeps it' {
    $networkBackend = Get-TerraformCode (Join-Path $PSScriptRoot '..\network\backend.tf')
    $networkKey = [regex]::Match($networkBackend, 'key\s*=\s*"([^"]+)"').Groups[1].Value
    $networkKey | Should -Not -BeNullOrEmpty
    $remote = @(Get-TerraformBlock $code 'data\s+"terraform_remote_state"\s+"network"')
    $remote.Count | Should -Be 1
    $remote[0] | Should -Match 'backend\s*=\s*"s3"'
    $remote[0] | Should -Match "key\s*=\s*`"$([regex]::Escape($networkKey))`""
  }

  It 'calls the gateway module by relative path' {
    $module.Count | Should -Be 1
    $module[0] | Should -Match 'source\s*=\s*"\.\./\.\./modules/gateway"'
  }

  It 'passes the module only this environment''s section, and the shared sections it uses' {
    # tests/root.tftest.hcl checks that local.environment_settings is this environment's.
    foreach ($input in @(
        'environment\s*=\s*local\.environment',
        'settings\s*=\s*local\.environment_settings',
        'managed_settings\s*=\s*local\.managed_settings',
        'network\s*=\s*data\.terraform_remote_state\.network\.outputs',
        'project\s*=\s*local\.settings\.project',
        'aws\s*=\s*local\.settings\.aws',
        'netops\s*=\s*local\.settings\.netops',
        'gcp\s*=\s*local\.settings\.gcp',
        'oidc\s*=\s*local\.settings\.oidc')) {
      $module[0] | Should -Match "(?m)^\s*$input\s*$"
    }
    # Nothing else: source plus the nine inputs.
    @([regex]::Matches($module[0], '(?m)^\s*\w+\s*=')).Count | Should -Be 10
  }
}
