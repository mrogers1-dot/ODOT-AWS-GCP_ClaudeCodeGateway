# Tests for verify/federation-spike.ps1 (tasks 13 and 17). aws and terraform are replaced
# by stubs that answer the way AWS does. The terraform stub records init and apply and
# passes everything else to the real Terraform, which Read-Settings needs. While the tests
# run, PATH reaches only Terraform and System32, so the real aws can't be reached. The
# stubs' state lives in global variables, because the script and its modules look up aws
# and terraform from their own scopes. verify/federation-spike-task.tests.ps1 tests the
# shell script the task runs.
#
# Run with .\test.ps1 at the repository root.
BeforeAll {
  $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
  Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
  $script:spike = Join-Path $PSScriptRoot 'federation-spike.ps1'
  $global:FsRealTerraform = (Get-Command terraform.exe -CommandType Application | Select-Object -First 1).Source
  $script:settingsText = Get-Content -Raw (Join-Path $root 'config\settings.yaml')

  # A copy of settings.yaml with every value the spike needs, in both environments.
  function New-ReadySettings {
    $text = $settingsText -replace "`r`n", "`n"
    $edits = [ordered] @{
      '(?m)^(  pool_project_number:) null'                          = '$1 "123456789012"'
      '(?m)^(      vertex_project_id:) null(?=\s+# G8$)'             = '$1 odot-claude'
      '(?m)^(      vertex_project_id:) null(?=\s+# G3, G8)'          = '$1 odot-claude'
      '(?m)^(      service_account_email:) null(?=\s+# G3: the)'     = '$1 claude-gateway@odot-claude.iam.gserviceaccount.com'
      '(?m)^(      service_account_email:) null(?=\s+# G3: a sep)'   = '$1 claude-gateway-dev@odot-claude.iam.gserviceaccount.com'
      '(?m)^(      default_sonnet:) null'                            = '$1 claude-sonnet-5-5'
    }
    foreach ($k in $edits.Keys) {
      $before = $text
      $text = [regex]::Replace($text, $k, $edits[$k])
      if ($text -eq $before) { throw "settings.yaml no longer matches $k" }
    }
    $path = Join-Path $TestDrive 'settings-ready.yaml'
    Set-Content -Path $path -Value $text -NoNewline
    $path
  }

  # Runs federation-spike.ps1 with no waiting, and returns its exit code and output.
  function Invoke-Spike([hashtable] $Parameters = @{}) {
    $all = @{ Environment = 'dev'; PollSeconds = 0 }
    foreach ($k in $Parameters.Keys) { $all[$k] = $Parameters[$k] }
    $output = & $spike @all *>&1 | Out-String
    [pscustomobject] @{ ExitCode = $LASTEXITCODE; Output = $output }
  }
}

Describe 'verify/federation-spike.ps1' {
  BeforeEach {
    $script:savedEnv = @{ PATH = $env:PATH; AWS_CONFIG_FILE = $env:AWS_CONFIG_FILE }
    $null = Set-TerraformOnlyPath (Join-Path $TestDrive 'bin')
    $env:AWS_CONFIG_FILE = Join-Path $TestDrive 'no-profiles'
    Set-Content $env:AWS_CONFIG_FILE ''
    $global:FsStub = @{ Calls = [Collections.Generic.List[object]]::new(); TerraformCalls = [Collections.Generic.List[object]]::new() }
    function global:terraform {
      $s = $global:FsStub
      if ($args -contains 'init' -or $args -contains 'apply') {
        $s.TerraformCalls.Add([pscustomobject] @{ Args = @($args) })
        $global:LASTEXITCODE = 0
        return
      }
      $input | & $global:FsRealTerraform @args
    }
    function global:aws {
      $global:FsStub.Calls.Add([pscustomobject] @{ Operation = "$($args[0]) $($args[1])"; Args = @($args) })
      throw "federation-spike.ps1 made an unexpected aws call: aws $args"
    }
  }

  AfterEach {
    foreach ($name in $savedEnv.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnv[$name]) }
    Remove-Item Function:\aws, Function:\terraform -ErrorAction SilentlyContinue
    Remove-Variable -Scope Global -Name FsStub -ErrorAction SilentlyContinue
  }

  Context 'before it changes anything' {
    It 'refuses to start while a value it needs is null, naming each, before any AWS call or apply' {
      $r = Invoke-Spike
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'FAIL the spike needs these settings, which are still null: gcp\.pool_project_number, environments\.dev\.gcp\.vertex_project_id, environments\.dev\.gcp\.service_account_email, environments\.dev\.models\.default_sonnet'
      $global:FsStub.Calls | Should -HaveCount 0
      $global:FsStub.TerraformCalls | Should -HaveCount 0
    }
  }

  Context 'with every value set' {
    BeforeEach {
      $script:ready = New-ReadySettings
      $pool = '//iam.googleapis.com/projects/123456789012/locations/global/workloadIdentityPools/aws-dot-web-internal/providers'
      $global:FsStub.TaskMode = 'runs'
      $global:FsStub.ExitCode = 0
      $global:FsStub.Log = @(
        "RESULT PASS aws-token aud=https:$pool/claude-gateway-dev sub=arn:aws:iam::577881328002:role/claude-gateway-dev-task"
        "RESULT PASS other-audience AccessDenied for https:$pool/claude-gateway-prod"
        "RESULT PASS google-sts $pool/claude-gateway-dev accepted the AWS token"
        'RESULT PASS impersonation claude-gateway-dev@odot-claude.iam.gserviceaccount.com, expires 2026-12-09T20:00:00Z'
        'RESULT PASS vertex-count-tokens model=claude-sonnet-5-5 input_tokens=14 on https://aiplatform.us.rep.googleapis.com, project odot-claude'
        'CHECKS_DONE failed=0'
      )
      $global:FsStub.TaskDefinition = $null
      $global:FsStub.Stopped = $false
      function global:aws {
        $s = $global:FsStub
        $call = @($args)
        $s.Calls.Add([pscustomobject] @{ Operation = "$($args[0]) $($args[1])"; Args = $call })
        $global:LASTEXITCODE = 0
        $arg = { param($name) $i = [array]::IndexOf($call, $name); if ($i -ge 0) { $call[$i + 1] } }
        $env = if ("$call" -match 'claude-gateway-prod') { 'prod' } else { 'dev' }
        $task = {
          $stopped = $s.TaskMode -in 'runs', 'pull-fails' -or $s.Stopped
          [pscustomobject] @{
            taskArn       = "arn:aws:ecs:us-east-2:577881328002:task/claude-gateway-$env/spike1"
            lastStatus    = if ($stopped) { 'STOPPED' } else { 'PENDING' }
            stoppedReason = if ($s.TaskMode -eq 'pull-fails') { 'Task failed to start' } elseif ($stopped) { 'Essential container in task exited' }
            containers    = @([pscustomobject] @{
                name     = 'federation-spike'
                exitCode = if ($s.TaskMode -eq 'runs') { $s.ExitCode }
                reason   = if ($s.TaskMode -eq 'pull-fails') { 'CannotPullContainerError: pull image manifest has been retried 7 time(s): dial tcp 3.16.115.162:443: i/o timeout' }
              })
          }
        }
        switch ("$($args[0]) $($args[1])") {
          'sts get-caller-identity' { '{"Account":"577881328002","Arn":"arn:aws:sts::577881328002:assumed-role/AWSReservedSSO_AdministratorAccess_x/tester"}' }
          'ec2 describe-vpcs' { '{"Vpcs":[{"VpcId":"vpc-0ddd1300bbf50e43d"}]}' }
          'ecs describe-clusters' { "{`"clusters`":[{`"clusterArn`":`"arn:aws:ecs:us-east-2:577881328002:cluster/claude-gateway-$env`",`"status`":`"ACTIVE`"}]}" }
          'ec2 describe-security-groups' { '{"SecurityGroups":[{"GroupId":"sg-svc"}]}' }
          'iam get-role' { "{`"Role`":{`"Arn`":`"arn:aws:iam::577881328002:role/$(& $arg '--role-name')`"}}" }
          'ec2 describe-subnets' { '{"Subnets":[{"SubnetId":"subnet-app-az1","Tags":[{"Key":"Name","Value":"claude-gateway-app-az1"}]}]}' }
          'ecs register-task-definition' {
            $file = (& $arg '--cli-input-json') -replace '^file://', ''
            $s.TaskDefinition = [IO.File]::ReadAllText($file) | ConvertFrom-Json
            "{`"taskDefinition`":{`"taskDefinitionArn`":`"arn:aws:ecs:us-east-2:577881328002:task-definition/claude-gateway-$env-federation-spike:1`"}}"
          }
          'ecs run-task' { @{ tasks = @(& $task); failures = @() } | ConvertTo-Json -Depth 8 }
          'ecs describe-tasks' { @{ tasks = @(& $task) } | ConvertTo-Json -Depth 8 }
          'ecs stop-task' { $s.Stopped = $true; '{}' }
          'ecs deregister-task-definition' { '{}' }
          'ecs delete-task-definitions' { '{}' }
          'logs get-log-events' {
            $lines = if ($s.TaskMode -eq 'runs') { $s.Log } else { @() }
            @{ events = @($lines | ForEach-Object { @{ message = $_ } }) } | ConvertTo-Json -Depth 5
          }
          default { throw "federation-spike.ps1 made an unexpected aws call: aws $args" }
        }
      }
    }

    It 'passes every step, each against the requirement it proves, and exits 0' {
      $r = Invoke-Spike @{ SettingsPath = $ready }
      $r.ExitCode | Should -Be 0 -Because $r.Output
      $r.Output | Should -Match 'PASS \[Step 3\] the spike task ran its steps'
      $r.Output | Should -Match 'PASS \[Req 5\.3\] aws-token: aud=https://iam\.googleapis\.com/.*/claude-gateway-dev sub=arn:aws:iam::577881328002:role/claude-gateway-dev-task'
      $r.Output | Should -Match 'PASS \[Req 8\.3\] other-audience: AccessDenied'
      $r.Output | Should -Match 'PASS \[Req 5\.5\] google-sts'
      $r.Output | Should -Match 'PASS \[Req 5\.3\] impersonation'
      $r.Output | Should -Match 'PASS \[Req 5\.1\] vertex-count-tokens: model=claude-sonnet-5-5 input_tokens=14'
      $r.Output | Should -Match 'PASS every check passed \(6\)'
    }

    It 'applies only the spike''s targets in the environment''s root, after terraform init' {
      $null = Invoke-Spike @{ SettingsPath = $ready }
      $calls = @($global:FsStub.TerraformCalls)
      $calls | Should -HaveCount 2
      $calls[0].Args | Should -Contain 'init'
      $calls[1].Args | Should -Contain 'apply'
      $calls | ForEach-Object { $_.Args[0] | Should -Be "-chdir=$(Join-Path $root 'infra\envs\dev')" }
      Import-Module (Join-Path $PSScriptRoot 'FederationSpike.psm1') -Force
      @($calls[1].Args | Where-Object { $_ -like '-target=*' } | ForEach-Object { $_ -replace '^-target=', '' }) | Should -Be @(Get-FederationSpikeTarget)
      $calls[1].Args | Should -Not -Contain '-auto-approve' -Because 'the operator reviews the plan'
    }

    It 'runs the spike script with the task role, Development''s refresher image, and the environment''s values, then deletes the definition' {
      $null = Invoke-Spike @{ SettingsPath = $ready }
      $td = $global:FsStub.TaskDefinition
      $td.taskRoleArn | Should -Be 'arn:aws:iam::577881328002:role/claude-gateway-dev-task'
      $td.executionRoleArn | Should -Be 'arn:aws:iam::577881328002:role/claude-gateway-dev-exec'
      $c = $td.containerDefinitions[0]
      $c.image | Should -Be "577881328002.dkr.ecr.us-east-2.amazonaws.com/claude-gateway-token-refresher@$((Read-Settings).environments.dev.gateway.refresher_image_digest)"
      $c.command[0] | Should -Be ([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'federation-spike.sh')))
      $vars = @{}; $c.environment | ForEach-Object { $vars[$_.name] = $_.value }
      $pool = '//iam.googleapis.com/projects/123456789012/locations/global/workloadIdentityPools/aws-dot-web-internal/providers'
      $vars.GCP_TOKEN_AUDIENCE | Should -Be "https:$pool/claude-gateway-dev"
      $vars.OTHER_TOKEN_AUDIENCE | Should -Be "https:$pool/claude-gateway-prod"
      $vars.GOOGLE_PROVIDER | Should -Be "$pool/claude-gateway-dev"
      $vars.SERVICE_ACCOUNT_EMAIL | Should -Be 'claude-gateway-dev@odot-claude.iam.gserviceaccount.com'
      $vars.VERTEX_PROJECT_ID | Should -Be 'odot-claude'
      $vars.VERTEX_MODEL | Should -Be 'claude-sonnet-5-5'
      $run = @($global:FsStub.Calls | Where-Object Operation -eq 'ecs run-task')[0]
      $network = ($run.Args[[array]::IndexOf($run.Args, '--network-configuration') + 1] | ConvertFrom-Json).awsvpcConfiguration
      $network.subnets | Should -Be 'subnet-app-az1'
      $network.securityGroups | Should -Be 'sg-svc'
      $network.assignPublicIp | Should -Be 'DISABLED'
      @($global:FsStub.Calls | Where-Object Operation -eq 'ecs delete-task-definitions') | Should -HaveCount 1
    }

    It 'blames egress through the Transit Gateway when the task can''t pull its image, and still deletes the definition' {
      $global:FsStub.TaskMode = 'pull-fails'
      $r = Invoke-Spike @{ SettingsPath = $ready }
      $r.ExitCode | Should -Be 1
      $r.Output | Should -Match 'FAIL \[Step 3\] the spike task ran its steps: .*N3 items 2 and 3.*CannotPullContainerError'
      @($global:FsStub.Calls | Where-Object Operation -eq 'ecs delete-task-definitions') | Should -HaveCount 1
    }

    It 'stops a task still pending at the limit, and says to run the network check' {
      $global:FsStub.TaskMode = 'pending'
      $r = Invoke-Spike @{ SettingsPath = $ready; TaskMinutes = 0 }
      $r.ExitCode | Should -Be 1
      $r.Output | Should -Match 'FAIL \[Step 3\] the spike task ran its steps: still PENDING after 0 minutes.*network check'
      @($global:FsStub.Calls | Where-Object Operation -eq 'ecs stop-task') | Should -HaveCount 1
    }

    It 'fails and exits 1 when a step fails, with the step''s own reason' {
      $global:FsStub.ExitCode = 1
      $global:FsStub.Log = @(
        'RESULT PASS aws-token aud=x sub=y'
        'RESULT PASS other-audience AccessDenied for z'
        'RESULT FAIL google-sts http=400 from https://sts.googleapis.com/v1/token: invalid_grant: The audience in ID Token does not match the expected audience.'
        'RESULT FAIL impersonation skipped: no federated token'
        'RESULT FAIL vertex-count-tokens skipped: no service account token'
        'CHECKS_DONE failed=3'
      )
      $r = Invoke-Spike @{ SettingsPath = $ready }
      $r.ExitCode | Should -Be 1
      $r.Output | Should -Match 'FAIL \[Req 5\.5\] google-sts: http=400 .*invalid_grant'
      $r.Output | Should -Match 'FAIL 3 of 6 checks failed'
    }

    It 'checks Production with its own role and audiences, and refuses Development''s, on the same refresher image' {
      $null = Invoke-Spike @{ SettingsPath = $ready; Environment = 'prod' }
      ($global:FsStub.TerraformCalls[1].Args[0]) | Should -Be "-chdir=$(Join-Path $root 'infra\envs\prod')"
      $td = $global:FsStub.TaskDefinition
      $td.taskRoleArn | Should -Be 'arn:aws:iam::577881328002:role/claude-gateway-prod-task'
      $vars = @{}; $td.containerDefinitions[0].environment | ForEach-Object { $vars[$_.name] = $_.value }
      $vars.GCP_TOKEN_AUDIENCE | Should -Match '/providers/claude-gateway-prod$'
      $vars.OTHER_TOKEN_AUDIENCE | Should -Match '/providers/claude-gateway-dev$'
      $vars.SERVICE_ACCOUNT_EMAIL | Should -Be 'claude-gateway@odot-claude.iam.gserviceaccount.com'
      $td.containerDefinitions[0].image | Should -Match ([regex]::Escape((Read-Settings).environments.dev.gateway.refresher_image_digest))
    }
  }
}
