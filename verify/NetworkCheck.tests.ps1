# Tests for verify/NetworkCheck.psm1 (task 12): the network check's logic that needs no
# AWS call, no Docker, and no network beyond this machine's loopback address.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
  Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
  Import-Module (Join-Path $PSScriptRoot 'NetworkCheck.psm1') -Force
}

Describe 'Get-NetworkCheckTarget' {
  It 'lists the same resources as the gateway module test that plans them with every pending setting null' {
    # infra/modules/gateway/tests/inputs.tftest.hcl proves these plan while the GCP and IdP
    # settings are null, so the script may target only what that test targets.
    $hcl = (Get-Content -Raw (Join-Path $root 'infra\modules\gateway\tests\inputs.tftest.hcl')) -replace '(?m)^\s*#.*$', ''
    $run = Get-TerraformBlock -Code $hcl -Header 'run\s+"network_check_resources_plan_with_pending_values"'
    $run | Should -Not -BeNullOrEmpty
    $list = [regex]::Match($run, '(?s)target\s*=\s*\[(?<items>.*?)\]').Groups['items'].Value
    $tested = @($list -split '[,\s]+' | Where-Object { $_ })
    $tested.Count | Should -BeGreaterThan 0

    Get-NetworkCheckTarget | Should -Be ($tested | ForEach-Object { "module.gateway.$_" })
  }
}

Describe 'Get-NetworkCheckUrl' {
  It 'lists every host in the design''s Egress table, over HTTPS, in the table''s order' {
    $design = Get-Content -Raw (Join-Path $root '.kiro\specs\claude-gateway-aws\design.md')
    $egress = [regex]::Match($design, '(?ms)^### Egress\r?\n(.*?)^#{2,3} ').Groups[1].Value
    # The IdP's row names a setting, not a host; -OidcIssuer covers it.
    $rows = @($egress -split '\r?\n' | Where-Object { $_ -match '^\| ' -and $_ -notmatch '^\| (Host|-|IdP) ' })
    $hosts = @($rows | ForEach-Object { [regex]::Matches(($_ -split '\|')[1], '`([^`]+\.[^`]+)`') | ForEach-Object { $_.Groups[1].Value } })
    $hosts.Count | Should -BeGreaterThan 5

    Get-NetworkCheckUrl | Should -Be ($hosts | ForEach-Object { "https://$_/" })
  }

  It 'adds the IdP''s discovery document once oidc.issuer is set' {
    $urls = Get-NetworkCheckUrl -OidcIssuer 'https://login.example.gov/realms/state/'
    $urls[-1] | Should -Be 'https://login.example.gov/realms/state/.well-known/openid-configuration'
  }
}

Describe 'New-NetworkCheckTaskDefinition' {
  BeforeAll {
    $script:td = New-NetworkCheckTaskDefinition -Family 'claude-gateway-dev-network-check' `
      -Image '577881328002.dkr.ecr.us-east-2.amazonaws.com/claude-gateway-token-refresher@sha256:abc' `
      -ExecutionRoleArn 'arn:aws:iam::577881328002:role/claude-gateway-dev-exec' -LogGroup '/ecs/claude-gateway-dev' `
      -Region 'us-east-2' -Script 'echo hello' -Environment @{ LISTEN_PORT = '443'; BANNER = 'x' } -Tags @{ Name = 'claude-gateway-dev-network-check' }
    $script:c = $td.containerDefinitions[0]
  }

  It 'is a small Fargate task with no task role, so the check has no AWS permissions' {
    $td.requiresCompatibilities | Should -Be 'FARGATE'
    $td.networkMode | Should -Be 'awsvpc'
    $td.cpu, $td.memory | Should -Be '256', '512'
    $td.runtimePlatform.operatingSystemFamily, $td.runtimePlatform.cpuArchitecture | Should -Be 'LINUX', 'X86_64'
    $td.executionRoleArn | Should -Be 'arn:aws:iam::577881328002:role/claude-gateway-dev-exec'
    $td.Contains('taskRoleArn') | Should -BeFalse
  }

  It 'runs the script with sh -c as user 65532 on a read-only root filesystem, like the gateway''s containers' {
    @($td.containerDefinitions).Count | Should -Be 1
    $c.name | Should -Be 'network-check'
    $c.essential | Should -BeTrue
    $c.image | Should -Be '577881328002.dkr.ecr.us-east-2.amazonaws.com/claude-gateway-token-refresher@sha256:abc'
    $c.user | Should -Be '65532:65532'
    $c.readonlyRootFilesystem | Should -BeTrue
    $c.entryPoint | Should -Be '/bin/sh', '-c'
    $c.command | Should -Be 'echo hello'
  }

  It 'lets that user listen on 443, and on nothing lower' {
    $c.portMappings | Should -HaveCount 1
    $c.portMappings[0].containerPort, $c.portMappings[0].protocol | Should -Be 443, 'tcp'
    $c.systemControls | Should -HaveCount 1
    $c.systemControls[0].namespace, $c.systemControls[0].value | Should -Be 'net.ipv4.ip_unprivileged_port_start', '443'
  }

  It 'logs to the environment''s log group under the network-check prefix, and passes the settings as environment variables' {
    $c.logConfiguration.logDriver | Should -Be 'awslogs'
    $c.logConfiguration.options.'awslogs-group' | Should -Be '/ecs/claude-gateway-dev'
    $c.logConfiguration.options.'awslogs-region' | Should -Be 'us-east-2'
    $c.logConfiguration.options.'awslogs-stream-prefix' | Should -Be 'network-check'
    ($c.environment | ForEach-Object { "$($_.name)=$($_.value)" }) | Should -Be 'BANNER=x', 'LISTEN_PORT=443'
    ($td.tags | ForEach-Object { "$($_.key)=$($_.value)" }) | Should -Be 'Name=claude-gateway-dev-network-check'
  }
}

Describe 'Read-NetworkCheckLog' {
  It 'reads each result, the callers, the egress IP, and whether the checks finished' {
    $log = Read-NetworkCheckLog @(
      'RESULT PASS listener port 443'
      'RESULT PASS https https://sts.googleapis.com/ http=404'
      'RESULT FAIL https https://iamcredentials.googleapis.com/ curl exit 28: Connection timed out'
      'INBOUND 10.115.140.139'
      'RESULT PASS egress-ip 52.14.1.2'
      'CHECKS_DONE failed=1'
      'something else'
    )
    $log.Done | Should -BeTrue
    $log.Failed | Should -Be 1
    $log.Results | Should -HaveCount 4
    $log.Results[2].Passed | Should -BeFalse
    $log.Results[2].Check | Should -Be 'https'
    $log.Results[2].Detail | Should -Be 'https://iamcredentials.googleapis.com/ curl exit 28: Connection timed out'
    $log.Inbound | Should -Be '10.115.140.139'
    $log.EgressIp | Should -Be '52.14.1.2'
  }

  It 'reports unfinished checks when CHECKS_DONE is missing' {
    $log = Read-NetworkCheckLog @('RESULT PASS listener port 443')
    $log.Done | Should -BeFalse
    $log.EgressIp | Should -BeNullOrEmpty
  }
}

Describe 'Test-TcpPort' {
  It 'connects and reads the banner from a listener' {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try {
      $port = $listener.LocalEndpoint.Port
      $accept = $listener.AcceptTcpClientAsync()
      $test = Start-ThreadJob { Test-TcpPort -Address 127.0.0.1 -Port $using:port -TimeoutSeconds 5 } -InitializationScript ([scriptblock]::Create("Import-Module '$(Join-Path $PSScriptRoot 'NetworkCheck.psm1')'"))
      if (-not $accept.Wait(15000)) { throw "Test-TcpPort never connected: $($test | Receive-Job -ErrorAction Continue 2>&1)" }
      $client = $accept.Result
      $bytes = [Text.Encoding]::ASCII.GetBytes("claude-gateway-network-check az1`n")
      $client.GetStream().Write($bytes, 0, $bytes.Length)
      $r = $test | Wait-Job -Timeout 15 | Receive-Job
      $client.Close()
    } finally {
      $listener.Stop()
    }
    $r.Status | Should -Be 'Connected'
    $r.Banner | Should -Be 'claude-gateway-network-check az1'
  }

  It 'reports Refused for a port nothing listens on' {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = $listener.LocalEndpoint.Port
    $listener.Stop()
    (Test-TcpPort -Address 127.0.0.1 -Port $port -TimeoutSeconds 5).Status | Should -Be 'Refused'
  }
}

Describe 'Get-LocalAddress' {
  It 'returns the address this machine sends from to reach a destination' {
    Get-LocalAddress -Destination 127.0.0.1 | Should -Be '127.0.0.1'
  }
}

Describe 'Get-LoadBalancerNode' {
  BeforeAll {
    function New-Interface([string] $Ip, [string] $Subnet, [string] $Description, [string] $Type = 'interface') {
      [pscustomobject] @{ PrivateIpAddress = $Ip; SubnetId = $Subnet; Description = $Description; InterfaceType = $Type }
    }
    $script:subnets = @(
      [pscustomobject] @{ Az = 'az1'; Id = 'subnet-alb-az1'; Cidr = '10.231.230.128/26' }
      [pscustomobject] @{ Az = 'az2'; Id = 'subnet-alb-az2'; Cidr = '10.231.231.128/26' }
    )
  }

  It 'lists each subnet''s load balancer nodes, and none where a load balancer has no node' {
    # The load balancers on December 3, 2026: each had a node only in us-east-2a.
    $interfaces = @(
      New-Interface '10.231.230.184' 'subnet-alb-az1' 'ELB app/claude-gateway-dev-alb/2acc90dc963d9359'
      New-Interface '10.231.230.146' 'subnet-alb-az1' 'ELB app/claude-gateway-prod-alb/3515b0eb1f0e6038'
      New-Interface '10.231.230.237' 'subnet-tgw-az1' 'Network Interface for Transit Gateway Attachment tgw-attach-0f0dfd97dca1a604f' 'transit_gateway'
      New-Interface '10.231.230.93' 'subnet-app-az1' 'arn:aws:ecs:us-east-2:577881328002:attachment/x'
      New-Interface '10.231.230.150' 'subnet-alb-az1' 'ELB app/someone-elses-alb/1234567890abcdef'
    )
    $r = @(Get-LoadBalancerNode -Interfaces $interfaces -Subnet $subnets -Project 'claude-gateway')
    $r.Az | Should -Be 'az1', 'az2'
    $r[0].Cidr | Should -Be '10.231.230.128/26'
    ($r[0].Nodes | ForEach-Object { "$($_.Name) $($_.Ip)" }) | Should -Be 'claude-gateway-dev-alb 10.231.230.184', 'claude-gateway-prod-alb 10.231.230.146'
    @($r[1].Nodes) | Should -HaveCount 0
  }
}

Describe 'ConvertFrom-FlowLogRecord' {
  It 'reads a default-format record' {
    $r = ConvertFrom-FlowLogRecord '2 577881328002 eni-0190cd2f356893080 10.115.140.139 10.231.230.190 51234 443 6 3 180 1764603000 1764603060 ACCEPT OK'
    $r.Eni, $r.Source, $r.Destination | Should -Be 'eni-0190cd2f356893080', '10.115.140.139', '10.231.230.190'
    $r.SourcePort, $r.DestinationPort, $r.Protocol | Should -Be 51234, 443, 6
    $r.Action | Should -Be 'ACCEPT'
    $r.Start | Should -Be ([DateTimeOffset]::FromUnixTimeSeconds(1764603000).UtcDateTime)
  }

  It 'returns nothing for NODATA and SKIPDATA records' {
    ConvertFrom-FlowLogRecord '2 577881328002 eni-0190cd2f356893080 - - - - - - - 1764603000 1764603060 - NODATA' | Should -BeNullOrEmpty
    ConvertFrom-FlowLogRecord '2 577881328002 eni-0190cd2f356893080 - - - - - - - 1764603000 1764603060 - SKIPDATA' | Should -BeNullOrEmpty
  }
}

Describe 'Get-FlowLogEvidence' {
  BeforeAll {
    $script:tasks = @([pscustomobject] @{ Name = 'az1'; Ip = '10.231.230.10'; Eni = 'eni-task1' })
    function ConvertFrom-Line([string] $Line, [string] $Action = 'ACCEPT') {
      ConvertFrom-FlowLogRecord "2 577881328002 $Line 6 3 180 1764603000 1764603060 $Action OK"
    }
  }

  It 'reads a task''s traffic from its own interface, as AWS logs it' {
    # A Transit Gateway interface logs its own address in place of the far end, so only the
    # task's own interface shows the real addresses (VPC user guide, "Flow log record
    # examples", traffic through a transit gateway).
    $records = @(
      ConvertFrom-Line 'eni-task1 10.115.140.139 10.231.230.10 51000 443'
      ConvertFrom-Line 'eni-task1 10.231.230.10 3.16.115.162 40000 443'
      ConvertFrom-Line 'eni-task1 3.16.115.162 10.231.230.10 443 40000'
      ConvertFrom-Line 'eni-tgw1 10.231.230.10 10.231.230.237 40000 443'
    )
    $e = @{}
    Get-FlowLogEvidence -Records $records -Workstation '10.115.140.139' -Task $tasks | ForEach-Object { $e[$_.Check] = $_.Found }
    $e.Keys | Should -HaveCount 3
    $e['az1 task: in from the workstation'] | Should -BeTrue
    $e['az1 task: out to the internet'] | Should -BeTrue
    $e['az1 task: replies from the internet'] | Should -BeTrue
  }

  It 'counts only public addresses as the internet, not private ones outside the VPC' {
    # The run on December 3, 2026: replies came from Netops' private addresses, and none
    # from public ones such as the ECR registry, so the internet path was still broken.
    $records = @(
      ConvertFrom-Line 'eni-task1 10.231.230.10 10.231.196.124 40000 443'
      ConvertFrom-Line 'eni-task1 10.231.196.124 10.231.230.10 443 40000'
      ConvertFrom-Line 'eni-task1 10.231.230.10 172.20.1.5 40001 443'
      ConvertFrom-Line 'eni-task1 192.168.1.9 10.231.230.10 443 40002'
    )
    $e = @{}
    Get-FlowLogEvidence -Records $records -Workstation '10.115.140.139' `
      -Task @([pscustomobject] @{ Name = 'az1'; Ip = '10.231.230.10'; Eni = 'eni-task1'; Inbound = $false }) | ForEach-Object { $e[$_.Check] = $_.Found }
    $e['az1 task: out to the internet'] | Should -BeFalse
    $e['az1 task: replies from the internet'] | Should -BeFalse
  }

  It 'looks only for outbound traffic from a task that never started, because no inbound test reached it' {
    # The first run, on December 1, 2026: the image pull left the VPC, and nothing came back.
    $records = @(ConvertFrom-Line 'eni-task1 10.231.230.10 3.16.115.162 40000 443')
    $e = @(Get-FlowLogEvidence -Records $records -Workstation '10.115.140.139' `
        -Task @([pscustomobject] @{ Name = 'az1'; Ip = '10.231.230.10'; Eni = 'eni-task1'; Inbound = $false }))
    $e.Check | Should -Be 'az1 task: out to the internet', 'az1 task: replies from the internet'
    $e.Found | Should -Be $true, $false
  }

  It 'accepts any of several workstation addresses, such as the one the task saw when a firewall translates it' {
    # On December 3, 2026 the load balancers saw the workstation as 10.226.90.193.
    $records = @(ConvertFrom-Line 'eni-task1 10.226.90.193 10.231.230.10 51000 443')
    $e = Get-FlowLogEvidence -Records $records -Workstation '10.115.140.139', '10.226.90.193' -Task $tasks
    ($e | Where-Object Check -eq 'az1 task: in from the workstation').Found | Should -BeTrue
  }

  It 'counts nothing rejected, on another port, from inside the VPC, or on another interface' {
    $records = @(
      # Rejected by the task's security group.
      ConvertFrom-Line 'eni-task1 10.115.140.139 10.231.230.10 51000 443' 'REJECT'
      # Not HTTPS.
      ConvertFrom-Line 'eni-task1 10.231.230.10 142.250.1.1 40000 80'
      # From another subnet of the VPC, not the internet.
      ConvertFrom-Line 'eni-task1 10.231.231.5 10.231.230.10 443 40000'
      # Another task's interface, and a Transit Gateway interface, for this task's address.
      ConvertFrom-Line 'eni-task2 10.231.230.10 142.250.1.1 40001 443'
      ConvertFrom-Line 'eni-tgw2 142.250.1.1 10.231.230.10 443 40001'
    )
    $found = @(Get-FlowLogEvidence -Records $records -Workstation '10.115.140.139' -Task $tasks | Where-Object Found)
    $found.Check | Should -BeNullOrEmpty
  }
}

Describe 'Get-TaskStopProblem' {
  It 'explains an image pull timeout as egress through the Transit Gateway not working' {
    $m = Get-TaskStopProblem -StoppedReason 'Task failed to start' `
      -ContainerReason 'CannotPullContainerError: pull image manifest has been retried 7 time(s): failed to resolve ref 577881328002.dkr.ecr.us-east-2.amazonaws.com/claude-gateway-token-refresher@sha256:abc: dial tcp 3.12.1.1:443: i/o timeout'
    $m | Should -Match 'CannotPullContainerError'
    $m | Should -Match 'Transit Gateway'
    $m | Should -Match 'items 2 and 3'
  }

  It 'explains a log or secret setup failure the same way' {
    Get-TaskStopProblem -StoppedReason 'ResourceInitializationError: failed to validate logger args: create stream has been retried 1 times: failed to create Cloudwatch log stream: RequestError: send request failed caused by: Post "https://logs.us-east-2.amazonaws.com/": dial tcp 3.12.1.1:443: i/o timeout' |
      Should -Match 'Transit Gateway'
  }

  It 'doesn''t blame the network for an image that isn''t there' {
    $reason = 'CannotPullContainerError: pull image manifest has been retried 7 time(s): 577881328002.dkr.ecr.us-east-2.amazonaws.com/claude-gateway-token-refresher@sha256:abc: not found'
    Get-TaskStopProblem -StoppedReason 'Task failed to start' -ContainerReason $reason | Should -Be "Task failed to start: $reason"
  }

  It 'passes any other reason through unchanged' {
    Get-TaskStopProblem -StoppedReason 'Essential container in task exited' | Should -Be 'Essential container in task exited'
  }
}
