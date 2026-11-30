# Promotes an image digest that passed verification in Development: checks Inspector's
# scan and findings for it (Requirement 8.13), then adds a prod-<yyyymmdd>-<n> tag to the
# same digest (design: Release process, step 4). The digest then goes into
# environments.prod.gateway in config/settings.yaml.
#
# It refuses the digest while:
#   - Inspector hasn't finished scanning it (scan status not ACTIVE with reason SUCCESSFUL),
#     or no longer monitors it (INACTIVE). An expired image's findings are closed, so it's
#     rebuilt and tested again instead.
#   - it has an active Critical or High finding, unless that finding's ID is passed with
#     -AcceptFinding and CHANGELOG.md has an exception for it that hasn't expired. The
#     exception is one line:
#       - Finding exception: <finding ID>, expires <yyyy-mm-dd>: <reason>
#     The finding ID is the last part of the Inspector finding ARN, which this script
#     lists. It belongs to this digest only, so a rebuilt image needs new exceptions. An
#     exception counts through the end of its expiry date.
# Untriaged findings, which Inspector hasn't scored yet, are listed as warnings.
#
# A digest that already has a prod-* tag is checked again but gets no second tag.
#
# Usage:  .\images\promote.ps1 -Repository claude-gateway-token-refresher -Digest sha256:<64 hex>
#         [-AcceptFinding <finding ID>, ...] [-WhatIf]
# Exit code 0 when the digest is promoted (or, with -WhatIf, would be), otherwise 1.
[CmdletBinding(SupportsShouldProcess)]
param(
  [Parameter(Mandatory)] [string] $Repository,
  [Parameter(Mandatory)] [string] $Digest,
  [string[]] $AcceptFinding = @(),
  # For tests: copies of the settings file and changelog to read instead.
  [string] $SettingsPath = (Join-Path $PSScriptRoot '..\config\settings.yaml'),
  [string] $ChangelogPath = (Join-Path $PSScriptRoot '..\CHANGELOG.md')
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
Import-Module (Join-Path $root 'images\ImageTags.psm1') -Force
Import-Module (Join-Path $root 'images\Findings.psm1') -Force

function Stop-Promotion([string] $Message) {
  "FAIL $Message"
  exit 1
}

# Runs aws and returns its JSON output as objects, or stops with $Failure and AWS's message.
function Invoke-AwsJson([string] $Failure, [string[]] $Arguments) {
  $raw = aws @Arguments @awsArgs 2>&1
  if ($LASTEXITCODE -ne 0) { Stop-Promotion "$Failure AWS said: $(($raw | ForEach-Object { "$_" }) -join ' ')" }
  ($raw | ForEach-Object { "$_" }) -join "`n" | ConvertFrom-Json
}

# Every check that needs no AWS call comes first.
$s = Read-Settings -Path $SettingsPath
$repositories = @($s.project.name, "$($s.project.name)-token-refresher")
if ($Repository -notin $repositories) { Stop-Promotion "-Repository must be one of: $($repositories -join ', ')." }
if ($Digest -notmatch '^sha256:[0-9a-f]{64}$') { Stop-Promotion "-Digest must be sha256: and 64 lowercase hex characters, not '$Digest'." }
if (-not (Test-Path $ChangelogPath)) { Stop-Promotion "CHANGELOG.md, which holds finding exceptions, isn't at $ChangelogPath." }

if (-not $env:AWS_CONFIG_FILE) { $env:AWS_CONFIG_FILE = Join-Path $root '.aws\config' }
$region = $s.aws.region
$awsArgs = @('--profile', $s.aws.sso_profile, '--region', $region, '--no-cli-pager', '--output', 'json')
$image = "${Repository}@$Digest"

# 1. The digest is in the repository.
$raw = aws ecr describe-images --repository-name $Repository --image-ids "imageDigest=$Digest" --query 'imageDetails[0].imageTags' @awsArgs 2>&1
if ($LASTEXITCODE -ne 0) {
  $said = ($raw | ForEach-Object { "$_" }) -join ' '
  if ($said -match 'ImageNotFoundException') { Stop-Promotion "$Digest isn't in $Repository." }
  Stop-Promotion "couldn't read $image. Sign in with aws sso login --profile $($s.aws.sso_profile). AWS said: $said"
}
$tags = @(($raw | ForEach-Object { "$_" }) -join "`n" | ConvertFrom-Json | Where-Object { $_ })

# 2. Inspector has finished scanning the digest and still monitors it.
$resource = "arn:aws:ecr:${region}:$($s.aws.account_id):repository/$Repository/$Digest"
$filter = @{ resourceId = @(@{ comparison = 'EQUALS'; value = $resource }) } | ConvertTo-Json -Depth 5 -Compress
$coverage = @(Invoke-AwsJson "couldn't read Inspector's scan status for $image." @(
    'inspector2', 'list-coverage', '--filter-criteria', $filter, '--query', 'coveredResources[].scanStatus') | Where-Object { $_ })
if ($coverage.Count -eq 0) {
  Stop-Promotion "Inspector has no scan record for $image. It scans an image within minutes of its push; try again shortly."
}
$scan = $coverage[0]
if ($scan.statusCode -ne 'ACTIVE') {
  Stop-Promotion ("Inspector no longer monitors $image ($($scan.statusCode), $($scan.reason)), and it has closed the image's " +
    'findings, so they prove nothing. Rebuild the image with its build.ps1, verify the new digest in Development, and promote that.')
}
if ($scan.reason -ne 'SUCCESSFUL') {
  Stop-Promotion "Inspector hasn't finished scanning $image ($($scan.statusCode), $($scan.reason)). Try again in a few minutes."
}
"PASS Inspector's scan of $image is current ($($scan.statusCode), $($scan.reason))."

# 3. Active Critical and High findings, unless each is accepted. Untriaged ones are shown.
$filter = @{
  ecrImageHash           = @(@{ comparison = 'EQUALS'; value = $Digest })
  ecrImageRepositoryName = @(@{ comparison = 'EQUALS'; value = $Repository })
  findingStatus          = @(@{ comparison = 'EQUALS'; value = 'ACTIVE' })
  severity               = @('CRITICAL', 'HIGH', 'UNTRIAGED' | ForEach-Object { @{ comparison = 'EQUALS'; value = $_ } })
} | ConvertTo-Json -Depth 5 -Compress
$findings = @(Invoke-AwsJson "couldn't read Inspector's findings for $image." @(
    'inspector2', 'list-findings', '--filter-criteria', $filter,
    '--query', 'findings[].{Arn:findingArn,Severity:severity,Title:title,Vulnerability:packageVulnerabilityDetails.vulnerabilityId}') |
  Where-Object { $_ } | ForEach-Object { $_ | Add-Member -PassThru Id (($_.Arn -split '/')[-1]) })
$describe = { param($f) "$($f.Id)  $($f.Severity)  $($f.Vulnerability)  $($f.Title)" }

foreach ($f in $findings | Where-Object Severity -eq 'UNTRIAGED') {
  "WARN untriaged finding $(& $describe $f): Inspector hasn't scored it yet, so it doesn't block promotion. Check it before going on."
}

$exceptions = @(Read-FindingException (Get-Content -Raw $ChangelogPath))

$blocking = @($findings | Where-Object Severity -in 'CRITICAL', 'HIGH')
$decisions = @(Resolve-Finding -Finding $blocking -Exception $exceptions -AcceptFinding $AcceptFinding -Today (Get-Date))
foreach ($id in $AcceptFinding | Where-Object { $_ -notin $blocking.Id }) {
  "WARN $id isn't an active Critical or High finding on $image, so -AcceptFinding $id does nothing."
}
foreach ($d in $decisions | Where-Object Accepted) { "ACCEPTED $(& $describe $d.Finding), excepted until $($d.ExceptedUntil)" }
$refused = @($decisions | Where-Object { -not $_.Accepted })
if ($refused.Count -gt 0) {
  "FAIL $($refused.Count) active Critical or High findings on $image block the promotion:"
  foreach ($d in $refused) { "  $(& $describe $d.Finding): $($d.Problems -join '; ')" }
  'To accept a finding, add this line to CHANGELOG.md and pass -AcceptFinding <finding ID>:'
  '  - Finding exception: <finding ID>, expires <yyyy-mm-dd>: <reason>'
  exit 1
}
"PASS no active Critical or High finding blocks $image."

# 4. The prod-* tag, unless the digest already has one.
$prodTags = @($tags | Where-Object { $_ -like 'prod-*' })
if ($prodTags.Count -gt 0) {
  "Already promoted: $image is tagged $($prodTags -join ', '). No tag was added."
  exit 0
}
$allTags = @(Invoke-AwsJson "couldn't list the tags in $Repository." @(
    'ecr', 'list-images', '--repository-name', $Repository, '--filter', 'tagStatus=TAGGED', '--query', 'imageIds[].imageTag'))
$tag = Get-NextImageTag -Prefix "prod-$(Get-Date -Format yyyyMMdd)" -ExistingTags $allTags
if (-not $PSCmdlet.ShouldProcess($image, "add the tag $tag")) {
  "Every check passed. -WhatIf was given, so no tag was added; it would be ${Repository}:$tag."
  exit 0
}

# ECR adds a tag by storing the same manifest again under it. --image-digest makes ECR
# refuse the tag unless the manifest is this digest's, so no other image can be tagged.
$stored = Invoke-AwsJson "couldn't read the manifest of $image." @(
  'ecr', 'batch-get-image', '--repository-name', $Repository, '--image-ids', "imageDigest=$Digest",
  '--query', 'images[0].{Manifest:imageManifest,MediaType:imageManifestMediaType}')
if (-not $stored.Manifest) { Stop-Promotion "ECR returned no manifest for $image." }
$manifestFile = Join-Path ([IO.Path]::GetTempPath()) "promote-manifest-$PID-$([guid]::NewGuid().ToString('N')).json"
try {
  [IO.File]::WriteAllText($manifestFile, $stored.Manifest, [Text.UTF8Encoding]::new($false))
  $null = Invoke-AwsJson "couldn't add the tag $tag to $image." @(
    'ecr', 'put-image', '--repository-name', $Repository, '--image-tag', $tag, '--image-digest', $Digest,
    '--image-manifest', "file://$manifestFile", '--image-manifest-media-type', $stored.MediaType)
} finally {
  Remove-Item $manifestFile -ErrorAction SilentlyContinue
}

$setting = if ($Repository -eq $s.project.name) { 'gateway_image_digest' } else { 'refresher_image_digest' }
''
"Promoted $image as ${Repository}:$tag."
"Next: set environments.prod.gateway.$setting to `"$Digest`" in config/settings.yaml, then run .\config\validate.ps1."
exit 0
