# Tests for verify/network-check.ps1 (task 12). aws and terraform are replaced by stubs
# that answer the way AWS does. The terraform stub records init and apply and passes
# everything else to the real Terraform, which Read-Settings needs. While the tests run,
# PATH reaches only Terraform and System32, so the real aws can't be reached. The stubs'
# state lives in global variables, because the script and its modules look up aws and
# terraform from their own scopes.
#
# The tasks' addresses and the load balancer subnets are on this machine's loopback
# network, so the inbound tests connect to listeners these tests run, or to nothing, and no
# packet leaves the machine.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
  Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
  Import-Module (Join-Path $PSScriptRoot 'NetworkCheck.psm1') -Force
  $script:check = Join-Path $PSScriptRoot 'network-check.ps1'
  $global:NcRealTerraform = (Get-Command terraform.exe -CommandType Application | Select-Object -First 1).Source
  # The address the script finds for this machine, which the stub's flow logs must use.
  $script:workstation = Get-LocalAddress -Destination '10.231.230.10'
  $script:attachment = 'tgw-attach-0f0dfd97dca1a604f'

  # Runs network-check.ps1 with no waiting, and returns its exit code and output.
  function Invoke-Check([hashtable] $Parameters = @{}) {
    $all = @{ PollSeconds = 0; FlowLogWaitMinutes = 0; ListenSeconds = 60 }
    foreach ($k in $Parameters.Keys) { $all[$k] = $Parameters[$k] }
    $output = & $check @all *>&1 | Out-String
    [pscustomobject] @{ ExitCode = $LASTEXITCODE; Output = $output }
  }

  function Get-AwsCall([string] $Operation) { @($global:NcStub.Calls | Where-Object Operation -eq $Operation) }

  # The value after $Name in one recorded aws call.
  function Get-ArgValue([object] $Call, [string] $Name) {
    $a = @($Call.Args)
    $i = [array]::IndexOf($a, $Name)
    if ($i -ge 0) { $a[$i + 1] }
  }

  # A flow log record on network interface $Eni. A task's own interface logs the real
  # addresses; a Transit Gateway interface logs its own address for the far end.
  function New-FlowRecord([string] $Eni, [string] $Source, [string] $Destination, [int] $SourcePort, [int] $DestinationPort) {
    "2 577881328002 $Eni $Source $Destination $SourcePort $DestinationPort 6 3 180 1764603000 1764603060 ACCEPT OK"
  }

  # What a task that ran every check logs.
  function Get-PassingLog([string] $Az) {
    @(
      'RESULT PASS listener port 443'
      'RESULT PASS https https://sts.googleapis.com/ http=404'
      'RESULT PASS https https://sts.us-east-2.amazonaws.com/ http=302'
      "INBOUND $workstation"
      'RESULT PASS dns sfw.dot.state.oh.us 10.231.120.232 10.231.121.57'
      'RESULT PASS egress-ip 52.14.1.2'
      'CHECKS_DONE failed=0'
    )
  }
}

Describe 'verify/network-check.ps1' {
  BeforeEach {
    $script:savedEnv = @{ PATH = $env:PATH; AWS_CONFIG_FILE = $env:AWS_CONFIG_FILE }
    $null = Set-TerraformOnlyPath (Join-Path $TestDrive 'bin')
    $env:AWS_CONFIG_FILE = Join-Path $TestDrive 'no-profiles'
    Set-Content $env:AWS_CONFIG_FILE ''

    # What AWS holds. Each test changes what it needs.
    $global:NcStub = @{
      Calls               = [Collections.Generic.List[object]]::new()
      TerraformCalls      = [Collections.Generic.List[object]]::new()
      Association         = [pscustomobject] @{ TransitGatewayRouteTableId = 'tgw-rtb-034b936460031dc3e'; State = 'associated' }
      TaskMode            = 'running'
      Stopped             = @{}
      Ips                 = @{ az1 = '127.0.0.2'; az2 = '127.0.0.3' }
      # Development's load balancer nodes, by load balancer subnet. $null is no node there.
      AlbNodes            = @{ az1 = '127.0.0.5'; az2 = '127.0.0.6' }
      Logs                = @{ az1 = @(Get-PassingLog 'az1'); az2 = @(Get-PassingLog 'az2') }
      FlowRecords         = @()
      LeftoverGroup       = $false
      DeleteGroupFailures = 0
      TaskDefinition      = $null
    }

    function global:terraform {
      $s = $global:NcStub
      if ($args -contains 'init' -or $args -contains 'apply') {
        $s.TerraformCalls.Add([pscustomobject] @{ Args = @($args) })
        $global:LASTEXITCODE = 0
        return
      }
      $input | & $global:NcRealTerraform @args
    }

    function global:aws {
      $s = $global:NcStub
      $call = @($args)
      $s.Calls.Add([pscustomobject] @{ Operation = "$($args[0]) $($args[1])"; Args = $call })
      $global:LASTEXITCODE = 0
      $arg = { param($name) $i = [array]::IndexOf($call, $name); if ($i -ge 0) { $call[$i + 1] } }
      # Every value after --tasks, up to the next option.
      $taskArgs = {
        $i = [array]::IndexOf($call, '--tasks')
        if ($i -ge 0) { for ($j = $i + 1; $j -lt $call.Count -and "$($call[$j])" -notlike '--*'; $j++) { "$($call[$j])" } }
      }
      $azOf = { param($text) if ($text -match 'az1') { 'az1' } elseif ($text -match 'az2') { 'az2' } }
      $subnet = { param($az, $tier, $cidr) [pscustomobject] @{ SubnetId = "subnet-$tier-$az"; CidrBlock = $cidr; AvailabilityZoneId = "use2-$az"; Tags = @([pscustomobject] @{ Key = 'Name'; Value = "claude-gateway-$tier-$az" }) } }
      $task = {
        param($id)
        $az = & $azOf $id
        $stopped = $s.TaskMode -eq 'pull-fails' -or $s.Stopped[$id]
        [pscustomobject] @{
          taskArn       = "arn:aws:ecs:us-east-2:577881328002:task/claude-gateway-dev/$id"
          lastStatus    = if ($stopped) { 'STOPPED' } elseif ($s.TaskMode -eq 'pending') { 'PENDING' } else { 'RUNNING' }
          stoppedReason = if ($s.TaskMode -eq 'pull-fails') { 'Task failed to start' } elseif ($stopped) { 'Task stopped by user' }
          containers    = @([pscustomobject] @{
              name     = 'network-check'
              exitCode = if ($s.TaskMode -ne 'pull-fails' -and $stopped) { 0 }
              reason   = if ($s.TaskMode -eq 'pull-fails') { 'CannotPullContainerError: pull image manifest has been retried 7 time(s): failed to resolve ref: dial tcp 3.12.1.1:443: i/o timeout' }
            })
          attachments   = @([pscustomobject] @{
              type    = 'ElasticNetworkInterface'
              details = @(
                [pscustomobject] @{ name = 'networkInterfaceId'; value = "eni-task-$az" }
                [pscustomobject] @{ name = 'privateIPv4Address'; value = $s.Ips[$az] }
              )
            })
        }
      }
      switch ("$($args[0]) $($args[1])") {
        'sts get-caller-identity' { '{"Account":"577881328002","Arn":"arn:aws:sts::577881328002:assumed-role/AWSReservedSSO_AdministratorAccess_x/tester"}' }
        'ec2 describe-vpcs' { '{"Vpcs":[{"VpcId":"vpc-0ddd1300bbf50e43d","CidrBlock":"10.231.230.0/23"}]}' }
        'ec2 describe-transit-gateway-attachments' {
          @{ TransitGatewayAttachments = @([pscustomobject] @{ TransitGatewayAttachmentId = $attachment; State = 'available'; Association = $s.Association }) } | ConvertTo-Json -Depth 5
        }
        'ecs describe-clusters' { '{"clusters":[{"clusterArn":"arn:aws:ecs:us-east-2:577881328002:cluster/claude-gateway-dev","status":"ACTIVE"}]}' }
        'iam get-role' { '{"Role":{"Arn":"arn:aws:iam::577881328002:role/claude-gateway-dev-exec"}}' }
        'ec2 describe-subnets' {
          @{ Subnets = @(
              (& $subnet 'az1' 'app' '10.231.230.0/25'), (& $subnet 'az2' 'app' '10.231.231.0/25'),
              (& $subnet 'az1' 'alb' '127.0.1.0/26'), (& $subnet 'az2' 'alb' '127.0.2.0/26')) } | ConvertTo-Json -Depth 5
        }
        'ec2 describe-network-interfaces' {
          $enis = @(
            [pscustomobject] @{ NetworkInterfaceId = 'eni-tgw1'; InterfaceType = 'transit_gateway'; PrivateIpAddress = '10.231.230.237'; SubnetId = 'subnet-tgw-az1'; Description = 'Network Interface for Transit Gateway Attachment' }
            [pscustomobject] @{ NetworkInterfaceId = 'eni-tgw2'; InterfaceType = 'transit_gateway'; PrivateIpAddress = '10.231.231.231'; SubnetId = 'subnet-tgw-az2'; Description = 'Network Interface for Transit Gateway Attachment' }
          )
          foreach ($az in 'az1', 'az2') {
            if ($s.AlbNodes[$az]) { $enis += [pscustomobject] @{ NetworkInterfaceId = "eni-alb-$az"; InterfaceType = 'interface'; PrivateIpAddress = $s.AlbNodes[$az]; SubnetId = "subnet-alb-$az"; Description = 'ELB app/claude-gateway-dev-alb/2acc90dc963d9359' } }
          }
          @{ NetworkInterfaces = $enis } | ConvertTo-Json -Depth 5
        }
        'ec2 describe-security-groups' {
          $filters = ($call | Where-Object { "$_" -like 'Name=group-name*' }) -join ' '
          if ($filters -match 'claude-gateway-dev-svc') { '{"SecurityGroups":[{"GroupId":"sg-svc"}]}' }
          elseif ($filters -match 'network-check' -and $s.LeftoverGroup) { '{"SecurityGroups":[{"GroupId":"sg-leftover"}]}' }
          else { '{"SecurityGroups":[]}' }
        }
        'ec2 create-security-group' { '{"GroupId":"sg-check"}' }
        'ec2 revoke-security-group-egress' { '{"Return":true}' }
        'ec2 authorize-security-group-ingress' { '{"Return":true}' }
        'ec2 delete-security-group' {
          if ($s.DeleteGroupFailures -gt 0) {
            $s.DeleteGroupFailures--
            'aws: [ERROR]: An error occurred (DependencyViolation) when calling the DeleteSecurityGroup operation: resource sg-check has a dependent object'
            $global:LASTEXITCODE = 254
          } else { '{"Return":true}' }
        }
        'ecs register-task-definition' {
          $file = (& $arg '--cli-input-json') -replace '^file://', ''
          $s.TaskDefinition = [IO.File]::ReadAllText($file) | ConvertFrom-Json
          '{"taskDefinition":{"taskDefinitionArn":"arn:aws:ecs:us-east-2:577881328002:task-definition/claude-gateway-dev-network-check:1"}}'
        }
        'ecs run-task' {
          $az = & $azOf (& $arg '--network-configuration')
          @{ tasks = @(& $task "task$az"); failures = @() } | ConvertTo-Json -Depth 8
        }
        'ecs describe-tasks' { @{ tasks = @(& $taskArgs | ForEach-Object { & $task (($_ -split '/')[-1]) }) } | ConvertTo-Json -Depth 8 }
        'ecs stop-task' { $s.Stopped[((& $arg '--task') -split '/')[-1]] = $true; '{}' }
        'ecs deregister-task-definition' { '{}' }
        'ecs delete-task-definitions' { '{}' }
        'logs get-log-events' {
          $az = & $azOf (& $arg '--log-stream-name')
          @{ events = @($s.Logs[$az] | ForEach-Object { @{ message = $_ } }) } | ConvertTo-Json -Depth 5
        }
        'logs filter-log-events' { @{ events = @($s.FlowRecords | ForEach-Object { @{ message = $_ } }) } | ConvertTo-Json -Depth 5 }
        default { throw "network-check.ps1 made an unexpected aws call: aws $args" }
      }
    }
  }

  AfterEach {
    foreach ($name in $savedEnv.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnv[$name]) }
    # Function:\ without global: is the form that removes them from inside a test.
    Remove-Item Function:\aws, Function:\terraform -ErrorAction SilentlyContinue
    Remove-Variable -Scope Global -Name NcStub -ErrorAction SilentlyContinue
  }

  Context 'before it changes anything' {
    It 'refuses to start while Development''s token-refresher digest is null, before any AWS call' {
      $settings = Join-Path $TestDrive 'settings.yaml'
      (Get-Content -Raw (Join-Path $root 'config\settings.yaml')) -replace '(?m)^(\s+refresher_image_digest:) "sha256:[0-9a-f]{64}"', '$1 null' |
        Set-Content $settings
      $r = Invoke-Check @{ SettingsPath = $settings }
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'environments\.dev\.gateway\.refresher_image_digest'
      $global:NcStub.Calls.Count | Should -Be 0
      $global:NcStub.TerraformCalls.Count | Should -Be 0
    }

    It 'stops, applying nothing, while the attachment has no Transit Gateway route table association' {
      $global:NcStub.Association = $null
      $r = Invoke-Check
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match "$attachment has no Transit Gateway route table association"
      $global:NcStub.TerraformCalls.Count | Should -Be 0
      Get-AwsCall 'ec2 create-security-group' | Should -HaveCount 0
      Get-AwsCall 'ecs run-task' | Should -HaveCount 0
    }
  }

  Context 'when the tasks can''t start' {
    It 'blames egress through the Transit Gateway, still probes the load balancer subnets, and removes what it created' {
      $global:NcStub.TaskMode = 'pull-fails'
      $global:NcStub.LeftoverGroup = $true
      # The image pull left the VPC, and nothing came back.
      $global:NcStub.FlowRecords = @(New-FlowRecord 'eni-task-az1' '127.0.0.2' '3.12.1.1' 40000 443)
      $r = Invoke-Check
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'FAIL .*az1 task started.*N3 items 2 and 3'
      $r.Output | Should -Match 'i/o timeout'
      # Nothing listens on the stub's load balancer nodes here, so the connections are refused.
      $r.Output | Should -Match 'FAIL .*load balancer claude-gateway-dev-alb in az1 \(127\.0\.0\.5\): TCP 443 from this workstation: Refused'
      $r.Output | Should -Not -Match 'subnet: in from the state network'
      # Its pull attempts still show which way traffic got through; no inbound test ran.
      $r.Output | Should -Match 'PASS .*Flow logs: az1 task: out to the internet'
      $r.Output | Should -Match 'FAIL .*Flow logs: az1 task: replies from the internet'
      $r.Output | Should -Not -Match 'az1 task: in from the workstation'

      # A group left by an earlier run is deleted first, then the new one afterwards.
      (Get-AwsCall 'ec2 delete-security-group' | ForEach-Object { Get-ArgValue $_ '--group-id' }) | Should -Be 'sg-leftover', 'sg-check'
      Get-AwsCall 'ecs deregister-task-definition' | Should -HaveCount 1
      Get-AwsCall 'ecs delete-task-definitions' | Should -HaveCount 1
      Get-AwsCall 'logs filter-log-events' | Should -Not -BeNullOrEmpty
    }
  }

  Context 'when the tasks are still starting at the limit' {
    It 'says the image pull isn''t getting through, names N3 items 2 and 3, and stops them' {
      $global:NcStub.TaskMode = 'pending'
      $r = Invoke-Check @{ TaskStartMinutes = 0 }
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'FAIL .*az1 task started: still PENDING after 0 minutes.*image.*N3 items 2 and 3'
      $r.Output | Should -Match 'FAIL .*az2 task started: still PENDING after 0 minutes'
      Get-AwsCall 'ecs stop-task' | Should -HaveCount 2
    }
  }

  Context 'when every check passes' {
    BeforeEach {
      # Listeners standing in for the tasks, each answering with its banner, and for the
      # load balancer nodes, which send nothing.
      $script:listeners = @(
        foreach ($az in 'az1', 'az2') {
          $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Parse($global:NcStub.Ips[$az]), 443)
          $l.Start()
          [pscustomobject] @{ Listener = $l; Banner = "claude-gateway-network-check $az" }
          $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Parse($global:NcStub.AlbNodes[$az]), 443)
          $l.Start()
          [pscustomobject] @{ Listener = $l; Banner = '' }
        }
      )
      $script:listenerJobs = @(
        foreach ($x in $listeners) {
          Start-ThreadJob -ArgumentList $x.Listener, $x.Banner {
            param($listener, $banner)
            $bytes = [Text.Encoding]::ASCII.GetBytes("$banner`n")
            try {
              while ($true) {
                $c = $listener.AcceptTcpClient()
                $c.GetStream().Write($bytes, 0, $bytes.Length)
                $c.Close()
              }
            } catch { }
          }
        }
      )
      $ws = $workstation
      $global:NcStub.FlowRecords = @(
        foreach ($az in 'az1', 'az2') {
          $ip = $global:NcStub.Ips[$az]
          New-FlowRecord "eni-task-$az" $ws $ip 51000 443
          New-FlowRecord "eni-task-$az" $ip '142.250.1.1' 40000 443
          New-FlowRecord "eni-task-$az" '142.250.1.1' $ip 443 40000
          # The same traffic on the Transit Gateway interface, with its own address.
          New-FlowRecord 'eni-tgw1' $ip '10.231.230.237' 40000 443
        }
      )
      $global:NcStub.DeleteGroupFailures = 1
    }

    AfterEach {
      $listeners | ForEach-Object { $_.Listener.Stop() }
      $listenerJobs | Wait-Job -Timeout 10 | Remove-Job -Force
    }

    It 'passes every check, prints the egress IP, and exits 0' {
      $r = Invoke-Check
      $r.ExitCode | Should -Be 0 -Because $r.Output
      $r.Output | Should -Not -Match '(?m)^FAIL'
      $r.Output | Should -Match 'PASS .*Transit Gateway route table tgw-rtb-034b936460031dc3e'
      $r.Output | Should -Match 'PASS .*az1 task: TCP 443 from this workstation'
      $r.Output | Should -Match 'PASS .*az2 task: TCP 443 from this workstation'
      $r.Output | Should -Match 'PASS .*load balancer claude-gateway-dev-alb in az1 \(127\.0\.0\.5\): TCP 443 from this workstation'
      $r.Output | Should -Match 'PASS .*load balancer claude-gateway-dev-alb in az2 \(127\.0\.0\.6\): TCP 443 from this workstation'
      $r.Output | Should -Match 'PASS .*Flow logs: az1 task: out to the internet'
      $r.Output | Should -Match '52\.14\.1\.2'
    }

    It 'fails a load balancer subnet with no node, because nothing there can be tested' {
      $global:NcStub.AlbNodes.az2 = $null
      $r = Invoke-Check
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'FAIL .*az2 load balancer subnet \(127\.0\.2\.0/26\): no load balancer node there to test'
      $r.Output | Should -Match 'PASS .*load balancer claude-gateway-dev-alb in az1'
    }

    It 'applies only the targets the module test plans, after terraform init' {
      $null = Invoke-Check
      $calls = $global:NcStub.TerraformCalls
      $calls | Should -HaveCount 2
      $calls[0].Args | Should -Contain 'init'
      $calls[1].Args | Should -Contain 'apply'
      @($calls[1].Args | Where-Object { $_ -like '-target=*' }) | Should -Be (Get-NetworkCheckTarget | ForEach-Object { "-target=$_" })
      ($calls | ForEach-Object { $_.Args -match '^-chdir=' }) | Should -Match 'infra[\\/]envs[\\/]dev$'
    }

    It 'opens only TCP 443 from the state network prefix list on the temporary group, with no egress of its own' {
      $null = Invoke-Check
      $revoke = Get-AwsCall 'ec2 revoke-security-group-egress'
      $revoke | Should -HaveCount 1
      (Get-ArgValue $revoke[0] '--group-id') | Should -Be 'sg-check'
      $ingress = Get-AwsCall 'ec2 authorize-security-group-ingress'
      $ingress | Should -HaveCount 1
      $permissions = (Get-ArgValue $ingress[0] '--ip-permissions') | ConvertFrom-Json
      $permissions.IpProtocol, $permissions.FromPort, $permissions.ToPort | Should -Be 'tcp', 443, 443
      $permissions.PrefixListIds.PrefixListId | Should -Be 'pl-0082be12f935f8c02'
      $permissions.IpRanges | Should -BeNullOrEmpty
    }

    It 'runs one task in each app subnet, with the tasks'' group and the temporary one and no public IP, then removes what it created' {
      $null = Invoke-Check
      $runs = Get-AwsCall 'ecs run-task'
      $runs | Should -HaveCount 2
      $configs = $runs | ForEach-Object { (Get-ArgValue $_ '--network-configuration') | ConvertFrom-Json }
      $configs.awsvpcConfiguration.subnets | Should -Be 'subnet-app-az1', 'subnet-app-az2'
      $configs | ForEach-Object { $_.awsvpcConfiguration.securityGroups | Should -Be 'sg-svc', 'sg-check' }
      $configs.awsvpcConfiguration.assignPublicIp | Should -Be 'DISABLED', 'DISABLED'

      Get-AwsCall 'ecs stop-task' | Should -HaveCount 2
      # The first delete fails while the tasks' interfaces detach, and is retried.
      (Get-AwsCall 'ec2 delete-security-group' | ForEach-Object { Get-ArgValue $_ '--group-id' }) | Should -Be 'sg-check', 'sg-check'
      Get-AwsCall 'ecs delete-task-definitions' | Should -HaveCount 1
    }

    It 'gives the task network-check.sh and the Egress table''s URLs' {
      $null = Invoke-Check
      $c = $global:NcStub.TaskDefinition.containerDefinitions[0]
      $c.command[0] | Should -Be ([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'network-check.sh')))
      $envs = @{}
      $c.environment | ForEach-Object { $envs[$_.name] = $_.value }
      $envs.CHECK_URLS -split ' ' | Should -Be (Get-NetworkCheckUrl)
      $envs.CHECK_DNS_NAME | Should -Be 'sfw.dot.state.oh.us'
      $envs.EGRESS_IP_URL | Should -Be 'https://checkip.amazonaws.com'
      $c.image | Should -Be '577881328002.dkr.ecr.us-east-2.amazonaws.com/claude-gateway-token-refresher@sha256:edcf1004cedeabe0ddd1d030f6db029015dcde62bc4b3ea2720d1f957bb98b70'
    }

    It 'fails a task whose listener answers with another banner, because something else answered' {
      $listeners[1].Listener.Stop()
      $global:NcStub.Ips.az2 = '127.0.0.4'
      $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Parse('127.0.0.4'), 443)
      $l.Start()
      $script:listeners += [pscustomobject] @{ Listener = $l; Banner = 'HTTP/1.1 403 Forbidden' }
      $script:listenerJobs += Start-ThreadJob -ArgumentList $l {
        param($listener)
        $bytes = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 403 Forbidden`n")
        try { while ($true) { $c = $listener.AcceptTcpClient(); $c.GetStream().Write($bytes, 0, $bytes.Length); $c.Close() } } catch { }
      }
      $r = Invoke-Check
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'FAIL .*az2 task: TCP 443 from this workstation.*HTTP/1\.1 403 Forbidden'
    }
  }
}
