# Pins config/validate.ps1's current behavior, so later edits to the script can't quietly
# change it. Each case runs the real script on a copy of settings.yaml in a temporary
# folder. Run with .\test.ps1 at the repository root.

BeforeAll {
  $script:validate = Join-Path $PSScriptRoot 'validate.ps1'
  $script:settings = Get-Content -Raw (Join-Path $PSScriptRoot 'settings.yaml')

  # $Text with each key of $Replace replaced by its value. Each key must appear exactly
  # once, so a change to a fixture can't leave a case testing an unchanged file.
  function Edit-Text([string] $Text, [System.Collections.IDictionary] $Replace, [string] $Name) {
    # Fixture text uses LF line endings, so the copy does too, however Git checked it out.
    $text = $Text -replace "`r`n", "`n"
    foreach ($old in $Replace.Keys) {
      $count = ([regex]::Matches($text, [regex]::Escape($old))).Count
      if ($count -ne 1) { throw "Fixture text '$old' found $count times in $Name; expected once." }
      $text = $text.Replace($old, $Replace[$old])
    }
    $text
  }

  # Runs validate.ps1 on a copy of settings.yaml in which each key of $Replace is replaced
  # by its value, and returns the exit code and the output. -Managed and -GcpBuild are the
  # texts of managed-settings.yaml and managed-settings.gcp-build.yaml next to the copy;
  # each file is absent when its text isn't given.
  function Invoke-Validate([System.Collections.IDictionary] $Replace = @{}, [string] $Settings = $script:settings, [string] $Managed, [string] $GcpBuild) {
    $path = Join-Path $TestDrive 'settings.yaml'
    Set-Content -Path $path -Value (Edit-Text $Settings $Replace 'settings.yaml') -NoNewline
    foreach ($file in @(@{ Name = 'managed-settings.yaml'; Text = $Managed }, @{ Name = 'managed-settings.gcp-build.yaml'; Text = $GcpBuild })) {
      $filePath = Join-Path $TestDrive $file.Name
      if ($file.Text) { Set-Content -Path $filePath -Value ($file.Text -replace "`r`n", "`n") -NoNewline }
      else { Remove-Item $filePath -ErrorAction SilentlyContinue }
    }
    $output = & $script:validate -Path $path *>&1 | Out-String
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
  }

  # A made-up GCP build managed block, in the gateway's documented format: two group
  # policies on models older than 4.7, and no catch-all.
  $script:gcpBuild = @'
policies:
  - match: { groups: [contractors] }
    cli:
      availableModels: [claude-sonnet-4-5]
      permissions: { deny: ["WebFetch", "WebSearch"] }
  - match: { groups: [platform-team] }
    cli:
      availableModels: [claude-opus-4-1, claude-sonnet-4-5, claude-haiku-4-5]
      model: claude-opus-4-1
'@
  # The same block after task 11: each model replaced by the newest of its family, and a
  # match: {} catch-all added last with only enforceAvailableModels.
  $script:managed = @'
policies:
  - match: { groups: [contractors] }
    cli:
      availableModels: [claude-sonnet-4-8]
      permissions: { deny: ["WebFetch", "WebSearch"] }
  - match: { groups: [platform-team] }
    cli:
      availableModels: [claude-opus-4-8, claude-sonnet-4-8, claude-haiku-5-5]
      model: claude-opus-4-8
  - match: {}
    cli:
      enforceAvailableModels: true
'@
}

Describe 'config/validate.ps1' {
  It 'passes the real settings file' {
    $r = Invoke-Validate
    $r.ExitCode | Should -Be 0 -Because $r.Output
    $r.Output | Should -Match 'settings\.yaml is valid'
  }

  It 'stops when a fixture edit no longer matches settings.yaml' {
    { Invoke-Validate @{ 'text that is not in the file' = 'x' } } | Should -Throw '*found 0 times*'
  }

  It 'applies fixture edits to a settings.yaml with Windows line endings' {
    # Git checks out CRLF on Windows when core.autocrlf is true.
    $crlf = $script:settings -replace "`r?`n", "`r`n"
    $r = Invoke-Validate @{ "      min_tasks: 2`n" = "      min_tasks: 1`n" } -Settings $crlf
    $r.Output | Should -Match ([regex]::Escape('environments.prod.gateway.min_tasks must be at least 2'))
  }

  # Each case must fail with its own message, so a copy that fails for another reason,
  # such as a YAML error, doesn't count.
  It 'rejects <Name>' -ForEach @(
    @{
      Name    = 'a secret-like key'
      Replace = @{ "  account_name: DOT-Web-Internal`n" = "  account_name: DOT-Web-Internal`n  api_token: abc123`n" }
      Message = "'api_token: abc123' looks like a secret"
    }
    @{
      Name    = 'Production at 1 task'
      Replace = @{ "      min_tasks: 2`n" = "      min_tasks: 1`n" }
      Message = 'environments.prod.gateway.min_tasks must be at least 2 (Requirement 3.3).'
    }
    @{
      Name    = 'Production Single-AZ'
      Replace = @{ "      multi_az: true`n" = "      multi_az: false`n" }
      Message = 'environments.prod.database.multi_az must be true (Requirement 4.1).'
    }
    @{
      Name    = 'vertex_region: global'
      Replace = @{ '      vertex_region: us                  # the US' = '      vertex_region: global              # the US' }
      Message = 'Not valid gcp.vertex_region: prod: global.'
    }
    @{
      Name    = 'a model older than 4.7'
      Replace = @{ '      allowed: null                      # G4, G8: the GCP' = '      allowed: [claude-sonnet-4-5]       # G4, G8: the GCP' }
      Message = 'Not valid models: prod: claude-sonnet-4-5.'
    }
    @{
      Name    = 'a default model missing from allowed'
      Replace = @{
        '      allowed: null                      # G4, G8: the GCP' = '      allowed: [claude-opus-4-7]         # G4, G8: the GCP'
        '      default_opus: null                 # G4, G8: the opus' = '      default_opus: claude-opus-4-8      # G4, G8: the opus'
      }
      Message = 'Not valid default models: prod default_opus: claude-opus-4-8.'
    }
    @{
      Name    = 'a non-US Bedrock region'
      Replace = @{ '      region: us-east-2                  # US inference' = '      region: eu-west-1                  # US inference' }
      Message = 'Not valid bedrock settings: prod: enabled true, region eu-west-1'
    }
    @{
      Name    = 'a credential_generation below 1'
      Replace = @{ "      enhanced_monitoring_seconds: 0              # off`n      credential_generation: 1`n" = "      enhanced_monitoring_seconds: 0              # off`n      credential_generation: 0`n" }
      Message = 'database.credential_generation must be a whole number of at least 1 in: dev.'
    }
    @{
      Name    = 'a credential_generation that isn''t a whole number'
      Replace = @{ "      enhanced_monitoring_seconds: 0              # off`n      credential_generation: 1`n" = "      enhanced_monitoring_seconds: 0              # off`n      credential_generation: 1.5`n" }
      Message = 'database.credential_generation must be a whole number of at least 1 in: dev.'
    }
    @{
      Name    = 'a missing credential_generation'
      Replace = @{ "      credential_generation: 1`n    logs:`n      retention_days: 30`n    alerts:                              # each" = "    logs:`n      retention_days: 30`n    alerts:                              # each" }
      Message = 'database.credential_generation must be a whole number of at least 1 in: prod.'
    }
    @{
      Name    = 'an inspector_findings that isn''t true or false'
      Replace = @{ '      inspector_findings: false          # Production' = '      inspector_findings: "no"           # Production' }
      Message = 'alerts.inspector_findings must be true or false in: dev.'
    }
    @{
      Name    = 'a CostCenter tag'
      Replace = @{ "    ManagedBy: terraform`n" = "    ManagedBy: terraform`n    CostCenter: `"1234`"`n" }
      Message = 'Not valid project.tags keys: CostCenter,ManagedBy,Owner,Project.'
    }
    @{
      Name    = 'OIDC scopes without offline_access'
      Replace = @{ '  scopes: null                           # G8' = '  scopes: [openid, profile, email]       # G8' }
      Message = 'oidc.scopes must include openid and offline_access'
    }
    @{
      Name    = 'an allowed email domain with an @'
      Replace = @{ '  allowed_email_domains: null            # G8' = '  allowed_email_domains: ["@dot.ohio.gov"] # G8' }
      Message = 'oidc.allowed_email_domains must be bare domains'
    }
    @{
      Name    = 'a groups_claim with a space'
      Replace = @{ '  groups_claim: null                     # G8' = '  groups_claim: "my groups"              # G8' }
      Message = 'oidc.groups_claim must be a claim name'
    }
    @{
      Name    = 'a userinfo_fallback that isn''t true or false'
      Replace = @{ '  userinfo_fallback: null                # G8' = '  userinfo_fallback: "yes"               # G8' }
      Message = 'oidc.userinfo_fallback must be true or false'
    }
  ) {
    $r = Invoke-Validate $Replace
    $r.ExitCode | Should -Be 1 -Because $r.Output
    $r.Output | Should -Match ([regex]::Escape($Message))
  }

  It 'accepts the OIDC settings a GCP build could carry over' {
    # Requirement 6.9: a custom scope list, a domain list, a nested groups claim, and
    # userinfo on, as the GCP build might set them.
    $r = Invoke-Validate @{
      '  scopes: null                           # G8' = '  scopes: [openid, profile, email, offline_access, groups] # G8'
      '  allowed_email_domains: null            # G8' = '  allowed_email_domains: [dot.ohio.gov, DOT.State.OH.US] # G8'
      '  groups_claim: null                     # G8' = '  groups_claim: /resource_access/gateway/roles # G8'
      '  userinfo_fallback: null                # G8' = '  userinfo_fallback: true                # G8'
    }
    $r.ExitCode | Should -Be 0 -Because $r.Output
  }

  Context 'with config/managed-settings.yaml (task 11)' {
    It 'passes the GCP build''s policies with their models replaced and a catch-all added' {
      $r = Invoke-Validate -Managed $managed -GcpBuild $gcpBuild
      $r.ExitCode | Should -Be 0 -Because $r.Output
    }

    It 'rejects a policy''s availableModels entry older than 4.7' {
      $r = Invoke-Validate -Managed (Edit-Text $managed @{ 'availableModels: [claude-sonnet-4-8]' = 'availableModels: [claude-sonnet-4-5]' } 'managed') -GcpBuild $gcpBuild
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match ([regex]::Escape('Not valid models: managed policy 1: claude-sonnet-4-5.'))
    }

    It 'rejects an old model or default model, under code as well as cli' {
      $text = Edit-Text $managed @{
        "    cli:`n      availableModels: [claude-opus-4-8, claude-sonnet-4-8, claude-haiku-5-5]`n      model: claude-opus-4-8`n" =
        "    code:`n      availableModels: [claude-opus-4-8, claude-sonnet-4-8, claude-haiku-5-5]`n      model: claude-opus-4-1`n      env: { ANTHROPIC_DEFAULT_HAIKU_MODEL: claude-haiku-4-5 }`n"
      } 'managed'
      $r = Invoke-Validate -Managed $text -GcpBuild $gcpBuild
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match ([regex]::Escape('Not valid models: managed policy 2: claude-haiku-4-5; managed policy 2: claude-opus-4-1.'))
    }

    It 'accepts the aliases opus, sonnet, haiku, and fable, which resolve to checked models, and no other alias' {
      $aliases = Edit-Text $managed @{
        "      availableModels: [claude-opus-4-8, claude-sonnet-4-8, claude-haiku-5-5]`n      model: claude-opus-4-8`n" =
        "      availableModels: [opus, sonnet, haiku, fable]`n      model: sonnet`n"
      } 'managed'
      $r = Invoke-Validate -Managed $aliases -GcpBuild $gcpBuild
      $r.ExitCode | Should -Be 0 -Because $r.Output
      $r = Invoke-Validate -Managed ($aliases.Replace('model: sonnet', 'model: opusplan')) -GcpBuild $gcpBuild
      $r.Output | Should -Match ([regex]::Escape('Not valid models: managed policy 2: opusplan.'))
    }

    It 'rejects policies with no match: {} catch-all' {
      $r = Invoke-Validate -Managed (Edit-Text $managed @{ "`n  - match: {}`n    cli:`n      enforceAvailableModels: true" = '' } 'managed') -GcpBuild $gcpBuild
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match ([regex]::Escape('managed-settings.yaml has no match: {} catch-all policy.'))
    }

    It 'rejects a catch-all that isn''t the last policy, which would hide every policy after it' {
      $text = Edit-Text $managed ([ordered] @{
        "`n  - match: {}`n    cli:`n      enforceAvailableModels: true" = ''
        "policies:`n" = "policies:`n  - match: {}`n    cli:`n      enforceAvailableModels: true`n"
      }) 'managed'
      $r = Invoke-Validate -Managed $text -GcpBuild $gcpBuild
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match ([regex]::Escape("managed-settings.yaml's match: {} catch-all must be the last policy, and the only one, because the gateway uses the first policy a developer matches. It's policy 1 of 3."))
    }

    It 'rejects a catch-all that doesn''t set enforceAvailableModels: true' {
      $r = Invoke-Validate -Managed (Edit-Text $managed @{ 'enforceAvailableModels: true' = 'enforceAvailableModels: false' } 'managed') -GcpBuild $gcpBuild
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match ([regex]::Escape("managed-settings.yaml's match: {} catch-all must set enforceAvailableModels: true (Requirement 5.10)."))
    }

    It 'rejects managed-settings.yaml without the GCP build''s copy next to it' {
      $r = Invoke-Validate -Managed $managed
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match ([regex]::Escape("managed-settings.yaml needs managed-settings.gcp-build.yaml next to it: the GCP build's managed block, copied unchanged."))
    }

    It 'rejects an added catch-all that sets more than enforceAvailableModels and the default-model and content-logging env values, naming each extra key' {
      $text = Edit-Text $managed @{
        "      enforceAvailableModels: true" = (
          "      enforceAvailableModels: true`n      availableModels: [claude-opus-4-8]`n      permissions: { allow: [Bash] }`n" +
          "      env: { ANTHROPIC_DEFAULT_OPUS_MODEL: claude-opus-4-8, OTEL_LOG_USER_PROMPTS: `"0`", DISABLE_TELEMETRY: `"1`" }`n" +
          "    desktop: {}")
      } 'managed'
      $r = Invoke-Validate -Managed $text -GcpBuild $gcpBuild
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match ([regex]::Escape(
          "managed-settings.yaml's match: {} catch-all was added, because the GCP build has none, so it must set only enforceAvailableModels, " +
          'and in env only the ANTHROPIC_DEFAULT_*_MODEL and OTEL_LOG_* values (Requirement 5.13). It also sets: cli.availableModels, ' +
          'cli.env.DISABLE_TELEMETRY, cli.permissions, desktop.'))
    }

    It 'keeps the GCP build''s own catch-all as it is, whatever it sets (Requirement 6.5)' {
      $own = "`n  - match: {}`n    cli:`n      availableModels: [claude-sonnet-4-5]`n      permissions: { deny: [`"WebFetch`"] }"
      $r = Invoke-Validate -Managed (Edit-Text $managed @{ "`n  - match: {}`n    cli:`n      enforceAvailableModels: true" = $own.Replace('claude-sonnet-4-5', 'claude-sonnet-4-8') + "`n      enforceAvailableModels: true" } 'managed') -GcpBuild ($gcpBuild + $own)
      $r.ExitCode | Should -Be 0 -Because $r.Output
    }

    It 'lists managed-settings.yaml as pending until it exists, and still passes' {
      $r = Invoke-Validate
      $r.ExitCode | Should -Be 0 -Because $r.Output
      $r.Output | Should -Match ([regex]::Escape("PENDING managed-settings.yaml doesn't exist yet."))
    }
  }

  It 'accepts "" for each OIDC setting the GCP build doesn''t set' {
    $r = Invoke-Validate @{
      '  scopes: null                           # G8' = '  scopes: ""                             # G8'
      '  allowed_email_domains: null            # G8' = '  allowed_email_domains: ""              # G8'
      '  groups_claim: null                     # G8' = '  groups_claim: ""                       # G8'
      '  userinfo_fallback: null                # G8' = '  userinfo_fallback: ""                  # G8'
    }
    $r.ExitCode | Should -Be 0 -Because $r.Output
  }
}
