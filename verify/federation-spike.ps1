# The federation spike, verification step 3 (tasks 13 and 17, Requirements 5.1, 5.3, 5.5,
# and 8.3). It walks the gateway's path to Vertex AI by hand, before the environment's full
# apply:
#   1. It stops before any AWS call while a value it needs is null: the Google pool's
#      project number (G1), the environment's service account (G3) and Vertex project
#      (G8), and a model to count tokens on (models.default_sonnet, G4, or -Model).
#   2. A targeted apply of the network check's resources plus the environment's task role,
#      claude-gateway-<env>-task, and its Google token policy. Terraform shows the plan and
#      changes nothing until you answer yes. These are permanent parts of the environment,
#      which its full apply later completes.
#   3. One one-off Fargate task in the first app subnet, with that task role, runs
#      verify/federation-spike.sh in Development's token-refresher image (the same image in
#      both environments; Production's digest is set only when it's promoted). The script
#      gets an AWS token for the environment's audience, is refused one for the other
#      environment's, exchanges the token at Google STS, impersonates the service account,
#      and calls Vertex AI count-tokens:rawPredict on the us endpoint. It prints the AWS
#      token's aud and sub claims, which the GCP team's provider matches, and never a token.
#   4. It reads the task's log, reports each step against the requirement it proves, and
#      deletes the temporary task definition, even when a step fails or the run is stopped
#      with Ctrl+C.
# Running claude gateway itself with the credential file against region: us, the design's
# other spike check, is left to Development's first deployment (task 14).
#
# Run it from the admin workstation once DOT Netops' routing works (task 12 passes) and the
# GCP team has set up the provider, after signing in from the repository root:
#   $env:AWS_CONFIG_FILE = "$PWD\.aws\config"
#   aws sso login --profile dot-web-internal
#
# Usage:  .\verify\federation-spike.ps1 -Environment dev [-Model claude-sonnet-5-5]
# Exit code 0 when every check passes, otherwise 1.
[CmdletBinding()]
param(
  [Parameter(Mandatory)] [ValidateSet('dev', 'prod')] [string] $Environment,
  # The model to count tokens on, in place of models.default_sonnet while it's null (G4).
  [string] $Model,
  # How long to wait for the task to run its steps and stop.
  [int] $TaskMinutes = 10,
  # For tests: a copy of the settings file to read instead, and shorter waits.
  [string] $SettingsPath = (Join-Path $PSScriptRoot '..\config\settings.yaml'),
  [int] $PollSeconds = 10
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Verify.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'FederationSpike.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'OneOffTask.psm1') -Force
Reset-CheckResult

# Every check that needs no AWS call comes first.
$s = Read-Settings -Path $SettingsPath
$in = Get-FederationSpikeInput -Settings $s -Environment $Environment -Model $Model
if ($in.Missing.Count -gt 0) {
  Stop-Check ("the spike needs these settings, which are still null: $($in.Missing -join ', '). The comment next to each in " +
    'config/settings.yaml names the open question that decides it. -Model stands in for the default model.')
}
$name = "$($s.project.name)-$Environment"
$label = @{ dev = 'Development'; prod = 'Production' }[$Environment]
$region = $s.aws.region
$image = "$($s.aws.account_id).dkr.ecr.$region.amazonaws.com/$($s.project.name)-token-refresher@$($in.ImageDigest)"
$spikeScript = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'federation-spike.sh'))

# 1. The account and the VPC.
try {
  $null = Connect-Aws -Settings $s
  $vpcId = Get-ProjectVpcId -Settings $s
} catch {
  Stop-Check $_.Exception.Message
}

# 2. The environment's resources the task needs, with a targeted apply: the network check's,
# and the task role with its Google token policy.
$environmentRoot = Join-Path $root "infra\envs\$Environment"
Write-Host "Applying $label's spike resources in infra/envs/$Environment. Terraform shows the plan and changes nothing until you answer yes."
terraform "-chdir=$environmentRoot" init -input=false
if ($LASTEXITCODE -ne 0) { Stop-Check "terraform init failed in infra/envs/$Environment." }
$targets = @(Get-FederationSpikeTarget | ForEach-Object { "-target=$_" })
terraform "-chdir=$environmentRoot" apply @targets
if ($LASTEXITCODE -ne 0) { Stop-Check 'terraform apply failed or was cancelled. The spike created nothing else.' }

try {
  $setup = Get-OneOffTaskSetup -Settings $s -Environment $Environment -VpcId $vpcId
  $taskRoleArn = (Invoke-Aws @('iam', 'get-role', '--role-name', "$name-task")).Role.Arn
} catch {
  Stop-Check $_.Exception.Message
}

# 3. The task, then the cleanup.
$family = "$name-federation-spike"
$tags = @{ Name = $family; Project = $s.project.tags.Project; Environment = $Environment; Owner = $s.project.tags.Owner; ManagedBy = 'verify/federation-spike.ps1' }
# Not $environment: variable names ignore case, so that would be the -Environment parameter.
$taskEnvironment = @{
  GCP_TOKEN_AUDIENCE    = $in.Audience
  OTHER_TOKEN_AUDIENCE  = $in.OtherAudience
  GOOGLE_PROVIDER       = $in.Provider
  SERVICE_ACCOUNT_EMAIL = $in.ServiceAccount
  VERTEX_PROJECT_ID     = $in.VertexProject
  VERTEX_MODEL          = $in.Model
}
$definition = New-FederationSpikeTaskDefinition -Family $family -Image $image -ExecutionRoleArn $setup.ExecutionRoleArn -TaskRoleArn $taskRoleArn `
  -LogGroup $setup.LogGroup -Region $region -Script $spikeScript -Environment $taskEnvironment -Tags $tags
$run = Invoke-OneOffTask -Definition $definition -Setup $setup -StartedBy 'federation-spike' -TaskMinutes $TaskMinutes -PollSeconds $PollSeconds
Add-Check (Get-OneOffTaskCheck -Run $run -Item 'Step 3' -Check 'the spike task ran its steps')
foreach ($x in @($run.Log.Results)) { if ($x) { Add-CheckResult (Get-FederationSpikeItem $x.Check) $x.Check $x.Passed $x.Detail } }

Write-Host ''
Complete-Check -PassMessage ("$label's task role gets AWS tokens only for its own Google provider, Google exchanges them, the task " +
  "impersonates $($in.ServiceAccount), and Vertex AI answers on the us endpoint.")
