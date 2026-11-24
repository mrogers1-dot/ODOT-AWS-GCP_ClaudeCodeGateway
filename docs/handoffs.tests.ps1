# Checks that the handoff documents carry the values other teams act on, and that those
# values match config/settings.yaml and the requirements. The documents leave this
# repository by email, so a stale value would be acted on outside our control.
#
# References to closed questions are checked separately, by check-question-refs.ps1.
# Run with .\test.ps1 at the repository root.

BeforeDiscovery {
  $root = Split-Path $PSScriptRoot -Parent

  # Reads settings.yaml with Terraform's YAML parser, the same one the stacks use.
  $console = Join-Path ([IO.Path]::GetTempPath()) "handoffs-tests-$PID"
  New-Item -ItemType Directory -Force $console | Out-Null
  $path = (Join-Path $root 'config\settings.yaml') -replace '\\', '/'
  $raw = "jsonencode(yamldecode(file(`"$path`")))" | terraform "-chdir=$console" console 2>&1
  Remove-Item -Recurse -Force $console
  if ($LASTEXITCODE -ne 0) { throw "terraform console couldn't read settings.yaml: $raw" }
  $s = (($raw | Out-String).Trim() | ConvertFrom-Json) | ConvertFrom-Json

  # The account's outbound federation issuer, recorded once in the requirements.
  $req = Get-Content -Raw (Join-Path $root '.kiro\specs\claude-gateway-aws\requirements.md')
  $issuers = @([regex]::Matches($req, 'https://[0-9a-f-]+\.tokens\.sts\.global\.api\.aws') | ForEach-Object Value | Sort-Object -Unique)
  if ($issuers.Count -ne 1) { throw "requirements.md names $($issuers.Count) different issuer URLs; expected one." }
  $issuer = $issuers[0]

  $envs = 'prod', 'dev'
  $roleArns = $envs | ForEach-Object { "arn:aws:iam::$($s.aws.account_id):role/$($s.project.name)-$_-task" }
  $providers = $envs | ForEach-Object { $s.environments.$_.gcp.workload_identity_provider_id }
  # The gateway's OIDC callback is <Public URL>/oauth/callback (Requirements 6.1 and 6.2).
  $redirects = $envs | ForEach-Object { "https://$($s.environments.$_.hostname)/oauth/callback" }
  $pool = $s.gcp.workload_identity_pool_id

  # What each document must carry.
  function New-Expected([string] $Doc, [string] $Why, [string[]] $Values) {
    foreach ($v in $Values) { @{ Doc = $Doc; Value = $v; Why = $Why } }
  }
  $carries = @(
    New-Expected 'handoff-gcp.md' 'the issuer the providers trust' $issuer
    New-Expected 'handoff-gcp.md' 'the pool ID' $pool
    New-Expected 'handoff-gcp.md' 'a task role ARN, the only subject a provider accepts' $roleArns
    New-Expected 'handoff-gcp.md' 'a workload identity provider ID' $providers
    New-Expected 'handoff-gcp.md' 'the only Vertex AI role' 'roles/aiplatform.user'
    New-Expected 'handoff-gcp.md' 'an open question for the GCP team' 'G1', 'G2', 'G3', 'G4', 'G8', 'G9'
    New-Expected 'handoff-idp.md' 'a redirect URI' $redirects
    New-Expected 'handoff-idp.md' 'the refresh token scope' 'offline_access'
    New-Expected 'handoff-idp.md' 'an open question for the IdP administrators' 'G8', 'G9'
  )

  # Every value of these kinds in any handoff document must be an allowed one, so a
  # mistyped ARN or URL can't sit next to the correct one. The gcloud commands use
  # ${ENV} in place of prod or dev.
  $q = '[^\s`''"()<>]'   # a character that can be part of a URL or ID in Markdown
  $kinds = @(
    @{ Kind = 'issuer URLs'; Pattern = "https://$q*\.tokens\.sts\.global\.api\.aws$q*"; Allowed = @($issuer) }
    @{ Kind = 'IAM role ARNs'; Pattern = 'arn:aws:iam::[0-9]*:role/[\w+=,.@${}-]*'
      Allowed = @($roleArns) + "arn:aws:iam::$($s.aws.account_id):role/$($s.project.name)-`${ENV}-task" }
    @{ Kind = 'redirect URIs'; Pattern = "https://$q+/oauth/callback"; Allowed = @($redirects) }
    @{ Kind = 'Google roles'; Pattern = '\broles/[\w.]+'; Allowed = @('roles/aiplatform.user', 'roles/iam.workloadIdentityUser') }
    @{ Kind = 'pool IDs'; Pattern = "(?<=workloadIdentityPools/|--workload-identity-pool=)[^/\s``'`"]+"; Allowed = @($pool) }
  )
  $docChecks = foreach ($doc in Get-ChildItem $PSScriptRoot -Filter 'handoff-*.md') {
    foreach ($k in $kinds) { $k + @{ Doc = $doc.Name } }
  }
}

BeforeAll {
  function Get-Doc([string] $Name) {
    $path = Join-Path $PSScriptRoot $Name
    if (Test-Path $path) { [string] (Get-Content -Raw $path) } else { '' }
  }

  # Matches a value only as a whole token, so claude-gateway-prod isn't found inside
  # arn:...:role/claude-gateway-prod-task, and G1 isn't found inside G10.
  function Get-TokenPattern([string] $Value) { '(?<![\w/-])' + [regex]::Escape($Value) + '(?![\w-])' }
}

Describe 'handoff documents' {
  It '<Doc> carries <Value> (<Why>)' -ForEach $carries {
    Get-Doc $Doc | Should -Match (Get-TokenPattern $Value) -Because "the reader needs $Why"
  }

  It '<Doc> names only the expected <Kind>' -ForEach $docChecks {
    $found = @([regex]::Matches((Get-Doc $Doc), $Pattern) | ForEach-Object Value | Sort-Object -Unique)
    $wrong = @($found | Where-Object { $Allowed -notcontains $_ })
    $wrong -join ', ' | Should -Be '' -Because "every one of the $Kind in $Doc must match the settings file and the requirements"
  }
}
