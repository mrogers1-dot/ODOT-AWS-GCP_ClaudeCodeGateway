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
    New-Expected 'handoff-dns.md' 'an environment''s hostname' ($envs | ForEach-Object { $s.environments.$_.hostname })
    New-Expected 'handoff-dns.md' 'the internal DNS server the load balancer CNAMEs go on' 'DOTADS06'
    New-Expected 'handoff-dns.md' 'a public DNS server the validation records go on' 'NS11', 'NS12'
    New-Expected 'handoff-dns.md' 'the Terraform output each value comes from' 'alb_dns_name', 'acm_validation_records'
    # The follow-up emails go to the same teams, about the same open items.
    New-Expected 'handoff-gcp-followup.md' 'an open question for the GCP team' 'G1', 'G2', 'G3', 'G4', 'G8', 'G9'
    New-Expected 'handoff-gcp-followup.md' 'the issuer the org policy must allow' $issuer
    New-Expected 'handoff-netops-followup.md' 'the request' 'N3'
    New-Expected 'handoff-netops-followup.md' 'the attachment whose traffic gets no reply' $attachment
    New-Expected 'handoff-netops-followup.md' 'the block that must reach the internet' $s.network.vpc_cidr
  )

  # The DNS document's hostnames, for its own checks below.
  $dnsHostnames = @($envs | ForEach-Object { $s.environments.$_.hostname })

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

# dot.state.oh.us has an internal copy, on the AD DNS servers, and a separate public copy,
# on NS11 and NS12. The load balancer CNAMEs belong only in the internal copy: they point
# at private addresses. The certificate validation records belong only in the public copy,
# because ACM checks them from the internet.
Describe 'handoff-dns.md' -ForEach @(@{ Hostnames = $dnsHostnames; Project = $s.project.name; Region = $s.aws.region }) {
  BeforeAll {
    $script:dns = Get-Doc 'handoff-dns.md'
    # The text of each level-2 section whose heading matches $Heading.
    function Get-Section([string] $Heading) {
      @([regex]::Matches($dns, '(?ms)^## [^\r\n]*' + $Heading + '[^\r\n]*\r?\n(.*?)(?=^## |\z)') | ForEach-Object { $_.Groups[1].Value }) -join "`n"
    }
  }

  It 'puts the validation records, and not the load balancer CNAMEs, in its section for the public server' {
    $public = Get-Section 'NS11'
    $public | Should -Match 'acm_validation_records'
    $public | Should -Not -Match 'alb_dns_name'
  }

  It 'puts the load balancer CNAMEs, and not the validation records, in its section for the internal server' {
    $internal = Get-Section 'DOTADS06'
    $internal | Should -Match 'alb_dns_name'
    $internal | Should -Not -Match 'acm_validation_records'
  }

  It 'creates the load balancers early with exactly the targets the gateway module test plans with every pending setting null' {
    # infra/modules/gateway/tests/inputs.tftest.hcl proves these plan while the GCP and IdP
    # settings are null, so the document may target only what that test targets.
    $hcl = (Get-Content -Raw (Join-Path $PSScriptRoot '..\infra\modules\gateway\tests\inputs.tftest.hcl')) -replace '(?m)^\s*#.*$', ''
    $run = [regex]::Match($hcl, '(?s)run\s+"load_balancer_plans_with_pending_values"\s*\{.*?target\s*=\s*\[(?<items>.*?)\]').Groups['items'].Value
    $tested = @($run -split '[,\s]+' | Where-Object { $_ } | ForEach-Object { "module.gateway.$_" } | Sort-Object)
    $tested.Count | Should -BeGreaterThan 0 -Because 'inputs.tftest.hcl must have the run load_balancer_plans_with_pending_values'
    $block = @([regex]::Matches($dns, '(?s)```powershell\r?\n(.*?)```') | ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -match 'aws_lb_listener\.https' })
    $block.Count | Should -Be 1 -Because 'the document must have one command that creates the load balancer early'
    $block[0] | Should -Match 'terraform -chdir=infra\\envs\\dev apply'
    @([regex]::Matches($block[0], '-target=(\S+)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object) | Should -Be $tested
  }

  It 'gives each environment exactly one load balancer DNS name' {
    # A leftover example name next to the real one would be created as written.
    foreach ($e in 'dev', 'prod') {
      $names = @([regex]::Matches($dns, "internal-$Project-$e-alb-\d+\.$Region\.elb\.amazonaws\.com") | ForEach-Object Value | Sort-Object -Unique)
      $names.Count | Should -Be 1 -Because "the document must give $e's load balancer DNS name, and only it: $($names -join ', ')"
    }
  }
  It 'gives each hostname exactly one validation record, and the two records different values' {
    # A leftover example value next to the real one would be created as written.
    foreach ($h in $Hostnames) {
      $names = @([regex]::Matches($dns, '_[0-9a-f]+\.' + [regex]::Escape($h)) | ForEach-Object Value | Sort-Object -Unique)
      $names -join ', ' | Should -Match '^_[0-9a-f]{32}\.' -Because "the document must give $h's validation record name"
      $names.Count | Should -Be 1 -Because "$h has one validation record, so the document must name only it: $($names -join ', ')"
    }
    $values = @([regex]::Matches($dns, '_[0-9a-f]{32}\.[a-z]+\.acm-validations\.aws') | ForEach-Object Value | Sort-Object -Unique)
    $values.Count | Should -Be $Hostnames.Count -Because "each certificate has its own validation value: $($values -join ', ')"
  }

  It 'names nothing under internal.dot.state.oh.us but the hostnames and their validation records' {
    $names = @([regex]::Matches($dns, '[\w.-]*internal\.dot\.state\.oh\.us') | ForEach-Object { $_.Value.TrimStart('.') } | Sort-Object -Unique)
    $names.Count | Should -BeGreaterThan 0
    $wrong = @($names | Where-Object {
        $n = $_
        $n -ne 'internal.dot.state.oh.us' -and $n -notin $Hostnames -and
        -not ($Hostnames | Where-Object { $n -match ('^_[0-9a-f]+\.' + [regex]::Escape($_) + '$') })
      })
    $wrong -join ', ' | Should -Be '' -Because 'a mistyped name would be created as written'
  }
}
