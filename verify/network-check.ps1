# The network check, verification step 1 (task 12, Requirement 11.8). It proves DOT
# Netops' routing request N3 (docs/handoff-netops.md) end to end, before either
# environment is deployed:
#   1. The Transit Gateway attachment is available and associated with a route table (N3
#      item 1). If it isn't, the check stops here and changes nothing.
#   2. A targeted apply of Development's KMS key, log group, security groups and the
#      tasks' HTTPS egress rule, execution role and its policy, and ECS cluster. Terraform
#      shows the plan and changes nothing until you answer yes. These are permanent parts
#      of Development, which its full apply later completes.
#   3. One one-off Fargate task in each app subnet, so both Availability Zones, runs
#      verify/network-check.sh in Development's token-refresher image. A task that starts
#      at all reached ECR and CloudWatch Logs through the Transit Gateway. It then reaches
#      every host in the design's Egress table over HTTPS, resolves sfw.dot.state.oh.us
#      through the shared Resolver rule, records the public egress IP, and listens on 443
#      (N3 items 2 and 3).
#   4. From this machine: TCP 443 to each task, through a temporary security group that
#      admits only the state network prefix list (N3 items 2 and 4). Also TCP 443 to each
#      of the project's load balancer nodes, because Netops may have opened only the load
#      balancer subnets. A load balancer subnet with no node fails, because nothing there
#      can be tested.
#   5. Removes the tasks, the temporary security group, and the temporary task definition,
#      even when a step fails or the run is stopped with Ctrl+C.
#   6. Waits for the VPC flow logs to show each task's traffic on its own interface: in
#      from this machine, and out to public internet addresses and back. Flow logs arrive
#      in batches of up to 10 minutes, so this takes a while.
#
# Run it from a state network workstation, after aws sso login --profile dot-web-internal.
#
# Usage:  .\verify\network-check.ps1 [-FlowLogWaitMinutes 25]
# Exit code 0 when every check passes, otherwise 1.
[CmdletBinding()]
param(
  # How long to wait for the flow logs. 0 checks them once.
  [int] $FlowLogWaitMinutes = 25,
  # How long to wait for the tasks to start. ECS keeps retrying an image pull that times
  # out; on December 1, 2026 it was still retrying after 6 minutes.
  [int] $TaskStartMinutes = 10,
  # For tests: a copy of the settings file to read instead, and shorter waits.
  [string] $SettingsPath = (Join-Path $PSScriptRoot '..\config\settings.yaml'),
  [int] $PollSeconds = 10,
  [int] $ListenSeconds = 900
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'NetworkCheck.psm1') -Force

# The check always runs in Development (design: Verification, step 1).
$environmentName = 'dev'
# A dot.state.oh.us name only the shared Resolver rule resolves, to the Netops VPC's
# internal load balancer (design: Verification, step 1).
$stateDnsName = 'sfw.dot.state.oh.us'
$egressIpUrl = 'https://checkip.amazonaws.com'

$results = [Collections.Generic.List[object]]::new()
# Records one check's result and prints it. $Item names the part of N3, or the other
# requirement, that the check proves.
function Add-Result([string] $Item, [string] $Check, [bool] $Passed, [string] $Detail) {
  $results.Add([pscustomobject] @{ Item = $Item; Check = $Check; Passed = $Passed; Detail = $Detail })
  Write-Host "$(if ($Passed) { 'PASS' } else { 'FAIL' }) [$Item] $Check$(if ($Detail) { ": $Detail" })"
}

function Stop-Check([string] $Message) {
  Write-Host "FAIL $Message"
  exit 1
}

# Runs aws and returns its JSON output as objects. Throws with AWS's message on failure.
function Invoke-Aws([string[]] $Arguments) {
  $raw = aws @Arguments @awsArgs 2>&1
  $text = ($raw | ForEach-Object { "$_" }) -join "`n"
  if ($LASTEXITCODE -ne 0) { throw "aws $($Arguments[0]) $($Arguments[1]) failed. AWS said: $text" }
  if ($text.Trim()) { $text | ConvertFrom-Json }
}

# Deletes a temporary security group, retrying while the stopped tasks' interfaces detach.
function Remove-CheckGroup([string] $GroupId) {
  $deadline = (Get-Date).AddMinutes(5)
  while ($true) {
    try {
      $null = Invoke-Aws @('ec2', 'delete-security-group', '--group-id', $GroupId)
      Write-Host "Deleted the temporary security group $GroupId."
      return
    } catch {
      if ($_.Exception.Message -match 'DependencyViolation' -and (Get-Date) -lt $deadline) {
        Start-Sleep -Seconds $PollSeconds
        continue
      }
      Write-Host ("WARN couldn't delete the temporary security group $GroupId, which admits TCP 443 from the state network. " +
        "Delete it with: aws ec2 delete-security-group --group-id $GroupId --profile $($s.aws.sso_profile) --region $region. $($_.Exception.Message)")
      return
    }
  }
}

# Every check that needs no AWS call comes first.
$s = Read-Settings -Path $SettingsPath
$name = "$($s.project.name)-$environmentName"
$digest = $s.environments.$environmentName.gateway.refresher_image_digest
if (-not $digest) {
  Stop-Check ("environments.$environmentName.gateway.refresher_image_digest in config/settings.yaml is null. The check runs " +
    "Development's token-refresher image, so build and push it first (images/token-refresher/build.ps1).")
}
$region = $s.aws.region
$account = $s.aws.account_id
$image = "$account.dkr.ecr.$region.amazonaws.com/$($s.project.name)-token-refresher@$digest"
$checkScript = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'network-check.sh'))

if (-not $env:AWS_CONFIG_FILE) { $env:AWS_CONFIG_FILE = Join-Path $root '.aws\config' }
$awsArgs = @('--profile', $s.aws.sso_profile, '--region', $region, '--no-cli-pager', '--output', 'json')

# 1. The account, the VPC, and the attachment's association (N3 item 1).
try {
  $identity = Invoke-Aws @('sts', 'get-caller-identity')
} catch {
  Stop-Check "couldn't call AWS. Sign in with aws sso login --profile $($s.aws.sso_profile). $($_.Exception.Message)"
}
if ($identity.Account -ne $account) { Stop-Check "signed in to account $($identity.Account), not $account ($($s.aws.account_name))." }
try {
  $vpcs = @((Invoke-Aws @('ec2', 'describe-vpcs', '--filters', "Name=tag:Name,Values=$($s.network.vpc_name)")).Vpcs)
  if ($vpcs.Count -ne 1) { throw "found $($vpcs.Count) VPCs named $($s.network.vpc_name), not 1. Apply the network stack first (task 5)." }
  $vpcId = $vpcs[0].VpcId
  $attachments = @((Invoke-Aws @('ec2', 'describe-transit-gateway-attachments', '--filters',
        "Name=resource-id,Values=$vpcId", "Name=transit-gateway-id,Values=$($s.netops.transit_gateway_id)")).TransitGatewayAttachments |
      Where-Object { $_ -and $_.State -notin 'deleted', 'deleting' })
} catch {
  Stop-Check $_.Exception.Message
}
if ($attachments.Count -ne 1) { Stop-Check "found $($attachments.Count) attachments of $vpcId to $($s.netops.transit_gateway_id), not 1." }
$attachment = $attachments[0]
if ($attachment.State -ne 'available') { Stop-Check "the attachment $($attachment.TransitGatewayAttachmentId) is $($attachment.State), not available." }
if (-not $attachment.Association -or $attachment.Association.State -ne 'associated') {
  Stop-Check ("$($attachment.TransitGatewayAttachmentId) has no Transit Gateway route table association, so no traffic can reach " +
    'the VPC. That is N3 item 1, for DOT Netops. Nothing was changed.')
}
Add-Result 'N3 1' "Attachment $($attachment.TransitGatewayAttachmentId) is associated with Transit Gateway route table $($attachment.Association.TransitGatewayRouteTableId)" $true

# 2. Development's resources the task needs, with a targeted apply.
$environmentRoot = Join-Path $root "infra\envs\$environmentName"
Write-Host ''
Write-Host "Applying Development's network check resources in infra/envs/$environmentName. Terraform shows the plan and changes nothing until you answer yes."
terraform "-chdir=$environmentRoot" init -input=false
if ($LASTEXITCODE -ne 0) { Stop-Check "terraform init failed in infra/envs/$environmentName." }
$targets = @(Get-NetworkCheckTarget | ForEach-Object { "-target=$_" })
terraform "-chdir=$environmentRoot" apply @targets
if ($LASTEXITCODE -ne 0) { Stop-Check 'terraform apply failed or was cancelled. The check created nothing else.' }

try {
  $clusters = @((Invoke-Aws @('ecs', 'describe-clusters', '--clusters', $name)).clusters | Where-Object { $_ -and $_.status -eq 'ACTIVE' })
  if ($clusters.Count -ne 1) { throw "the ECS cluster $name isn't active." }
  $clusterArn = $clusters[0].clusterArn
  $serviceGroups = @((Invoke-Aws @('ec2', 'describe-security-groups', '--filters', "Name=vpc-id,Values=$vpcId", "Name=group-name,Values=$name-svc")).SecurityGroups)
  if ($serviceGroups.Count -ne 1) { throw "the security group $name-svc isn't in $vpcId." }
  $serviceGroupId = $serviceGroups[0].GroupId
  $executionRoleArn = (Invoke-Aws @('iam', 'get-role', '--role-name', "$name-exec")).Role.Arn
  $subnets = @((Invoke-Aws @('ec2', 'describe-subnets', '--filters', "Name=vpc-id,Values=$vpcId")).Subnets)
  $interfaces = @((Invoke-Aws @('ec2', 'describe-network-interfaces', '--filters', "Name=vpc-id,Values=$vpcId")).NetworkInterfaces)
} catch {
  Stop-Check $_.Exception.Message
}

# The network stack names each subnet <project>-<tier>-az<n>.
$azKeys = @(for ($i = 1; $i -le @($s.network.availability_zones).Count; $i++) { "az$i" })
function Get-TierSubnet([string] $Tier) {
  foreach ($az in $azKeys) {
    $subnet = $subnets | Where-Object { ($_.Tags | Where-Object Key -eq 'Name').Value -eq "$($s.project.name)-$Tier-$az" }
    if (-not $subnet) { Stop-Check "the subnet $($s.project.name)-$Tier-$az isn't in $vpcId." }
    [pscustomobject] @{ Az = $az; Id = $subnet.SubnetId; Cidr = $subnet.CidrBlock }
  }
}
$appSubnets = @(Get-TierSubnet 'app')
$albSubnets = @(Get-TierSubnet 'alb')
$transitGatewayEnis = @($interfaces | Where-Object InterfaceType -eq 'transit_gateway' | ForEach-Object NetworkInterfaceId)
if ($transitGatewayEnis.Count -eq 0) { Stop-Check "$vpcId has no Transit Gateway network interfaces." }
$workstation = Get-LocalAddress -Destination ($s.network.vpc_cidr -split '/')[0]

# 3 to 5. The tasks and the inbound tests, then the cleanup.
$groupName = "$name-network-check"
$tags = @{
  Name        = $groupName
  Project     = $s.project.tags.Project
  Environment = $environmentName
  Owner       = $s.project.tags.Owner
  ManagedBy   = 'verify/network-check.ps1'
}
$groupId = $null
$taskDefinitionArn = $null
$tasks = @()
$startedAt = [DateTime]::UtcNow
try {
  # A group left by an earlier run that was stopped before its cleanup.
  $leftover = @((Invoke-Aws @('ec2', 'describe-security-groups', '--filters', "Name=vpc-id,Values=$vpcId", "Name=group-name,Values=$groupName")).SecurityGroups)
  foreach ($g in $leftover) {
    Write-Host "Deleting $groupName ($($g.GroupId)), left by an earlier run."
    Remove-CheckGroup $g.GroupId
  }

  # Admits only TCP 443 from the state network, and has no egress of its own, so the
  # tasks' outbound traffic is only what their own group allows.
  $tagSpecification = 'ResourceType=security-group,Tags=[' + (($tags.Keys | Sort-Object | ForEach-Object { "{Key=$_,Value=$($tags[$_])}" }) -join ',') + ']'
  $groupId = (Invoke-Aws @('ec2', 'create-security-group', '--group-name', $groupName, '--vpc-id', $vpcId,
      '--description', "$name network check: TCP 443 from the state network (temporary)", '--tag-specifications', $tagSpecification)).GroupId
  Write-Host "Created the temporary security group $groupId."
  $null = Invoke-Aws @('ec2', 'revoke-security-group-egress', '--group-id', $groupId,
    '--ip-permissions', '[{"IpProtocol":"-1","IpRanges":[{"CidrIp":"0.0.0.0/0"}]}]')
  $ingress = @(@{ IpProtocol = 'tcp'; FromPort = 443; ToPort = 443
      PrefixListIds = @(@{ PrefixListId = $s.netops.state_network_prefix_list_id; Description = 'State network, network check' }) })
  $null = Invoke-Aws @('ec2', 'authorize-security-group-ingress', '--group-id', $groupId, '--ip-permissions', (ConvertTo-Json $ingress -Depth 5 -Compress))

  $environment = @{
    CHECK_URLS     = (Get-NetworkCheckUrl -OidcIssuer $s.oidc.issuer) -join ' '
    CHECK_DNS_NAME = $stateDnsName
    EGRESS_IP_URL  = $egressIpUrl
    LISTEN_PORT    = '443'
    LISTEN_SECONDS = "$ListenSeconds"
    BANNER         = 'claude-gateway-network-check'
  }
  $definition = New-NetworkCheckTaskDefinition -Family $groupName -Image $image -ExecutionRoleArn $executionRoleArn `
    -LogGroup "/ecs/$name" -Region $region -Script $checkScript -Environment $environment -Tags $tags
  $definitionFile = Join-Path ([IO.Path]::GetTempPath()) "network-check-$PID-$([guid]::NewGuid().ToString('N')).json"
  try {
    [IO.File]::WriteAllText($definitionFile, (ConvertTo-Json $definition -Depth 10), [Text.UTF8Encoding]::new($false))
    $taskDefinitionArn = (Invoke-Aws @('ecs', 'register-task-definition', '--cli-input-json', "file://$definitionFile")).taskDefinition.taskDefinitionArn
  } finally {
    Remove-Item $definitionFile -ErrorAction SilentlyContinue
  }
  Write-Host "Registered the temporary task definition $taskDefinitionArn."

  foreach ($subnet in $appSubnets) {
    $network = @{ awsvpcConfiguration = @{ subnets = @($subnet.Id); securityGroups = @($serviceGroupId, $groupId); assignPublicIp = 'DISABLED' } }
    $overrides = @{ containerOverrides = @(@{ name = 'network-check'; environment = @(@{ name = 'BANNER'; value = "claude-gateway-network-check $($subnet.Az)" }) }) }
    $run = Invoke-Aws @('ecs', 'run-task', '--cluster', $clusterArn, '--task-definition', $taskDefinitionArn, '--launch-type', 'FARGATE',
      '--platform-version', 'LATEST', '--network-configuration', (ConvertTo-Json $network -Depth 5 -Compress),
      '--overrides', (ConvertTo-Json $overrides -Depth 6 -Compress), '--started-by', 'network-check', '--propagate-tags', 'TASK_DEFINITION')
    if (@($run.failures).Count -gt 0 -or @($run.tasks).Count -eq 0) {
      Add-Result 'N3 2, 3' "$($subnet.Az) task started" $false "ECS refused to run it: $(ConvertTo-Json @($run.failures) -Compress)"
      continue
    }
    $tasks += [pscustomobject] @{ Az = $subnet.Az; Subnet = $subnet; Arn = $run.tasks[0].taskArn; Id = ($run.tasks[0].taskArn -split '/')[-1]
      Ip = $null; Eni = $null; Status = $null; Running = $false; Stopped = $false; Problem = $null; Log = $null }
  }

  # Each task is RUNNING once its image is pulled and its log stream exists.
  Write-Host "Waiting up to $TaskStartMinutes minutes for $($tasks.Count) tasks to start."
  $deadline = (Get-Date).AddMinutes($TaskStartMinutes)
  while ($true) {
    $pending = @($tasks | Where-Object { -not $_.Running -and -not $_.Stopped })
    if ($pending.Count -eq 0) { break }
    $described = @((Invoke-Aws (@('ecs', 'describe-tasks', '--cluster', $clusterArn, '--tasks') + @($pending.Arn))).tasks)
    foreach ($d in $described) {
      $t = $tasks | Where-Object Arn -eq $d.taskArn
      $details = @($d.attachments | Where-Object type -eq 'ElasticNetworkInterface' | ForEach-Object details)
      $ip = ($details | Where-Object name -eq 'privateIPv4Address').value
      if ($ip) { $t.Ip = $ip }
      $eni = ($details | Where-Object name -eq 'networkInterfaceId').value
      if ($eni) { $t.Eni = $eni }
      $t.Status = $d.lastStatus
      if ($d.lastStatus -eq 'RUNNING') { $t.Running = $true }
      elseif ($d.lastStatus -eq 'STOPPED') {
        $t.Stopped = $true
        $t.Problem = Get-TaskStopProblem -StoppedReason $d.stoppedReason -ContainerReason ((@($d.containers | ForEach-Object reason) | Where-Object { $_ }) -join '; ')
      }
    }
    if (@($tasks | Where-Object { -not $_.Running -and -not $_.Stopped }).Count -eq 0 -or (Get-Date) -ge $deadline) { break }
    Start-Sleep -Seconds $PollSeconds
  }
  foreach ($t in $tasks) {
    if ($t.Running) { Add-Result 'N3 2, 3' "$($t.Az) task started at $($t.Ip) in $($t.Subnet.Cidr), so it reached ECR and CloudWatch Logs" $true }
    elseif ($t.Stopped) { Add-Result 'N3 2, 3' "$($t.Az) task started" $false $t.Problem }
    else {
      Add-Result 'N3 2, 3' "$($t.Az) task started" $false ("still $($t.Status) after $TaskStartMinutes minutes, so ECS was still trying to pull its " +
        'image from ECR, which it reaches through the Transit Gateway and the shared services VPC. That points at N3 items 2 and 3: ' +
        'the shared services return path and the default route. The flow logs below show whether the pull attempts got replies.')
    }
  }

  # Each of the project's load balancer nodes. A connection shows that the state network
  # reaches its subnet and gets replies; the load balancer sends nothing until it's asked.
  foreach ($subnet in Get-LoadBalancerNode -Interfaces $interfaces -Subnet $albSubnets -Project $s.project.name) {
    if (@($subnet.Nodes).Count -eq 0) {
      Add-Result 'N3 2, 4' "$($subnet.Az) load balancer subnet ($($subnet.Cidr))" $false 'no load balancer node there to test'
      continue
    }
    foreach ($node in $subnet.Nodes) {
      $answer = Test-TcpPort -Address $node.Ip -Port 443 -TimeoutSeconds 5
      Add-Result 'N3 2, 4' "load balancer $($node.Name) in $($subnet.Az) ($($node.Ip)): TCP 443 from this workstation" ($answer.Status -eq 'Connected') $(if ($answer.Status -ne 'Connected') { "$($answer.Status): $($answer.Message)" })
    }
  }

  # Each task's listener answers with its banner, so a firewall answering in its place
  # doesn't pass. The listener starts a moment after the task does.
  foreach ($t in @($tasks | Where-Object Running)) {
    $expected = "claude-gateway-network-check $($t.Az)"
    $deadline = (Get-Date).AddMinutes(1)
    while ($true) {
      $answer = Test-TcpPort -Address $t.Ip -Port 443 -TimeoutSeconds 10
      if ($answer.Status -eq 'Connected' -or (Get-Date) -ge $deadline) { break }
      Start-Sleep -Seconds $PollSeconds
    }
    $passed = $answer.Status -eq 'Connected' -and $answer.Banner -eq $expected
    $detail = if ($passed) { "the task answered at $($t.Ip)" }
    elseif ($answer.Status -eq 'Connected') { "something other than the task answered at $($t.Ip): '$($answer.Banner)'" }
    else { "$($answer.Status) at $($t.Ip): $($answer.Message)" }
    Add-Result 'N3 2, 4' "$($t.Az) task: TCP 443 from this workstation ($workstation)" $passed $detail
  }

  # The outbound checks' results, from the task's log stream.
  foreach ($t in @($tasks | Where-Object Running)) {
    $stream = "network-check/network-check/$($t.Id)"
    $deadline = (Get-Date).AddMinutes(3)
    while ($true) {
      $events = try { @((Invoke-Aws @('logs', 'get-log-events', '--log-group-name', "/ecs/$name", '--log-stream-name', $stream, '--start-from-head')).events) } catch { @() }
      $t.Log = Read-NetworkCheckLog @($events | ForEach-Object message)
      if ($t.Log.Done -or (Get-Date) -ge $deadline) { break }
      Start-Sleep -Seconds $PollSeconds
    }
    foreach ($x in $t.Log.Results) {
      $item = switch ($x.Check) { 'https' { 'N3 3' } 'dns' { 'DNS' } 'egress-ip' { 'G2' } default { 'Task' } }
      Add-Result $item "$($t.Az) task: $($x.Check)" $x.Passed $x.Detail
    }
    if (-not $t.Log.Done) { Add-Result 'N3 3' "$($t.Az) task: outbound checks" $false "$stream had no CHECKS_DONE line after 3 minutes" }
    foreach ($caller in $t.Log.Inbound | Where-Object { $_ -ne $workstation }) {
      Write-Host "NOTE the $($t.Az) task saw the inbound test come from $caller, not this machine's $workstation, so something on the way translates addresses."
    }
  }
} catch {
  Add-Result 'Check' 'Run the tasks' $false $_.Exception.Message
} finally {
  Write-Host ''
  Write-Host 'Removing the temporary resources.'
  $running = @($tasks | Where-Object { -not $_.Stopped })
  foreach ($t in $running) {
    try { $null = Invoke-Aws @('ecs', 'stop-task', '--cluster', $clusterArn, '--task', $t.Arn, '--reason', 'network check finished') }
    catch { Write-Host "WARN couldn't stop $($t.Arn): $($_.Exception.Message)" }
  }
  # The group can be deleted only once the tasks' network interfaces are gone.
  $deadline = (Get-Date).AddMinutes(3)
  while ($running.Count -gt 0 -and (Get-Date) -lt $deadline) {
    try {
      $described = @((Invoke-Aws (@('ecs', 'describe-tasks', '--cluster', $clusterArn, '--tasks') + @($running.Arn))).tasks)
      if (@($described | Where-Object lastStatus -ne 'STOPPED').Count -eq 0) { break }
    } catch { break }
    Start-Sleep -Seconds $PollSeconds
  }
  if ($groupId) { Remove-CheckGroup $groupId }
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

# 6. The flow logs, on each task's own interface. A record's timestamp is the start of its
# aggregation window, up to 10 minutes before the traffic.
$workstations = @(@($workstation) + @($tasks | ForEach-Object { if ($_.Log) { $_.Log.Inbound } }) | Where-Object { $_ } | Sort-Object -Unique)
# A task that never started sent no inbound test, but its image pulls may show whether
# traffic leaves the VPC and whether replies come back.
$ranTasks = @($tasks | Where-Object Eni | ForEach-Object { [pscustomobject] @{ Name = $_.Az; Ip = $_.Ip; Eni = $_.Eni; Inbound = $_.Running } })
$flowStart = [DateTimeOffset]::new($startedAt).AddMinutes(-11).ToUnixTimeMilliseconds()
$flowLogGroup = "/vpc/$($s.project.name)/flow-logs"
$pattern = '[version, account, eni, source, destination, srcport, dstport, protocol, packets, bytes, start, end, action, status=OK]'
Write-Host ''
Write-Host "Waiting up to $FlowLogWaitMinutes minutes for the flow logs in $flowLogGroup. They arrive in batches of up to 10 minutes."
$deadline = (Get-Date).AddMinutes($FlowLogWaitMinutes)
while ($true) {
  $events = try {
    @((Invoke-Aws @('logs', 'filter-log-events', '--log-group-name', $flowLogGroup, '--start-time', "$flowStart", '--filter-pattern', $pattern)).events)
  } catch {
    Write-Host "WARN couldn't read the flow logs. $($_.Exception.Message)"
    @()
  }
  $records = @($events | ForEach-Object { ConvertFrom-FlowLogRecord $_.message })
  $evidence = @(Get-FlowLogEvidence -Records $records -Workstation $workstations -Task $ranTasks)
  $missing = @($evidence | Where-Object { -not $_.Found })
  if ($missing.Count -eq 0 -or (Get-Date) -ge $deadline) { break }
  Write-Host "  $($missing.Count) of $($evidence.Count) aren't in the flow logs yet. Checking again in a minute."
  Start-Sleep -Seconds 60
}
foreach ($e in $evidence) {
  $item = if ($e.Check -match 'in from') { 'N3 2, 4' } elseif ($e.Check -match 'out to') { 'N3 3' } else { 'N3 2' }
  Add-Result $item "Flow logs: $($e.Check)" $e.Found $(if (-not $e.Found) { "not on a Transit Gateway interface after $FlowLogWaitMinutes minutes" })
}

# The summary.
Write-Host ''
$egressIps = @($tasks | ForEach-Object { if ($_.Log) { $_.Log.EgressIp } } | Where-Object { $_ } | Sort-Object -Unique)
if ($egressIps.Count -gt 0) {
  Write-Host "Public egress IP, as Google sees it: $($egressIps -join ', '). Record it in the requirements' Confirmed environment (G2)."
}
$failed = @($results | Where-Object { -not $_.Passed })
if ($failed.Count -gt 0) {
  Write-Host "FAIL $($failed.Count) of $($results.Count) checks failed:"
  foreach ($f in $failed) { Write-Host "  [$($f.Item)] $($f.Check)$(if ($f.Detail) { ": $($f.Detail)" })" }
  exit 1
}
Write-Host "PASS every check passed ($($results.Count)). N3 is complete: the attachment is associated, traffic from the state network reaches both Availability Zones on TCP 443, and the tasks reach the internet and get replies."
exit 0
