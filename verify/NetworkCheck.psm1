# The network check's logic that needs no AWS call (task 12, verification step 1).
# verify/network-check.ps1 makes the AWS calls and passes the results in.

# The Development resources the network check applies with -target, as addresses in the
# environment root. infra/modules/gateway/tests/inputs.tftest.hcl plans the same list
# with every pending setting null, and NetworkCheck.tests.ps1 checks that the two match.
# The tasks' HTTPS egress rule is listed because Terraform removes a new group's default
# egress rule, so the group alone lets the task reach nothing.
function Get-NetworkCheckTarget {
  @(
    'aws_kms_key.this',
    'aws_cloudwatch_log_group.gateway',
    'aws_security_group.alb',
    'aws_security_group.service',
    'aws_security_group.database',
    'aws_vpc_security_group_egress_rule.service_https_out',
    'aws_iam_role.execution',
    'aws_iam_role_policy.execution',
    'aws_ecs_cluster.this'
  ) | ForEach-Object { "module.gateway.$_" }
}

# The URLs the task checks over HTTPS: every host in the design's Egress table, in its
# order, which NetworkCheck.tests.ps1 compares with the table. The IdP's hosts aren't known
# until oidc.issuer is (G8); once it is, its discovery document is checked too. The S3
# layer bucket is reached through the gateway endpoint, not the Transit Gateway, but it's
# checked anyway, because the task can't start without it.
function Get-NetworkCheckUrl([string] $OidcIssuer) {
  $hosts = @(
    'sts.us-east-2.amazonaws.com'
    'sts.googleapis.com'
    'iamcredentials.googleapis.com'
    'aiplatform.us.rep.googleapis.com'
    'bedrock-runtime.us-east-2.amazonaws.com'
    'api.ecr.us-east-2.amazonaws.com'
    '577881328002.dkr.ecr.us-east-2.amazonaws.com'
    'prod-us-east-2-starport-layer-bucket.s3.us-east-2.amazonaws.com'
    'secretsmanager.us-east-2.amazonaws.com'
    'logs.us-east-2.amazonaws.com'
  )
  $hosts | ForEach-Object { "https://$_/" }
  if ($OidcIssuer) { "$($OidcIssuer.TrimEnd('/'))/.well-known/openid-configuration" }
}

# The one-off task's definition, as the object register-task-definition takes in
# --cli-input-json. It has no task role, so the check has no AWS permissions. Its one
# container runs $Script with sh -c, as user 65532 on a read-only root filesystem like the
# gateway's containers (Requirement 8.8). Port 443 is below 1024, so the task lowers
# net.ipv4.ip_unprivileged_port_start to 443 for that user to listen on it.
function New-NetworkCheckTaskDefinition {
  param(
    [Parameter(Mandatory)] [string] $Family,
    [Parameter(Mandatory)] [string] $Image,
    [Parameter(Mandatory)] [string] $ExecutionRoleArn,
    [Parameter(Mandatory)] [string] $LogGroup,
    [Parameter(Mandatory)] [string] $Region,
    [Parameter(Mandatory)] [string] $Script,
    [hashtable] $Environment = @{},
    [hashtable] $Tags = @{}
  )
  [ordered] @{
    family                  = $Family
    requiresCompatibilities = @('FARGATE')
    networkMode             = 'awsvpc'
    cpu                     = '256'
    memory                  = '512'
    executionRoleArn        = $ExecutionRoleArn
    runtimePlatform         = [ordered] @{ operatingSystemFamily = 'LINUX'; cpuArchitecture = 'X86_64' }
    containerDefinitions    = @(
      [ordered] @{
        name                   = 'network-check'
        image                  = $Image
        essential              = $true
        user                   = '65532:65532'
        readonlyRootFilesystem = $true
        entryPoint             = @('/bin/sh', '-c')
        command                = @($Script)
        environment            = @($Environment.Keys | Sort-Object | ForEach-Object { [ordered] @{ name = $_; value = [string] $Environment[$_] } })
        portMappings           = @([ordered] @{ containerPort = 443; protocol = 'tcp' })
        systemControls         = @([ordered] @{ namespace = 'net.ipv4.ip_unprivileged_port_start'; value = '443' })
        stopTimeout            = 10
        logConfiguration       = [ordered] @{
          logDriver = 'awslogs'
          options   = [ordered] @{
            'awslogs-group'         = $LogGroup
            'awslogs-region'        = $Region
            'awslogs-stream-prefix' = 'network-check'
          }
        }
      }
    )
    tags                    = @($Tags.Keys | Sort-Object | ForEach-Object { [ordered] @{ key = $_; value = [string] $Tags[$_] } })
  }
}

# Reads the task's log lines (verify/network-check.sh): each RESULT line as Passed, Check,
# and Detail; the callers of the inbound test; the egress IP; and whether CHECKS_DONE was
# reached, with its failure count.
function Read-NetworkCheckLog([AllowEmptyCollection()] [string[]] $Lines) {
  $results = [Collections.Generic.List[object]]::new()
  $inbound = [Collections.Generic.List[string]]::new()
  $done = $false
  $failed = $null
  $egressIp = $null
  foreach ($line in $Lines) {
    if ($line -match '^RESULT (?<status>PASS|FAIL) (?<check>\S+) ?(?<detail>.*)$') {
      $r = [pscustomobject] @{ Passed = $Matches.status -eq 'PASS'; Check = $Matches.check; Detail = $Matches.detail }
      $results.Add($r)
      if ($r.Check -eq 'egress-ip' -and $r.Passed) { $egressIp = $r.Detail }
    } elseif ($line -match '^INBOUND (?<ip>\S+)$') {
      $inbound.Add($Matches.ip)
    } elseif ($line -match '^CHECKS_DONE failed=(?<n>\d+)$') {
      $done = $true
      $failed = [int] $Matches.n
    }
  }
  [pscustomobject] @{ Results = $results.ToArray(); Inbound = $inbound.ToArray(); EgressIp = $egressIp; Done = $done; Failed = $failed }
}

# Opens a TCP connection to $Address:$Port and reads one line, the listener's banner.
# Status is Connected, Refused (something answered with a reset: the host, or a firewall
# rejecting), TimedOut (nothing answered: dropped on the way, or no host), or Error.
function Test-TcpPort([Parameter(Mandatory)] [string] $Address, [Parameter(Mandatory)] [int] $Port, [int] $TimeoutSeconds = 10) {
  $client = [Net.Sockets.TcpClient]::new()
  try {
    $connect = $client.ConnectAsync($Address, $Port)
    if (-not $connect.Wait([TimeSpan]::FromSeconds($TimeoutSeconds))) {
      return [pscustomobject] @{ Status = 'TimedOut'; Banner = $null; Message = "no answer in $TimeoutSeconds s" }
    }
    $stream = $client.GetStream()
    $stream.ReadTimeout = $TimeoutSeconds * 1000
    $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::ASCII)
    $banner = try { $reader.ReadLine() } catch { $null }
    [pscustomobject] @{ Status = 'Connected'; Banner = $banner; Message = $null }
  } catch {
    $e = $_.Exception
    while ($e.InnerException) { $e = $e.InnerException }
    $status = if ($e -is [Net.Sockets.SocketException] -and $e.SocketErrorCode -eq 'ConnectionRefused') { 'Refused' }
    elseif ($e -is [Net.Sockets.SocketException] -and $e.SocketErrorCode -eq 'TimedOut') { 'TimedOut' }
    else { 'Error' }
    [pscustomobject] @{ Status = $status; Banner = $null; Message = $e.Message }
  } finally {
    $client.Dispose()
  }
}

# The address this machine sends from to reach $Destination: the source address flow logs
# show for the inbound tests. A UDP socket's connect only picks the route; it sends nothing.
function Get-LocalAddress([Parameter(Mandatory)] [string] $Destination) {
  $udp = [Net.Sockets.UdpClient]::new()
  try {
    $udp.Connect($Destination, 443)
    $udp.Client.LocalEndPoint.Address.ToString()
  } finally {
    $udp.Dispose()
  }
}

# The project's load balancer nodes in each load balancer subnet, from the VPC's network
# interfaces: one per enabled Availability Zone, described "ELB app/<name>/<id>". Each
# subnet in $Subnet (Az, Id, Cidr) comes back with its Nodes (Name, Ip), which may be
# none. Connecting to a node from the state network shows that the state network reaches
# that subnet and gets replies. An unused address can't show it: flow logs record nothing
# for an address no network interface has.
function Get-LoadBalancerNode {
  param(
    [AllowEmptyCollection()] [object[]] $Interfaces,
    [Parameter(Mandatory)] [object[]] $Subnet,
    [Parameter(Mandatory)] [string] $Project
  )
  $pattern = '^ELB app/(?<name>' + [regex]::Escape($Project) + '-[a-z]+-alb)/[0-9a-f]+$'
  foreach ($s in $Subnet) {
    $nodes = @($Interfaces | Where-Object { $_ -and $_.SubnetId -eq $s.Id -and $_.Description -match $pattern } |
        ForEach-Object { [pscustomobject] @{ Name = [regex]::Match($_.Description, $pattern).Groups['name'].Value; Ip = $_.PrivateIpAddress } })
    [pscustomobject] @{ Az = $s.Az; Id = $s.Id; Cidr = $s.Cidr; Nodes = $nodes }
  }
}

# One VPC flow log record in the default format, or nothing for a NODATA or SKIPDATA
# record, which has no traffic.
function ConvertFrom-FlowLogRecord([Parameter(Mandatory)] [string] $Message) {
  $f = $Message.Trim() -split '\s+'
  if ($f.Count -lt 14 -or $f[13] -ne 'OK') { return }
  [pscustomobject] @{
    Eni             = $f[2]
    Source          = $f[3]
    Destination     = $f[4]
    SourcePort      = [int] $f[5]
    DestinationPort = [int] $f[6]
    Protocol        = [int] $f[7]
    Start           = [DateTimeOffset]::FromUnixTimeSeconds([long] $f[10]).UtcDateTime
    End             = [DateTimeOffset]::FromUnixTimeSeconds([long] $f[11]).UtcDateTime
    Action          = $f[12]
  }
}

# True when $Address is a public IPv4 address: not private (RFC 1918), shared (RFC 6598),
# loopback, or link-local. Replies from DOT Netops' private addresses outside the VPC don't
# show that the internet path works.
function Test-PublicAddress([string] $Address) {
  -not (@('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '100.64.0.0/10', '127.0.0.0/8', '169.254.0.0/16') |
      Where-Object { Test-InCidr $Address $_ })
}

function Test-InCidr([string] $Address, [string] $Cidr) {
  $network, $bits = $Cidr -split '/'
  $toNumber = { param($ip) $b = [Net.IPAddress]::Parse($ip).GetAddressBytes(); [Array]::Reverse($b); [BitConverter]::ToUInt32($b, 0) }
  $mask = if ([int] $bits -eq 0) { [uint32] 0 } else { [uint32] ([uint32]::MaxValue -shl (32 - [int] $bits)) }
  ((& $toNumber $Address) -band $mask) -eq ((& $toNumber $network) -band $mask)
}

# What the flow logs show for each task, as one Check and Found per item, each accepted TCP
# on the task's own network interface: 443 in from the workstation (any of its addresses in
# $Workstation), out to public internet addresses, and replies back from them. A Transit
# Gateway interface logs its own address in place of the far end, so only the task's
# interface shows where its traffic went (VPC user guide, "Flow log record examples",
# traffic through a transit gateway). Private addresses outside the VPC, such as DOT
# Netops', don't count as the internet.
function Get-FlowLogEvidence {
  param(
    [AllowEmptyCollection()] [object[]] $Records,
    [Parameter(Mandatory)] [string[]] $Workstation,
    [object[]] $Task = @()
  )
  $accepted = @($Records | Where-Object { $_ -and $_.Action -eq 'ACCEPT' -and $_.Protocol -eq 6 })
  foreach ($t in $Task) {
    $own = @($accepted | Where-Object Eni -eq $t.Eni)
    # A task with Inbound $false never started, so no inbound test reached it, but its
    # image pulls may still show outbound traffic.
    if ($t.Inbound -ne $false) {
      [pscustomobject] @{
        Check = "$($t.Name) task: in from the workstation"
        Found = [bool] ($own | Where-Object { $_.Source -in $Workstation -and $_.Destination -eq $t.Ip -and $_.DestinationPort -eq 443 })
      }
    }
    [pscustomobject] @{
      Check = "$($t.Name) task: out to the internet"
      Found = [bool] ($own | Where-Object { $_.Source -eq $t.Ip -and $_.DestinationPort -eq 443 -and (Test-PublicAddress $_.Destination) })
    }
    [pscustomobject] @{
      Check = "$($t.Name) task: replies from the internet"
      Found = [bool] ($own | Where-Object { $_.Destination -eq $t.Ip -and $_.SourcePort -eq 443 -and (Test-PublicAddress $_.Source) })
    }
  }
}

# Why a task stopped, in words. A task that can't pull its image, create its log stream,
# or read a secret couldn't reach AWS through the Transit Gateway, because the VPC has no
# NAT gateway or interface endpoints: everything goes through the shared services VPC.
function Get-TaskStopProblem([string] $StoppedReason, [string] $ContainerReason) {
  $all = (@($StoppedReason, $ContainerReason) | Where-Object { $_ }) -join ': '
  # Only network symptoms: a pull error for a missing image or a denied permission is
  # something else.
  if ($all -match 'i/o timeout|context deadline exceeded|connection timed out|send request failed|no route to host') {
    return ("The task couldn't start because it couldn't reach AWS (ECR, CloudWatch Logs, or Secrets Manager) through the Transit " +
      "Gateway and the shared services VPC. That is N3 items 2 and 3: propagation into the shared services return path, and " +
      "the default route. ECS said: $all")
  }
  $all
}

Export-ModuleMember -Function Get-NetworkCheckTarget, Get-NetworkCheckUrl, New-NetworkCheckTaskDefinition, Read-NetworkCheckLog,
  Test-TcpPort, Get-LocalAddress, Get-LoadBalancerNode, ConvertFrom-FlowLogRecord, Get-FlowLogEvidence, Get-TaskStopProblem
