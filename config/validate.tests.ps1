# Pins config/validate.ps1's current behavior, so later edits to the script can't quietly
# change it. Each case runs the real script on a copy of settings.yaml in a temporary
# folder. Run with .\test.ps1 at the repository root.

BeforeAll {
  $script:validate = Join-Path $PSScriptRoot 'validate.ps1'
  $script:settings = Get-Content -Raw (Join-Path $PSScriptRoot 'settings.yaml')

  # Runs validate.ps1 on a copy of settings.yaml in which each key of $Replace is replaced
  # by its value, and returns the exit code and the output. Each key must appear exactly
  # once, so a change to settings.yaml can't leave a case testing an unchanged file.
  function Invoke-Validate([System.Collections.IDictionary] $Replace = @{}, [string] $Settings = $script:settings) {
    # Fixture text uses LF line endings, so the copy does too, however Git checked it out.
    $text = $Settings -replace "`r`n", "`n"
    foreach ($old in $Replace.Keys) {
      $count = ([regex]::Matches($text, [regex]::Escape($old))).Count
      if ($count -ne 1) { throw "Fixture text '$old' found $count times in settings.yaml; expected once." }
      $text = $text.Replace($old, $Replace[$old])
    }
    $path = Join-Path $TestDrive 'settings.yaml'
    Set-Content -Path $path -Value $text -NoNewline
    $output = & $script:validate -Path $path *>&1 | Out-String
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
  }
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
