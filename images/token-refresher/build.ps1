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
Import-Module (Join-Path $root 'images\EcrPublish.psm1') -Force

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

$null = docker info --format '{{.ServerVersion}}' 2>&1
if ($LASTEXITCODE -ne 0) { Stop-Build 'Docker isn''t running. Start Docker Desktop and try again.' }

"Building on public.ecr.aws/aws-cli/aws-cli:$version"
try {
  $pushed = Publish-EcrImage -Settings $s -RepositoryName "$($s.project.name)-token-refresher" -TagPrefix $version -Context $PSScriptRoot `
    -BuildArgs @('--build-arg', "AWS_CLI_IMAGE_TAG=$version") `
    -Docker (Get-Command docker | Select-Object -First 1) -Aws (Get-Command aws | Select-Object -First 1)
} catch {
  Stop-Build $_.Exception.Message
}

''
"Pushed  $($pushed.Repository):$($pushed.Tag)"
"Digest  $($pushed.Digest)"
$digest = $pushed.Digest
''
"Next: set environments.dev.gateway.refresher_image_digest to `"$digest`" in config/settings.yaml, then run .\config\validate.ps1."
exit 0
