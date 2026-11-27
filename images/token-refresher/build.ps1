# Builds the token-refresher image for linux/amd64, pushes it to the shared ECR repository
# with a <AWS CLI version>-<yyyymmdd>-<n> tag, and prints its digest. The digest then goes
# into environments.dev.gateway.refresher_image_digest (design: Release process).
#
# Needs a running Docker engine and an AWS sign-in for the project's profile:
#   $env:AWS_CONFIG_FILE = "$PWD\.aws\config"
#   aws sso login --profile dot-web-internal
#
# Usage:  .\images\token-refresher\build.ps1
# Exit code 0 when the image is pushed, otherwise 1.
param(
  # For tests: a copy of the settings file to read instead of config/settings.yaml.
  [string] $SettingsPath = (Join-Path $PSScriptRoot '..\..\config\settings.yaml')
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
Import-Module (Join-Path $root 'images\ImageTags.psm1') -Force

function Stop-Build([string] $Message) {
  "FAIL $Message"
  exit 1
}

# Every check that needs neither Docker nor AWS comes first.
$s = Read-Settings -Path $SettingsPath
$version = [string] $s.images.aws_cli_image_tag
if ($version -notmatch '^2\.\d+\.\d+$') {
  Stop-Build ("images.aws_cli_image_tag must be a pinned AWS CLI 2.x version, such as 2.41.1, not '$version'. " +
    'Choose a public.ecr.aws/aws-cli/aws-cli tag whose AWS CLI has sts get-web-identity-token.')
}

if (-not $env:AWS_CONFIG_FILE) { $env:AWS_CONFIG_FILE = Join-Path $root '.aws\config' }
$region = $s.aws.region
$awsArgs = @('--profile', $s.aws.sso_profile, '--region', $region, '--no-cli-pager')
$registry = "$($s.aws.account_id).dkr.ecr.$region.amazonaws.com"
$repositoryName = "$($s.project.name)-token-refresher"
$repository = "$registry/$repositoryName"

$null = docker info --format '{{.ServerVersion}}' 2>&1
if ($LASTEXITCODE -ne 0) { Stop-Build 'Docker isn''t running. Start Docker Desktop and try again.' }

# ECR tags are immutable, so the build takes the next free number for today.
$listed = aws ecr list-images --repository-name $repositoryName --filter tagStatus=TAGGED --query 'imageIds[].imageTag' --output json @awsArgs 2>&1
if ($LASTEXITCODE -ne 0) {
  Stop-Build "couldn't list the images in $repositoryName. Sign in with aws sso login --profile $($s.aws.sso_profile). AWS said: $($listed -join ' ')"
}
$tag = Get-NextImageTag -Prefix "$version-$(Get-Date -Format yyyyMMdd)" -ExistingTags @(($listed -join "`n") | ConvertFrom-Json)

# The ECR password, about 3,000 characters, is longer than Windows Credential Manager
# holds, so Docker's Windows credential helpers can't save it ("The stub received bad
# data"). So the login and push use a temporary Docker config with no credential store,
# which keeps the password in its config.json, and the folder is deleted when the build
# ends. With no store configured, Docker on Windows still uses docker-credential-wincred
# if it's on PATH, so folders with docker-credential-* helpers are left off PATH, and
# docker and aws are called through the commands found before PATH changed. A new config
# has none of Docker Desktop's contexts, so the current engine is named.
$engine = if ($env:DOCKER_HOST) { $env:DOCKER_HOST } else { docker context inspect --format '{{.Endpoints.docker.Host}}' 2>&1 }
if ($LASTEXITCODE -ne 0) { Stop-Build "couldn't find the Docker engine's address: $($engine -join ' ')" }
$dockerCommand = Get-Command docker | Select-Object -First 1
$awsCommand = Get-Command aws | Select-Object -First 1
$callerEnv = @{ DOCKER_CONFIG = $env:DOCKER_CONFIG; DOCKER_HOST = $env:DOCKER_HOST; PATH = $env:PATH }
$dockerConfig = Join-Path ([IO.Path]::GetTempPath()) "token-refresher-docker-$PID-$([guid]::NewGuid().ToString('N'))"
$metadata = Join-Path $dockerConfig 'build-metadata.json'
try {
  New-Item -ItemType Directory $dockerConfig | Out-Null
  Set-Content (Join-Path $dockerConfig 'config.json') '{ "auths": {} }'
  $env:DOCKER_CONFIG = $dockerConfig
  $env:DOCKER_HOST = $engine
  $env:PATH = (($env:PATH -split ';') | Where-Object {
      $_ -and -not (Get-ChildItem -LiteralPath $_ -Filter 'docker-credential-*' -File -ErrorAction SilentlyContinue | Select-Object -First 1)
    }) -join ';'

  $login = & $awsCommand ecr get-login-password @awsArgs | & $dockerCommand login --username AWS --password-stdin $registry 2>&1
  if ($LASTEXITCODE -ne 0) { Stop-Build "couldn't sign Docker in to $registry`: $($login -join ' ')" }

  # One linux/amd64 image manifest, without provenance or SBOM attestations, so the
  # digest that ECS runs is the one Inspector scans.
  "Building and pushing ${repository}:$tag on public.ecr.aws/aws-cli/aws-cli:$version"
  & $dockerCommand buildx build --platform linux/amd64 --provenance=false --sbom=false `
    --build-arg "AWS_CLI_IMAGE_TAG=$version" --tag "${repository}:$tag" `
    --metadata-file $metadata --push $PSScriptRoot
  if ($LASTEXITCODE -ne 0) { Stop-Build 'docker buildx build failed; see its output above.' }
  $digest = (Get-Content -Raw $metadata | ConvertFrom-Json).'containerimage.digest'
} finally {
  foreach ($name in $callerEnv.Keys) { [Environment]::SetEnvironmentVariable($name, $callerEnv[$name]) }
  Remove-Item -Recurse -Force $dockerConfig -ErrorAction SilentlyContinue
}
if ($digest -notmatch '^sha256:[0-9a-f]{64}$') { Stop-Build "the build didn't report an image digest (got '$digest')." }

''
"Pushed  ${repository}:$tag"
"Digest  $digest"
''
"Next: set environments.dev.gateway.refresher_image_digest to `"$digest`" in config/settings.yaml, then run .\config\validate.ps1."
exit 0
