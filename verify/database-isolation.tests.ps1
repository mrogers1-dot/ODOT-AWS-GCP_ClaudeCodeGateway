# Tests for verify/database-isolation.ps1 (task 19.1). aws is replaced by a stub that
# answers the way AWS does. While the tests run, PATH reaches only Terraform, which
# Read-Settings needs, and System32, so the real aws can't be reached. The stub's state
# lives in a global variable, because the script and its modules look up aws from their
# own scopes. verify/database-isolation-task.tests.ps1 tests the shell script the tasks run.
#
# Run with .\test.ps1 at the repository root.
BeforeAll {
  $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
  Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
  $script:check = Join-Path $PSScriptRoot 'database-isolation.ps1'
  $script:settingsText = (Get-Content -Raw (Join-Path $root 'config\settings.yaml')) -replace "`r`n", "`n"
  $script:prodDigest = 'sha256:' + ('a' * 64)

  # A copy of settings.yaml with Production's refresher digest set, as it is once
  # Production is deployed (task 18).
  function New-ReadySettings {
    $text = [regex]::Replace($settingsText, '(?m)^(      refresher_image_digest:) null$', "`$1 `"$prodDigest`"")
    if ($text -eq $settingsText) { throw 'settings.yaml no longer has a null refresher_image_digest for Production' }
    $path = Join-Path $TestDrive 'settings-ready.yaml'
    Set-Content -Path $path -Value $text -NoNewline
    $path
  }

  # Runs database-isolation.ps1 with no waiting, and returns its exit code and output.
  function Invoke-Check([hashtable] $Parameters = @{}) {
    $all = @{ PollSeconds = 0 }
    foreach ($k in $Parameters.Keys) { $all[$k] = $Parameters[$k] }
    $output = & $check @all *>&1 | Out-String
    [pscustomobject] @{ ExitCode = $LASTEXITCODE; Output = $output }
  }

  function Get-AwsCall([string] $Operation) { @($global:DiStub.Calls | Where-Object Operation -eq $Operation) }
  function Get-ArgValue([object[]] $Arguments, [string] $Name) { $Arguments[[array]::IndexOf($Arguments, $Name) + 1] }
  # A database's endpoint, as RDS names it.
  function Get-DbHost([string] $Environment) { "claude-gateway-$Environment.c1a2b3c4d5e6.us-east-2.rds.amazonaws.com" }
}

Describe 'verify/database-isolation.ps1' {
  BeforeEach {
    $script:savedEnv = @{ PATH = $env:PATH; AWS_CONFIG_FILE = $env:AWS_CONFIG_FILE }
    $null = Set-TerraformOnlyPath (Join-Path $TestDrive 'bin')
    $env:AWS_CONFIG_FILE = Join-Path $TestDrive 'no-profiles'
    Set-Content $env:AWS_CONFIG_FILE ''
    $global:DiStub = @{
      Calls = [Collections.Generic.List[object]]::new(); Definitions = @{}; TaskMode = 'runs'; Databases = 'dev', 'prod'; Stopped = $false
      Log   = @{
        dev  = @("RESULT PASS own-database connected to $(Get-DbHost dev):5432 (10.231.230.200)",
          "RESULT PASS other-database $(Get-DbHost prod):5432 timeout 10.231.230.201 no answer in 10s", 'CHECKS_DONE failed=0')
        prod = @("RESULT PASS own-database connected to $(Get-DbHost prod):5432 (10.231.230.201)",
          "RESULT PASS other-database $(Get-DbHost dev):5432 timeout 10.231.230.200 no answer in 10s", 'CHECKS_DONE failed=0')
      }
    }
    function global:aws {
      $s = $global:DiStub
      $call = @($args)
      $s.Calls.Add([pscustomobject] @{ Operation = "$($args[0]) $($args[1])"; Args = $call })
      $global:LASTEXITCODE = 0
      $arg = { param($name) $i = [array]::IndexOf($call, $name); if ($i -ge 0) { $call[$i + 1] } }
      $env = if ("$call" -match 'claude-gateway-prod') { 'prod' } else { 'dev' }
      $task = {
        $stopped = $s.TaskMode -in 'runs', 'pull-fails' -or $s.Stopped
        [pscustomobject] @{
          taskArn       = "arn:aws:ecs:us-east-2:577881328002:task/claude-gateway-$env/isolation-$env"
          lastStatus    = if ($stopped) { 'STOPPED' } else { 'PENDING' }
          stoppedReason = if ($s.TaskMode -eq 'pull-fails') { 'Task failed to start' } elseif ($stopped) { 'Essential container in task exited' }
          containers    = @([pscustomobject] @{
              name     = 'database-isolation'
              exitCode = if ($s.TaskMode -eq 'runs') { 0 }
              reason   = if ($s.TaskMode -eq 'pull-fails') { 'CannotPullContainerError: dial tcp 3.16.115.162:443: i/o timeout' }
            })
        }
      }
      switch ("$($args[0]) $($args[1])") {
        'sts get-caller-identity' { '{"Account":"577881328002","Arn":"arn:aws:sts::577881328002:assumed-role/AWSReservedSSO_AdministratorAccess_x/tester"}' }
        'ec2 describe-vpcs' { '{"Vpcs":[{"VpcId":"vpc-0ddd1300bbf50e43d"}]}' }
        'rds describe-db-instances' {
          $id = & $arg '--db-instance-identifier'
          $e = $id -replace '^claude-gateway-', ''
          if ($e -notin $s.Databases) {
            $global:LASTEXITCODE = 254
            "An error occurred (DBInstanceNotFound) when calling the DescribeDBInstances operation: DBInstance $id not found."
            return
          }
          "{`"DBInstances`":[{`"DBInstanceIdentifier`":`"$id`",`"DBInstanceStatus`":`"available`",`"Endpoint`":{`"Address`":`"$(Get-DbHost $e)`",`"Port`":5432}}]}"
        }
        'ecs describe-clusters' { "{`"clusters`":[{`"clusterArn`":`"arn:aws:ecs:us-east-2:577881328002:cluster/claude-gateway-$env`",`"status`":`"ACTIVE`"}]}" }
        'ec2 describe-security-groups' { "{`"SecurityGroups`":[{`"GroupId`":`"sg-$env-svc`"}]}" }
        'iam get-role' { "{`"Role`":{`"Arn`":`"arn:aws:iam::577881328002:role/$(& $arg '--role-name')`"}}" }
        'ec2 describe-subnets' { '{"Subnets":[{"SubnetId":"subnet-app-az1"}]}' }
        'ecs register-task-definition' {
          $file = (& $arg '--cli-input-json') -replace '^file://', ''
          $td = [IO.File]::ReadAllText($file) | ConvertFrom-Json
          $e = $td.family -replace '^claude-gateway-(\w+)-.*$', '$1'
          $s.Definitions[$e] = $td
          "{`"taskDefinition`":{`"taskDefinitionArn`":`"arn:aws:ecs:us-east-2:577881328002:task-definition/$($td.family):1`"}}"
        }
        'ecs run-task' { @{ tasks = @(& $task); failures = @() } | ConvertTo-Json -Depth 8 }
        'ecs describe-tasks' { @{ tasks = @(& $task) } | ConvertTo-Json -Depth 8 }
        'ecs stop-task' { $s.Stopped = $true; '{}' }
        'ecs deregister-task-definition' { '{}' }
        'ecs delete-task-definitions' { '{}' }
        'logs get-log-events' {
          $lines = if ($s.TaskMode -eq 'runs') { $s.Log[$env] } else { @() }
          @{ events = @($lines | ForEach-Object { @{ message = $_ } }) } | ConvertTo-Json -Depth 5
        }
        default { throw "database-isolation.ps1 made an unexpected aws call: aws $args" }
      }
    }
  }

  AfterEach {
    foreach ($name in $savedEnv.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnv[$name]) }
    Remove-Item Function:\aws -ErrorAction SilentlyContinue
    Remove-Variable -Scope Global -Name DiStub -ErrorAction SilentlyContinue
  }

  It 'stops before any AWS call while an environment''s refresher digest is null, naming it' {
    $r = Invoke-Check
    $r.ExitCode | Should -Be 1 -Because $r.Output
    $r.Output | Should -Match 'FAIL the check needs these settings, which are still null: environments\.prod\.gateway\.refresher_image_digest'
    $global:DiStub.Calls | Should -HaveCount 0
  }

  It 'stops before running a task while a database doesn''t exist, naming it' {
    $global:DiStub.Databases = @('dev')
    $r = Invoke-Check @{ SettingsPath = (New-ReadySettings) }
    $r.ExitCode | Should -Be 1
    $r.Output | Should -Match 'FAIL the database claude-gateway-prod doesn''t exist yet\. The check needs both environments deployed \(tasks 14 and 18\)'
    Get-AwsCall 'ecs register-task-definition' | Should -HaveCount 0
  }

  It 'runs one task in each environment, aimed at its own database and the other''s, and passes both directions' {
    $r = Invoke-Check @{ SettingsPath = (New-ReadySettings) }
    $r.ExitCode | Should -Be 0 -Because $r.Output
    foreach ($e in 'dev', 'prod') {
      $other = if ($e -eq 'dev') { 'prod' } else { 'dev' }
      $td = $global:DiStub.Definitions[$e]
      $td | Should -Not -BeNullOrEmpty -Because "a task must run in $e"
      $td.executionRoleArn | Should -Be "arn:aws:iam::577881328002:role/claude-gateway-$e-exec"
      $td.PSObject.Properties.Name | Should -Not -Contain 'taskRoleArn' -Because 'the check needs no AWS permissions'
      $c = $td.containerDefinitions[0]
      $c.name | Should -Be 'database-isolation'
      $c.command[0] | Should -Be ([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'database-isolation.sh')))
      $c.PSObject.Properties.Name | Should -Not -Contain 'portMappings'
      $c.logConfiguration.options.'awslogs-group' | Should -Be "/ecs/claude-gateway-$e"
      $vars = @{}; $c.environment | ForEach-Object { $vars[$_.name] = $_.value }
      $vars.OWN_DB_HOST | Should -Be (Get-DbHost $e)
      $vars.OTHER_DB_HOST | Should -Be (Get-DbHost $other)
      $vars.DB_PORT | Should -Be '5432'
      $digest = if ($e -eq 'dev') { (Read-Settings).environments.dev.gateway.refresher_image_digest } else { $prodDigest }
      $c.image | Should -Be "577881328002.dkr.ecr.us-east-2.amazonaws.com/claude-gateway-token-refresher@$digest" -Because 'each environment runs its own image'
    }
    $runs = Get-AwsCall 'ecs run-task'
    $runs | Should -HaveCount 2
    foreach ($run in $runs) {
      $e = if ((Get-ArgValue $run.Args '--cluster') -match 'claude-gateway-prod') { 'prod' } else { 'dev' }
      $network = (Get-ArgValue $run.Args '--network-configuration' | ConvertFrom-Json).awsvpcConfiguration
      $network.securityGroups | Should -Be "sg-$e-svc" -Because 'the task must have its environment''s service security group, as the gateway does'
      $network.subnets | Should -Be 'subnet-app-az1'
      $network.assignPublicIp | Should -Be 'DISABLED'
    }
    Get-AwsCall 'ecs delete-task-definitions' | Should -HaveCount 2
    $r.Output | Should -Match 'PASS \[Step 9\] own-database from Development: connected to claude-gateway-dev\.'
    $r.Output | Should -Match 'PASS \[Req 13\.7\] other-database from Development: claude-gateway-prod\..* timeout'
    $r.Output | Should -Match 'PASS \[Req 13\.7\] other-database from Production: claude-gateway-dev\..* timeout'
    $r.Output | Should -Match 'PASS every check passed \(6\)'
  }

  It 'fails and exits 1 when a task reaches the other environment''s database' {
    $global:DiStub.Log.dev = @("RESULT PASS own-database connected to $(Get-DbHost dev):5432 (10.231.230.200)",
      "RESULT FAIL other-database connected to $(Get-DbHost prod):5432 (10.231.230.201): the security groups let this environment reach the other's database",
      'CHECKS_DONE failed=1')
    $r = Invoke-Check @{ SettingsPath = (New-ReadySettings) }
    $r.ExitCode | Should -Be 1
    $r.Output | Should -Match 'FAIL \[Req 13\.7\] other-database from Development: connected to claude-gateway-prod'
    $r.Output | Should -Match 'FAIL 1 of 6 checks failed'
  }

  It 'blames egress through the Transit Gateway when a task can''t pull its image, and still deletes both definitions' {
    $global:DiStub.TaskMode = 'pull-fails'
    $r = Invoke-Check @{ SettingsPath = (New-ReadySettings) }
    $r.ExitCode | Should -Be 1
    $r.Output | Should -Match 'FAIL \[Step 9\] the Development task ran its checks: .*CannotPullContainerError'
    Get-AwsCall 'ecs delete-task-definitions' | Should -HaveCount 2
  }

  It 'stops a task still pending at the limit' {
    $global:DiStub.TaskMode = 'pending'
    $r = Invoke-Check @{ SettingsPath = (New-ReadySettings); TaskMinutes = 0 }
    $r.ExitCode | Should -Be 1
    $r.Output | Should -Match 'FAIL \[Step 9\] the Development task ran its checks: still PENDING after 0 minutes'
    Get-AwsCall 'ecs stop-task' | Should -Not -BeNullOrEmpty
  }
}
