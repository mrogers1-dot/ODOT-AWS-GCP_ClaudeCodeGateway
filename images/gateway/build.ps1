# Builds the gateway image for linux/amd64 (task 8, design: Container images), pushes it
# to the shared ECR repository with a <Claude Code version>-<yyyymmdd>-<n> tag, and prints
# its digest, which then goes into environments.dev.gateway.gateway_image_digest.
#
#   1. images.claude_code_version must be a pinned release, at least 2.1.295.
#   2. The release's manifest.json must carry a good signature by Anthropic's release key,
#      claude-code.asc here, whose fingerprint Release.psm1 pins, and the linux-x64 binary
#      must match the checksum it lists. A verified binary is kept in .tools\claude-code,
#      so each version downloads once.
#   3. The RDS CA bundle is downloaded fresh and must hold PEM certificates.
#   4. Docker builds from a folder holding only the Dockerfile, the binary, and the bundle.
#
# Needs a running Docker engine, gpg (Git for Windows has it), the internet, and, to push,
# an AWS sign-in for the project's profile:
#   $env:AWS_CONFIG_FILE = "$PWD\.aws\config"
#   aws sso login --profile dot-web-internal
#
# Usage:  .\images\gateway\build.ps1           builds and pushes
#         .\images\gateway\build.ps1 -NoPush   builds claude-gateway:<version>-local only
# Exit code 0 when the image is built (and pushed), otherwise 1.
param(
  # For tests: a copy of the settings file to read instead of config/settings.yaml.
  [string] $SettingsPath = (Join-Path $PSScriptRoot '..\..\config\settings.yaml'),
  # Where Claude Code releases are published. Tests use a file: URL to a local copy.
  [string] $ReleaseBaseUrl = 'https://downloads.claude.ai/claude-code-releases',
  # Where verified releases are kept between builds, so each version downloads once.
  [string] $CacheDir = (Join-Path $PSScriptRoot '..\..\.tools\claude-code'),
  # The RDS CA bundle, downloaded fresh at each build (design: Container images).
  [string] $RdsBundleUrl = 'https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem',
  # Build the image locally as claude-gateway:<version>-local, and push nothing. Needs no
  # AWS sign-in. The image tests use it.
  [switch] $NoPush
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Release.psm1') -Force
Import-Module (Join-Path $root 'images\EcrPublish.psm1') -Force

function Stop-Build([string] $Message) {
  "FAIL $Message"
  exit 1
}

$s = Read-Settings -Path $SettingsPath
$version = [string] $s.images.claude_code_version
if (-not $version) {
  Stop-Build 'images.claude_code_version is null. Set it to the Claude Code version the GCP build pins (G8).'
}
# The newest gateway feature the design uses arrived in 2.1.295.
$minimum = [version] '2.1.295'
if ($version -notmatch '^\d+\.\d+\.\d+$' -or [version] $version -lt $minimum) {
  Stop-Build "images.claude_code_version must be a pinned Claude Code version, at least $minimum, not '$version'."
}

# The release, verified before anything is kept: the manifest's signature, then the
# binary's checksum against it (Claude Code docs, Setup: Binary integrity and code signing).
$work = Join-Path ([IO.Path]::GetTempPath()) "gateway-build-$PID-$([guid]::NewGuid().ToString('N'))"
try {
  New-Item -ItemType Directory $work | Out-Null
  $manifest = Join-Path $work 'manifest.json'
  $signature = Join-Path $work 'manifest.json.sig'
  try {
    Save-ReleaseFile -BaseUrl $ReleaseBaseUrl -RelativePath "$version/manifest.json" -Destination $manifest
    Save-ReleaseFile -BaseUrl $ReleaseBaseUrl -RelativePath "$version/manifest.json.sig" -Destination $signature
  } catch {
    Stop-Build "couldn't download the $version manifest and its signature from $ReleaseBaseUrl`: $($_.Exception.Message)"
  }
  $check = Test-ManifestSignature -ManifestPath $manifest -SignaturePath $signature -KeyPath (Join-Path $PSScriptRoot 'claude-code.asc')
  if (-not $check.Valid) { Stop-Build "the $version manifest isn't signed by Anthropic's release key: $($check.Detail)" }
  $platform = 'linux-x64'
  try { $listed = Get-ReleasePlatform -ManifestPath $manifest -Platform $platform } catch { Stop-Build $_.Exception.Message }
  if ($listed.Version -ne $version) { Stop-Build "the manifest at $version is for version $($listed.Version)." }

  # A cached binary is used only while its checksum still matches the signed manifest.
  $cached = Join-Path $CacheDir "$version\$platform\claude"
  $sha256 = { param($path) (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() }
  if ((Test-Path $cached) -and (& $sha256 $cached) -eq $listed.Checksum) {
    "Using the verified $version $platform binary from $cached"
  } else {
    "Downloading the $version $platform binary ($([math]::Round($listed.Size / 1MB)) MB)"
    $download = Join-Path $work 'claude'
    try { Save-ReleaseFile -BaseUrl $ReleaseBaseUrl -RelativePath "$version/$platform/claude" -Destination $download }
    catch { Stop-Build "couldn't download the $version $platform binary: $($_.Exception.Message)" }
    $actual = & $sha256 $download
    if ($actual -ne $listed.Checksum) { Stop-Build "the $version $platform binary's SHA-256 is $actual, not $($listed.Checksum), which the signed manifest lists." }
    New-Item -ItemType Directory -Force (Split-Path $cached) | Out-Null
    Move-Item -Force -LiteralPath $download -Destination $cached
  }

  # The build folder holds only the Dockerfile and the two files it copies.
  $context = Join-Path $work 'context'
  New-Item -ItemType Directory $context | Out-Null
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Dockerfile') -Destination $context
  Copy-Item -LiteralPath $cached -Destination (Join-Path $context 'claude')
  $bundle = Join-Path $context 'rds-global-bundle.pem'
  try { Invoke-WebRequest -Uri $RdsBundleUrl -OutFile $bundle -UseBasicParsing }
  catch { Stop-Build "couldn't download the RDS CA bundle from $RdsBundleUrl`: $($_.Exception.Message)" }
  $certificates = [Security.Cryptography.X509Certificates.X509Certificate2Collection]::new()
  try { $certificates.ImportFromPemFile($bundle) } catch { }
  if ($certificates.Count -eq 0) { Stop-Build "$RdsBundleUrl didn't return PEM certificates." }
  "RDS CA bundle: $($certificates.Count) certificates from $RdsBundleUrl"

  $null = docker info --format '{{.ServerVersion}}' 2>&1
  if ($LASTEXITCODE -ne 0) { Stop-Build 'Docker isn''t running. Start Docker Desktop and try again.' }

  # One linux/amd64 image manifest, without provenance or SBOM attestations, so the
  # digest that ECS runs is the one Inspector scans.
  $buildArgs = @('buildx', 'build', '--platform', 'linux/amd64', '--provenance=false', '--sbom=false')
  if ($NoPush) {
    $local = "$($s.project.name):$version-local"
    "Building $local, Claude Code $version on gcr.io/distroless/cc-debian12:nonroot, without pushing"
    docker @buildArgs --load --tag $local $context
    if ($LASTEXITCODE -ne 0) { Stop-Build 'docker buildx build failed; see its output above.' }
    ''
    "Built  $local"
    exit 0
  }

  if (-not $env:AWS_CONFIG_FILE) { $env:AWS_CONFIG_FILE = Join-Path $root '.aws\config' }
  "Building Claude Code $version on gcr.io/distroless/cc-debian12:nonroot"
  try {
    $pushed = Publish-EcrImage -Settings $s -RepositoryName $s.project.name -TagPrefix $version -Context $context `
      -Docker (Get-Command docker | Select-Object -First 1) -Aws (Get-Command aws | Select-Object -First 1)
  } catch {
    Stop-Build $_.Exception.Message
  }
} finally {
  Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
}

''
"Pushed  $($pushed.Repository):$($pushed.Tag)"
"Digest  $($pushed.Digest)"
''
"Next: set environments.dev.gateway.gateway_image_digest to `"$($pushed.Digest)`" in config/settings.yaml, then run .\config\validate.ps1."
exit 0
