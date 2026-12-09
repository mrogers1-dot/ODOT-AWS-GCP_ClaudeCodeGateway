# The database isolation check, verification step 9's cross-environment part (task 19.1,
# Requirements 8.4 and 13.7): neither environment's tasks can reach the other's database,
# in both directions.
#   1. It stops before any AWS call while an environment's token-refresher digest is null.
#      Each environment's task runs that environment's own image.
#   2. It stops before running anything while either database doesn't exist, so it runs
#      once both environments are deployed (tasks 14 and 18).
#   3. In each environment, one one-off Fargate task in the first app subnet, with the
#      environment's service security group and execution role and no task role, as its
#      gateway tasks run, runs verify/database-isolation.sh. It connects to its own
#      database on the database port, which must open: the control. Then to the other
#      environment's, which must get no answer, because the security groups drop it.
#   4. It reports each result against what it proves, and deletes each temporary task
#      definition, even when a step fails or the run is stopped with Ctrl+C.
# It changes nothing else in AWS, and no database sees a login.
#
# Run it from the admin workstation after signing in from the repository root:
#   $env:AWS_CONFIG_FILE = "$PWD\.aws\config"
#   aws sso login --profile dot-web-internal
#
# Usage:  .\verify\database-isolation.ps1
# Exit code 0 when every check passes, otherwise 1.
[CmdletBinding()]
param(
  # How long to wait for each task to run its checks and stop.
  [int] $TaskMinutes = 10,
  # How long each connection waits for an answer.
  [int] $ConnectSeconds = 10,
  # For tests: a copy of the settings file to read instead, and shorter waits.
  [string] $SettingsPath = (Join-Path $PSScriptRoot '..\config\settings.yaml'),
  [int] $PollSeconds = 10
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Verify.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'NetworkCheck.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'OneOffTask.psm1') -Force
Reset-CheckResult

$environments = 'dev', 'prod'
$labels = @{ dev = 'Development'; prod = 'Production' }
$others = @{ dev = 'prod'; prod = 'dev' }

# Every check that needs no AWS call comes first.
$s = Read-Settings -Path $SettingsPath
$missing = @($environments | Where-Object { -not $s.environments.$_.gateway.refresher_image_digest } |
    ForEach-Object { "environments.$_.gateway.refresher_image_digest" })
if ($missing.Count -gt 0) {
  Stop-Check ("the check needs these settings, which are still null: $($missing -join ', '). Each environment's task runs its own " +
    'token-refresher image, which is set when the environment is deployed (tasks 14 and 18).')
}
$region = $s.aws.region
$isolationScript = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'database-isolation.sh'))

# 1. The account, the VPC, both databases, and where each task runs.
$databases = @{}
$setups = @{}
try {
  $null = Connect-Aws -Settings $s
  $vpcId = Get-ProjectVpcId -Settings $s
  foreach ($e in $environments) {
    $id = "$($s.project.name)-$e"
    try {
      $instance = @((Invoke-Aws @('rds', 'describe-db-instances', '--db-instance-identifier', $id)).DBInstances)[0]
    } catch {
      if ($_.Exception.Message -match 'DBInstanceNotFound') { throw "the database $id doesn't exist yet. The check needs both environments deployed (tasks 14 and 18)." }
      throw
    }
    $databases[$e] = $instance.Endpoint
  }
  foreach ($e in $environments) { $setups[$e] = Get-OneOffTaskSetup -Settings $s -Environment $e -VpcId $vpcId }
} catch {
  Stop-Check $_.Exception.Message
}

# 2. One task in each environment, aimed at its own database and the other's.
foreach ($e in $environments) {
  $setup = $setups[$e]
  $family = "$($setup.Name)-database-isolation"
  $image = "$($s.aws.account_id).dkr.ecr.$region.amazonaws.com/$($s.project.name)-token-refresher@$($s.environments.$e.gateway.refresher_image_digest)"
  $tags = @{ Name = $family; Project = $s.project.tags.Project; Environment = $e; Owner = $s.project.tags.Owner; ManagedBy = 'verify/database-isolation.ps1' }
  $taskEnvironment = @{
    OWN_DB_HOST     = $databases[$e].Address
    OTHER_DB_HOST   = $databases[$others[$e]].Address
    DB_PORT         = $databases[$e].Port
    CONNECT_TIMEOUT = $ConnectSeconds
  }
  Write-Host ''
  Write-Host "From $($labels[$e]): its own database, then $($labels[$others[$e]])'s."
  $definition = New-NetworkCheckTaskDefinition -Family $family -Image $image -ExecutionRoleArn $setup.ExecutionRoleArn -LogGroup $setup.LogGroup `
    -Region $region -Script $isolationScript -Environment $taskEnvironment -Tags $tags -ContainerName 'database-isolation' -ListenPort 0
  $run = Invoke-OneOffTask -Definition $definition -Setup $setup -StartedBy 'database-isolation' -TaskMinutes $TaskMinutes -PollSeconds $PollSeconds
  Add-Check (Get-OneOffTaskCheck -Run $run -Item 'Step 9' -Check "the $($labels[$e]) task ran its checks")
  foreach ($x in @($run.Log.Results)) {
    if ($x) {
      $item = if ($x.Check -eq 'other-database') { 'Req 13.7' } else { 'Step 9' }
      Add-CheckResult $item "$($x.Check) from $($labels[$e])" $x.Passed $x.Detail
    }
  }
}

Write-Host ''
Complete-Check -PassMessage ("Each environment's tasks reach their own database, and neither environment's tasks get an answer from " +
  "the other's.")
