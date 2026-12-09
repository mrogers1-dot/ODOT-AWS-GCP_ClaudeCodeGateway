# Builds an image for linux/amd64 and pushes it to one of the project's ECR repositories,
# for images/token-refresher/build.ps1 and images/gateway/build.ps1 (task 8.2's refactor).
# The build scripts check their inputs first and pass in the docker and aws commands they
# found, so their tests' stub functions stand in for both.

Import-Module (Join-Path $PSScriptRoot 'ImageTags.psm1')

# Builds $Context, tags it <TagPrefix>-<yyyymmdd>-<n> with the next free n (ECR tags are
# immutable), pushes it to $RepositoryName, and returns Repository, Tag, and Digest.
# Throws a message for the operator when a step fails.
function Publish-EcrImage {
  param(
    [Parameter(Mandatory)] [object] $Settings,
    [Parameter(Mandatory)] [string] $RepositoryName,
    [Parameter(Mandatory)] [string] $TagPrefix,
    [Parameter(Mandatory)] [string] $Context,
    [string[]] $BuildArgs = @(),
    [Parameter(Mandatory)] [Management.Automation.CommandInfo] $Docker,
    [Parameter(Mandatory)] [Management.Automation.CommandInfo] $Aws
  )
  $region = $Settings.aws.region
  $awsArgs = @('--profile', $Settings.aws.sso_profile, '--region', $region, '--no-cli-pager')
  $registry = "$($Settings.aws.account_id).dkr.ecr.$region.amazonaws.com"
  $repository = "$registry/$RepositoryName"

  $listed = & $Aws ecr list-images --repository-name $RepositoryName --filter tagStatus=TAGGED --query 'imageIds[].imageTag' --output json @awsArgs 2>&1
  if ($LASTEXITCODE -ne 0) {
    throw "couldn't list the images in $RepositoryName. Sign in with aws sso login --profile $($Settings.aws.sso_profile). AWS said: $($listed -join ' ')"
  }
  $tag = Get-NextImageTag -Prefix "$TagPrefix-$(Get-Date -Format yyyyMMdd)" -ExistingTags @(($listed -join "`n") | ConvertFrom-Json)

  # The ECR password, about 3,000 characters, is longer than Windows Credential Manager
  # holds, so Docker's Windows credential helpers can't save it ("The stub received bad
  # data"). So the login and push use a temporary Docker config with no credential store,
  # which keeps the password in its config.json, and the folder is deleted when the push
  # ends. With no store configured, Docker on Windows still uses docker-credential-wincred
  # if it's on PATH, so folders with docker-credential-* helpers are left off PATH; docker
  # and aws were found before PATH changes. A new config has none of Docker Desktop's
  # contexts, so the current engine is named.
  $engine = if ($env:DOCKER_HOST) { $env:DOCKER_HOST } else { & $Docker context inspect --format '{{.Endpoints.docker.Host}}' 2>&1 }
  if ($LASTEXITCODE -ne 0) { throw "couldn't find the Docker engine's address: $($engine -join ' ')" }
  $callerEnv = @{ DOCKER_CONFIG = $env:DOCKER_CONFIG; DOCKER_HOST = $env:DOCKER_HOST; PATH = $env:PATH }
  $dockerConfig = Join-Path ([IO.Path]::GetTempPath()) "ecr-publish-docker-$PID-$([guid]::NewGuid().ToString('N'))"
  $metadata = Join-Path $dockerConfig 'build-metadata.json'
  try {
    New-Item -ItemType Directory $dockerConfig | Out-Null
    Set-Content (Join-Path $dockerConfig 'config.json') '{ "auths": {} }'
    $env:DOCKER_CONFIG = $dockerConfig
    $env:DOCKER_HOST = $engine
    $env:PATH = (($env:PATH -split ';') | Where-Object {
        $_ -and -not (Get-ChildItem -LiteralPath $_ -Filter 'docker-credential-*' -File -ErrorAction SilentlyContinue | Select-Object -First 1)
      }) -join ';'

    $login = & $Aws ecr get-login-password @awsArgs | & $Docker login --username AWS --password-stdin $registry 2>&1
    if ($LASTEXITCODE -ne 0) { throw "couldn't sign Docker in to $registry`: $($login -join ' ')" }

    # One linux/amd64 image manifest, without provenance or SBOM attestations, so the
    # digest that ECS runs is the one Inspector scans.
    Write-Host "Building and pushing ${repository}:$tag"
    & $Docker buildx build --platform linux/amd64 --provenance=false --sbom=false @BuildArgs --tag "${repository}:$tag" `
      --metadata-file $metadata --push $Context | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'docker buildx build failed; see its output above.' }
    $digest = (Get-Content -Raw $metadata | ConvertFrom-Json).'containerimage.digest'
  } finally {
    foreach ($name in $callerEnv.Keys) { [Environment]::SetEnvironmentVariable($name, $callerEnv[$name]) }
    Remove-Item -Recurse -Force $dockerConfig -ErrorAction SilentlyContinue
  }
  if ($digest -notmatch '^sha256:[0-9a-f]{64}$') { throw "the build didn't report an image digest (got '$digest')." }
  [pscustomobject] @{ Repository = $repository; Tag = $tag; Digest = $digest }
}

Export-ModuleMember -Function Publish-EcrImage
