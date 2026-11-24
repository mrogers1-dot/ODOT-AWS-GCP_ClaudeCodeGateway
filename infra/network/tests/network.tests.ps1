# Checks the parts of the network stack that terraform test can't see: the backend, the
# provider block, arguments left unset, and where the Netops IDs come from. They're read
# from the .tf files. network.tftest.hcl checks the values these refer to.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '..\..\tests\TerraformCode.psm1') -Force
  $script:code = Get-TerraformCode (Split-Path $PSScriptRoot -Parent)
  $script:settings = Read-Settings
}

Describe 'infra/network' {
  It 'keeps its state in the state bucket, under claude-gateway/network.tfstate, with S3 locking' {
    # Backend blocks can't read the settings file, so the values are checked against it.
    $backends = @(Get-TerraformBlock $code 'backend\s+"s3"')
    $backends.Count | Should -Be 1
    $backends[0] | Should -Match "bucket\s*=\s*`"$([regex]::Escape($settings.aws.state_bucket))`""
    $backends[0] | Should -Match 'key\s*=\s*"claude-gateway/network\.tfstate"'
    $backends[0] | Should -Match "region\s*=\s*`"$([regex]::Escape($settings.aws.region))`""
    $backends[0] | Should -Match "profile\s*=\s*`"$([regex]::Escape($settings.aws.sso_profile))`""
    $backends[0] | Should -Match 'use_lockfile\s*=\s*true'
  }

  It 'configures one AWS provider with the default tags, region, profile, and account from the settings' {
    $providers = @(Get-TerraformBlock $code 'provider\s+"aws"')
    $providers.Count | Should -Be 1
    # network.tftest.hcl checks local.default_tags' contents.
    $providers[0] | Should -Match 'default_tags\s*\{\s*tags\s*=\s*local\.default_tags\s*\}'
    $providers[0] | Should -Match 'region\s*=\s*local\.settings\.aws\.region\b'
    $providers[0] | Should -Match 'profile\s*=\s*local\.settings\.aws\.sso_profile\b'
    # Stops an apply with credentials for any other account.
    $providers[0] | Should -Match 'allowed_account_ids\s*=\s*\[\s*local\.account_id\s*\]'
  }

  It 'leaves the attachment''s default route table settings unset' {
    # The attachment's owner can't set them on a Transit Gateway shared from another
    # account. DOT Netops associates and propagates the attachment (Requirement 14.7).
    $attachments = @(Get-TerraformBlock $code 'resource\s+"aws_ec2_transit_gateway_vpc_attachment"\s+"this"')
    $attachments.Count | Should -Be 1
    $attachments[0] | Should -Not -Match 'transit_gateway_default_route_table_association\s*='
    $attachments[0] | Should -Not -Match 'transit_gateway_default_route_table_propagation\s*='
  }

  It 'takes the Netops IDs from the settings file instead of repeating them' {
    # Transit Gateway, prefix list, Resolver rule, and Route 53 Profile IDs (Requirement 10.3).
    $literals = [regex]::Matches($code, '\b(tgw|pl|rslvr-rr|rp)-[0-9a-f]{8,}\b') | ForEach-Object Value
    $literals | Should -BeNullOrEmpty
  }
}
