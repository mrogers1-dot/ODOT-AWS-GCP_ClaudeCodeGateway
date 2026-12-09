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
  $vpcs = @((Invoke-Aws @('ec2', 'describe-vpcs', '--filters', "Name=tag:Name,Values=$($s.network.vpc_name)")).Vpcs)
  if ($vpcs.Count -ne 1) { throw "found $($vpcs.Count) VPCs named $($s.network.vpc_name), not 1. Apply the network stack first (task 5)." }
  $vpcId = $vpcs[0].VpcId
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
  $clusters = @((Invoke-Aws @('ecs', 'describe-clusters', '--clusters', $name)).clusters | Where-Object { $_ -and $_.status -eq 'ACTIVE' })
  if ($clusters.Count -ne 1) { throw "the ECS cluster $name isn't active." }
  $clusterArn = $clusters[0].clusterArn
  $serviceGroups = @((Invoke-Aws @('ec2', 'describe-security-groups', '--filters', "Name=vpc-id,Values=$vpcId", "Name=group-name,Values=$name-svc")).SecurityGroups)
  if ($serviceGroups.Count -ne 1) { throw "the security group $name-svc isn't in $vpcId." }
  $executionRoleArn = (Invoke-Aws @('iam', 'get-role', '--role-name', "$name-exec")).Role.Arn
  $taskRoleArn = (Invoke-Aws @('iam', 'get-role', '--role-name', "$name-task")).Role.Arn
  # One task is enough: federation doesn't depend on the zone, and the network check
  # covers both.
  $subnets = @((Invoke-Aws @('ec2', 'describe-subnets', '--filters', "Name=vpc-id,Values=$vpcId", "Name=tag:Name,Values=$($s.project.name)-app-az1")).Subnets)
  if ($subnets.Count -ne 1) { throw "the subnet $($s.project.name)-app-az1 isn't in $vpcId." }
} catch {
  Stop-Check $_.Exception.Message
}

# 3. The task, then the cleanup.
$family = "$name-federation-spike"
$tags = @{ Name = $family; Project = $s.project.tags.Project; Environment = $Environment; Owner = $s.project.tags.Owner; ManagedBy = 'verify/federation-spike.ps1' }
$taskDefinitionArn = $null
$task = $null
try {
  # Not $environment: variable names ignore case, so that would be the -Environment parameter.
  $taskEnvironment = @{
    GCP_TOKEN_AUDIENCE    = $in.Audience
    OTHER_TOKEN_AUDIENCE  = $in.OtherAudience
    GOOGLE_PROVIDER       = $in.Provider
    SERVICE_ACCOUNT_EMAIL = $in.ServiceAccount
    VERTEX_PROJECT_ID     = $in.VertexProject
    VERTEX_MODEL          = $in.Model
  }
  $definition = New-FederationSpikeTaskDefinition -Family $family -Image $image -ExecutionRoleArn $executionRoleArn -TaskRoleArn $taskRoleArn `
    -LogGroup "/ecs/$name" -Region $region -Script $spikeScript -Environment $taskEnvironment -Tags $tags
  $definitionFile = Join-Path ([IO.Path]::GetTempPath()) "federation-spike-$PID-$([guid]::NewGuid().ToString('N')).json"
  try {
    [IO.File]::WriteAllText($definitionFile, (ConvertTo-Json $definition -Depth 10), [Text.UTF8Encoding]::new($false))
    $taskDefinitionArn = (Invoke-Aws @('ecs', 'register-task-definition', '--cli-input-json', "file://$definitionFile")).taskDefinition.taskDefinitionArn
  } finally {
    Remove-Item $definitionFile -ErrorAction SilentlyContinue
  }
  Write-Host "Registered the temporary task definition $taskDefinitionArn."

  $network = @{ awsvpcConfiguration = @{ subnets = @($subnets[0].SubnetId); securityGroups = @($serviceGroups[0].GroupId); assignPublicIp = 'DISABLED' } }
  $run = Invoke-Aws @('ecs', 'run-task', '--cluster', $clusterArn, '--task-definition', $taskDefinitionArn, '--launch-type', 'FARGATE',
    '--platform-version', 'LATEST', '--network-configuration', (ConvertTo-Json $network -Depth 5 -Compress), '--started-by', 'federation-spike',
    '--propagate-tags', 'TASK_DEFINITION')
  if (@($run.failures).Count -gt 0 -or @($run.tasks).Count -eq 0) { throw "ECS refused to run the spike task: $(ConvertTo-Json @($run.failures) -Compress)" }
  $task = $run.tasks[0]

  # The task stops on its own once its steps are done.
  Write-Host "Waiting up to $TaskMinutes minutes for the spike task to run its steps."
  $deadline = (Get-Date).AddMinutes($TaskMinutes)
  while ($true) {
    $task = @((Invoke-Aws @('ecs', 'describe-tasks', '--cluster', $clusterArn, '--tasks', $task.taskArn)).tasks)[0]
    if ($task.lastStatus -eq 'STOPPED' -or (Get-Date) -ge $deadline) { break }
    Start-Sleep -Seconds $PollSeconds
  }
  $container = @($task.containers | Where-Object name -eq 'federation-spike')[0]
  $log = $null
  if ($null -ne $container.exitCode) {
    $stream = "federation-spike/federation-spike/$(($task.taskArn -split '/')[-1])"
    $events = try { @((Invoke-Aws @('logs', 'get-log-events', '--log-group-name', "/ecs/$name", '--log-stream-name', $stream, '--start-from-head')).events) } catch { @() }
    $log = Read-NetworkCheckLog @($events | ForEach-Object message)
  }
  if ($log -and $log.Done) {
    Add-CheckResult 'Step 3' 'the spike task ran its steps' $true "exit code $($container.exitCode)"
  } elseif ($task.lastStatus -eq 'STOPPED' -and $null -eq $container.exitCode) {
    Add-CheckResult 'Step 3' 'the spike task ran its steps' $false (Get-TaskStopProblem -StoppedReason $task.stoppedReason -ContainerReason $container.reason)
  } elseif ($task.lastStatus -ne 'STOPPED') {
    Add-CheckResult 'Step 3' 'the spike task ran its steps' $false ("still $($task.lastStatus) after $TaskMinutes minutes. If it's PENDING, ECS is " +
      'still trying to pull its image through the Transit Gateway: run the network check (task 12).')
  } else {
    Add-CheckResult 'Step 3' 'the spike task ran its steps' $false "it exited $($container.exitCode) with no CHECKS_DONE line in /ecs/$name"
  }
  foreach ($x in @($log.Results)) { if ($x) { Add-CheckResult (Get-FederationSpikeItem $x.Check) $x.Check $x.Passed $x.Detail } }
} catch {
  Add-CheckResult 'Step 3' 'run the spike task' $false $_.Exception.Message
} finally {
  Write-Host ''
  Write-Host 'Removing the temporary resources.'
  if ($task -and $task.lastStatus -ne 'STOPPED') {
    try { $null = Invoke-Aws @('ecs', 'stop-task', '--cluster', $clusterArn, '--task', $task.taskArn, '--reason', 'federation spike finished') }
    catch { Write-Host "WARN couldn't stop $($task.taskArn): $($_.Exception.Message)" }
  }
  if ($taskDefinitionArn) {
    try {
      $null = Invoke-Aws @('ecs', 'deregister-task-definition', '--task-definition', $taskDefinitionArn)
      $null = Invoke-Aws @('ecs', 'delete-task-definitions', '--task-definitions', $taskDefinitionArn)
      Write-Host "Deleted the temporary task definition $taskDefinitionArn."
    } catch {
      Write-Host "WARN couldn't delete the temporary task definition $taskDefinitionArn. $($_.Exception.Message)"
    }
  }
}

Write-Host ''
Complete-Check -PassMessage ("$label's task role gets AWS tokens only for its own Google provider, Google exchanges them, the task " +
  "impersonates $($in.ServiceAccount), and Vertex AI answers on the us endpoint.")
