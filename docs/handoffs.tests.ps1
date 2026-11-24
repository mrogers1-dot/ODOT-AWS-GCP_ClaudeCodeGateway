# Checks that the handoff documents carry the values other teams act on, and that those
# values match config/settings.yaml and the requirements. The documents leave this
# repository by email, so a stale value would be acted on outside our control.
#
# References to closed questions are checked separately, by check-question-refs.ps1.
# Run with .\test.ps1 at the repository root.

BeforeDiscovery {
  $root = Split-Path $PSScriptRoot -Parent

  # Reads settings.yaml with Terraform's YAML parser, the same one the stacks use.
  Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
  $s = Read-Settings

  # The account's outbound federation issuer, recorded once in the requirements.
  $req = Get-Content -Raw (Join-Path $root '.kiro\specs\claude-gateway-aws\requirements.md')
  $issuers = @([regex]::Matches($req, 'https://[0-9a-f-]+\.tokens\.sts\.global\.api\.aws') | ForEach-Object Value | Sort-Object -Unique)
  if ($issuers.Count -ne 1) { throw "requirements.md names $($issuers.Count) different issuer URLs; expected one." }
  $issuer = $issuers[0]

  # The Transit Gateway attachment the network stack created, recorded in the requirements.
  $attachments = @([regex]::Matches($req, '\btgw-attach-[0-9a-f]{8,}') | ForEach-Object Value | Sort-Object -Unique)
  if ($attachments.Count -ne 1) { throw "requirements.md names $($attachments.Count) different Transit Gateway attachments; expected one." }
  $attachment = $attachments[0]

  $envs = 'prod', 'dev'
  $roleArns = $envs | ForEach-Object { "arn:aws:iam::$($s.aws.account_id):role/$($s.project.name)-$_-task" }
  $providers = $envs | ForEach-Object { $s.environments.$_.gcp.workload_identity_provider_id }
  # The gateway's OIDC callback is <Public URL>/oauth/callback (Requirements 6.1 and 6.2).
  $redirects = $envs | ForEach-Object { "https://$($s.environments.$_.hostname)/oauth/callback" }
  $pool = $s.gcp.workload_identity_pool_id
  $tgwSubnets = $s.network.availability_zones | ForEach-Object { $_.subnets.tgw }
  $networkCidrs = @($s.network.vpc_cidr) + ($s.network.availability_zones | ForEach-Object { $_.cidr; $_.subnets.PSObject.Properties.Value })

  # The design's Egress table goes to DOT Netops with the request, row for row.
  $design = Get-Content -Raw (Join-Path $root '.kiro\specs\claude-gateway-aws\design.md')
  $egress = [regex]::Match($design, '(?ms)^### Egress\r?\n(.*?)^#{2,3} ').Groups[1].Value
  $egressRows = @($egress -split '\r?\n' | Where-Object { $_ -match '^\| ' -and $_ -notmatch '^\| (Host|-) \|' })
  if ($egressRows.Count -eq 0) { throw "design.md's Egress section has no table rows." }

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
    New-Expected 'handoff-netops.md' 'the attachment to associate and propagate' $attachment
    New-Expected 'handoff-netops.md' 'the account that owns the attachment' $s.aws.account_id
    New-Expected 'handoff-netops.md' 'the block to propagate' $s.network.vpc_cidr
    New-Expected 'handoff-netops.md' 'an attachment subnet' $tgwSubnets
    New-Expected 'handoff-netops.md' 'the Transit Gateway' $s.netops.transit_gateway_id
    New-Expected 'handoff-netops.md' 'the state network prefix list the load balancer subnets route to the Transit Gateway' $s.netops.state_network_prefix_list_id
    New-Expected 'handoff-netops.md' 'the request' 'N3'
    New-Expected 'handoff-netops.md' 'a row of the design''s Egress table' $egressRows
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
    # AWS IDs and address blocks: ours from the settings file, DOT Netops' from the
    # requirements' confirmed environment.
    @{ Kind = 'Transit Gateway attachment IDs'; Pattern = '\btgw-attach-[0-9a-f]{8,}'; Allowed = @($attachment) }
    @{ Kind = 'Transit Gateway IDs'; Pattern = '\btgw-(?!attach-)[0-9a-f]{8,}'; Allowed = @($s.netops.transit_gateway_id) }
    @{ Kind = 'VPC IDs'; Pattern = '\bvpc-[0-9a-f]{8,}'; Allowed = @([regex]::Matches($req, '\bvpc-[0-9a-f]{8,}') | ForEach-Object Value) }
    @{ Kind = 'prefix list IDs'; Pattern = '\bpl-[0-9a-f]{8,}'; Allowed = @([regex]::Matches($req, '\bpl-[0-9a-f]{8,}') | ForEach-Object Value) }
    @{ Kind = 'CIDR blocks'; Pattern = '\b\d{1,3}(?:\.\d{1,3}){3}/\d{1,2}\b'
      Allowed = $networkCidrs + ([regex]::Matches($req, '\b\d{1,3}(?:\.\d{1,3}){3}/\d{1,2}\b') | ForEach-Object Value) }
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
