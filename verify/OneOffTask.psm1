# Runs one one-off Fargate task in an environment and cleans up after it. The federation
# spike (tasks 13 and 17) and the database isolation check (task 19.1) share it. The
# network check (task 12) runs its own two tasks, because it also probes them while they
# run.

# Invoke-Aws, Add-CheckResult, and New-Check, and the network check's log reader and stop
# reasons.
Import-Module (Join-Path $PSScriptRoot 'Verify.psm1')
Import-Module (Join-Path $PSScriptRoot 'NetworkCheck.psm1')

# The project's VPC ID, by its Name tag from the settings file. Throws when there isn't
# exactly one.
function Get-ProjectVpcId([Parameter(Mandatory)] [object] $Settings) {
  $vpcs = @((Invoke-Aws @('ec2', 'describe-vpcs', '--filters', "Name=tag:Name,Values=$($Settings.network.vpc_name)")).Vpcs)
  if ($vpcs.Count -ne 1) { throw "found $($vpcs.Count) VPCs named $($Settings.network.vpc_name), not 1. Apply the network stack first (task 5)." }
  $vpcs[0].VpcId
}

# Where $Environment's one-off task runs, as its gateway tasks do: its ECS cluster, its
# service security group, its execution role, and the first app subnet. One subnet is
# enough for these checks; the network check covers both zones. Throws when one is missing.
function Get-OneOffTaskSetup {
  param(
    [Parameter(Mandatory)] [object] $Settings,
    [Parameter(Mandatory)] [ValidateSet('dev', 'prod')] [string] $Environment,
    [Parameter(Mandatory)] [string] $VpcId
  )
  $name = "$($Settings.project.name)-$Environment"
  $clusters = @((Invoke-Aws @('ecs', 'describe-clusters', '--clusters', $name)).clusters | Where-Object { $_ -and $_.status -eq 'ACTIVE' })
  if ($clusters.Count -ne 1) { throw "the ECS cluster $name isn't active." }
  $groups = @((Invoke-Aws @('ec2', 'describe-security-groups', '--filters', "Name=vpc-id,Values=$VpcId", "Name=group-name,Values=$name-svc")).SecurityGroups)
  if ($groups.Count -ne 1) { throw "the security group $name-svc isn't in $VpcId." }
  $executionRoleArn = (Invoke-Aws @('iam', 'get-role', '--role-name', "$name-exec")).Role.Arn
  $subnetName = "$($Settings.project.name)-app-az1"
  $subnets = @((Invoke-Aws @('ec2', 'describe-subnets', '--filters', "Name=vpc-id,Values=$VpcId", "Name=tag:Name,Values=$subnetName")).Subnets)
  if ($subnets.Count -ne 1) { throw "the subnet $subnetName isn't in $VpcId." }
  [pscustomobject] @{
    Name             = $name
    ClusterArn       = $clusters[0].clusterArn
    SecurityGroupId  = $groups[0].GroupId
    ExecutionRoleArn = $executionRoleArn
    SubnetId         = $subnets[0].SubnetId
    LogGroup         = "/ecs/$name"
  }
}

# Registers $Definition (from New-NetworkCheckTaskDefinition) as a temporary task
# definition, runs it once in $Setup's subnet with its security group and no public IP,
# waits up to $TaskMinutes for it to stop, and reads its log. Then, even when a step fails
# or the run is stopped with Ctrl+C, it stops the task if it's still running and deletes
# the task definition. Returns the task, its container, the log read by
# Read-NetworkCheckLog, and Problem, why the task couldn't be registered or run.
function Invoke-OneOffTask {
  param(
    [Parameter(Mandatory)] [System.Collections.IDictionary] $Definition,
    [Parameter(Mandatory)] [object] $Setup,
    [Parameter(Mandatory)] [string] $StartedBy,
    [int] $TaskMinutes = 10,
    [int] $PollSeconds = 10
  )
  $containerName = $Definition.containerDefinitions[0].name
  $taskDefinitionArn = $null
  $task = $null
  $container = $null
  $log = $null
  $problem = $null
  try {
    $definitionFile = Join-Path ([IO.Path]::GetTempPath()) "$StartedBy-$PID-$([guid]::NewGuid().ToString('N')).json"
    try {
      [IO.File]::WriteAllText($definitionFile, (ConvertTo-Json $Definition -Depth 10), [Text.UTF8Encoding]::new($false))
      $taskDefinitionArn = (Invoke-Aws @('ecs', 'register-task-definition', '--cli-input-json', "file://$definitionFile")).taskDefinition.taskDefinitionArn
    } finally {
      Remove-Item $definitionFile -ErrorAction SilentlyContinue
    }
    Write-Host "Registered the temporary task definition $taskDefinitionArn."

    $network = @{ awsvpcConfiguration = @{ subnets = @($Setup.SubnetId); securityGroups = @($Setup.SecurityGroupId); assignPublicIp = 'DISABLED' } }
    $run = Invoke-Aws @('ecs', 'run-task', '--cluster', $Setup.ClusterArn, '--task-definition', $taskDefinitionArn, '--launch-type', 'FARGATE',
      '--platform-version', 'LATEST', '--network-configuration', (ConvertTo-Json $network -Depth 5 -Compress), '--started-by', $StartedBy,
      '--propagate-tags', 'TASK_DEFINITION')
    if (@($run.failures).Count -gt 0 -or @($run.tasks).Count -eq 0) { throw "ECS refused to run the task: $(ConvertTo-Json @($run.failures) -Compress)" }
    $task = $run.tasks[0]

    # The task stops on its own once its checks are done.
    Write-Host "Waiting up to $TaskMinutes minutes for the task in $($Setup.Name) to run its checks."
    $deadline = (Get-Date).AddMinutes($TaskMinutes)
    while ($true) {
      $task = @((Invoke-Aws @('ecs', 'describe-tasks', '--cluster', $Setup.ClusterArn, '--tasks', $task.taskArn)).tasks)[0]
      if ($task.lastStatus -eq 'STOPPED' -or (Get-Date) -ge $deadline) { break }
      Start-Sleep -Seconds $PollSeconds
    }
    $container = @($task.containers | Where-Object name -eq $containerName)[0]
    if ($null -ne $container.exitCode) {
      $stream = "$containerName/$containerName/$(($task.taskArn -split '/')[-1])"
      $events = try { @((Invoke-Aws @('logs', 'get-log-events', '--log-group-name', $Setup.LogGroup, '--log-stream-name', $stream, '--start-from-head')).events) } catch { @() }
      $log = Read-NetworkCheckLog @($events | ForEach-Object message)
    }
  } catch {
    $problem = $_.Exception.Message
  } finally {
    if ($task -and $task.lastStatus -ne 'STOPPED') {
      try { $null = Invoke-Aws @('ecs', 'stop-task', '--cluster', $Setup.ClusterArn, '--task', $task.taskArn, '--reason', "$StartedBy finished") }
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
  [pscustomobject] @{ Task = $task; Container = $container; Log = $log; Problem = $problem; TaskMinutes = $TaskMinutes; LogGroup = $Setup.LogGroup }
}

# Whether the task Invoke-OneOffTask ran got through its checks, as a check for $Item named
# $Check: it reached CHECKS_DONE, or why not, such as an image it couldn't pull through the
# Transit Gateway.
function Get-OneOffTaskCheck([Parameter(Mandatory)] [object] $Run, [Parameter(Mandatory)] [string] $Item, [Parameter(Mandatory)] [string] $Check) {
  if ($Run.Problem) { return New-Check $Item $Check $false $Run.Problem }
  $task = $Run.Task
  $container = $Run.Container
  if ($Run.Log -and $Run.Log.Done) { return New-Check $Item $Check $true "exit code $($container.exitCode)" }
  if ($task.lastStatus -eq 'STOPPED' -and $null -eq $container.exitCode) {
    return New-Check $Item $Check $false (Get-TaskStopProblem -StoppedReason $task.stoppedReason -ContainerReason $container.reason)
  }
  if ($task.lastStatus -ne 'STOPPED') {
    return New-Check $Item $Check $false ("still $($task.lastStatus) after $($Run.TaskMinutes) minutes. If it's PENDING, ECS is " +
      'still trying to pull its image through the Transit Gateway: run the network check (task 12).')
  }
  New-Check $Item $Check $false "it exited $($container.exitCode) with no CHECKS_DONE line in $($Run.LogGroup)"
}

Export-ModuleMember -Function Get-ProjectVpcId, Get-OneOffTaskSetup, Invoke-OneOffTask, Get-OneOffTaskCheck
