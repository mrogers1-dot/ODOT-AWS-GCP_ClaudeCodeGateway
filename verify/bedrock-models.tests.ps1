# Tests for verify/bedrock-models.ps1 (tasks 14, 18, and 20). aws is replaced by a stub
# that answers the way AWS does. While the tests run, PATH reaches only Terraform, which
# Read-Settings needs, and System32, so the real aws can't be reached. The stub's state
# lives in a global variable, because the script and its modules look up aws from their
# own scopes.
#
# Run with .\test.ps1 at the repository root.
BeforeAll {
  $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
  Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
  $script:check = Join-Path $PSScriptRoot 'bedrock-models.ps1'
  $script:settingsText = (Get-Content -Raw (Join-Path $root 'config\settings.yaml')) -replace "`r`n", "`n"

  # A copy of settings.yaml with each regex in $Edits replaced, each of which must match.
  function New-Settings([System.Collections.IDictionary] $Edits) {
    $text = $settingsText
    foreach ($k in $Edits.Keys) {
      $before = $text
      $text = [regex]::Replace($text, $k, $Edits[$k])
      if ($text -eq $before) { throw "settings.yaml no longer matches $k" }
    }
    $path = Join-Path $TestDrive "settings-$([guid]::NewGuid().ToString('N')).yaml"
    Set-Content -Path $path -Value $text -NoNewline
    $path
  }

  # Runs bedrock-models.ps1 and returns its exit code and output.
  function Invoke-Check([hashtable] $Parameters = @{}) {
    $all = @{ Environment = 'dev' }
    foreach ($k in $Parameters.Keys) { $all[$k] = $Parameters[$k] }
    $output = & $check @all *>&1 | Out-String
    [pscustomobject] @{ ExitCode = $LASTEXITCODE; Output = $output }
  }

  function Get-ArgValue([object[]] $Arguments, [string] $Name) { $Arguments[[array]::IndexOf($Arguments, $Name) + 1] }
  function Get-AwsCall([string] $Operation) { @($global:BmStub.Calls | Where-Object Operation -eq $Operation) }
}

Describe 'verify/bedrock-models.ps1' {
  BeforeEach {
    $script:savedEnv = @{ PATH = $env:PATH; AWS_CONFIG_FILE = $env:AWS_CONFIG_FILE }
    $null = Set-TerraformOnlyPath (Join-Path $TestDrive 'bin')
    $env:AWS_CONFIG_FILE = Join-Path $TestDrive 'no-profiles'
    Set-Content $env:AWS_CONFIG_FILE ''
    $global:BmStub = @{ Calls = [Collections.Generic.List[object]]::new(); Logging = ''; Denied = @() }
    function global:aws {
      $s = $global:BmStub
      $call = @($args)
      $s.Calls.Add([pscustomobject] @{ Operation = "$($args[0]) $($args[1])"; Args = $call })
      $global:LASTEXITCODE = 0
      $arg = { param($name) $i = [array]::IndexOf($call, $name); if ($i -ge 0) { $call[$i + 1] } }
      switch ("$($args[0]) $($args[1])") {
        'sts get-caller-identity' { '{"Account":"577881328002","Arn":"arn:aws:sts::577881328002:assumed-role/AWSReservedSSO_AdministratorAccess_x/tester"}' }
        'bedrock get-model-invocation-logging-configuration' { $s.Logging }
        'bedrock list-inference-profiles' {
          $ids = 'claude-opus-5', 'claude-opus-5-5', 'claude-sonnet-5-5', 'claude-haiku-5-5', 'claude-fable-5' | ForEach-Object { "us.anthropic.$_" }
          @{ inferenceProfileSummaries = @($ids | ForEach-Object { @{ inferenceProfileId = $_; status = 'ACTIVE' } }) } | ConvertTo-Json -Depth 5
        }
        'bedrock-runtime converse' {
          $id = & $arg '--model-id'
          if ($id -in $s.Denied) {
            $global:LASTEXITCODE = 254
            "An error occurred (AccessDeniedException) when calling the Converse operation: User: arn:aws:sts::577881328002:assumed-role/x/tester is not authorized to perform: bedrock:InvokeModel on resource: arn:aws:bedrock:us-east-2:577881328002:inference-profile/$id with an explicit deny in a service control policy"
            return
          }
          '{"output":{"message":{"role":"assistant","content":[{"text":"OK"}]}},"stopReason":"end_turn","usage":{"inputTokens":15,"outputTokens":2}}'
        }
        default { throw "bedrock-models.ps1 made an unexpected aws call: aws $args" }
      }
    }
  }

  AfterEach {
    foreach ($name in $savedEnv.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnv[$name]) }
    Remove-Item Function:\aws -ErrorAction SilentlyContinue
    Remove-Variable -Scope Global -Name BmStub -ErrorAction SilentlyContinue
  }

  Context 'before it calls AWS' {
    It 'stops while models.allowed is null and no -Model is given, naming the setting' {
      $r = Invoke-Check
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'FAIL environments\.dev\.models\.allowed is still null.*-Model'
      $global:BmStub.Calls | Should -HaveCount 0
    }

    It 'refuses a -Model that isn''t a Claude model ID, such as a profile ID' {
      $r = Invoke-Check @{ Model = 'claude-opus-5', 'us.anthropic.claude-opus-5-5' }
      $r.ExitCode | Should -Be 1
      $r.Output | Should -Match 'FAIL us\.anthropic\.claude-opus-5-5 isn''t a Claude model ID'
      $global:BmStub.Calls | Should -HaveCount 0
    }

    It 'says the fallback is off and exits 0 when bedrock.enabled is false' {
      $off = New-Settings @{ '(?m)(^    bedrock: +# same as Production[^\n]*\n      enabled:) true' = '$1 false' }
      $r = Invoke-Check @{ SettingsPath = $off; Model = 'claude-opus-5' }
      $r.ExitCode | Should -Be 0 -Because $r.Output
      $r.Output | Should -Match 'The Bedrock fallback is off in Development'
      $global:BmStub.Calls | Should -HaveCount 0
    }
  }

  Context 'with models to try' {
    It 'checks logging first, then sends each model one short request on its US profile in bedrock.region, and passes' {
      $west = New-Settings @{ '(?m)(^    bedrock: +# same as Production[^\n]*\n      enabled: true\n      region:) us-east-2' = '$1 us-west-2' }
      $r = Invoke-Check @{ SettingsPath = $west; Model = 'claude-opus-5', 'claude-sonnet-5-5' }
      $r.ExitCode | Should -Be 0 -Because $r.Output
      ($global:BmStub.Calls | ForEach-Object Operation) | Should -Be 'sts get-caller-identity', 'bedrock get-model-invocation-logging-configuration',
        'bedrock list-inference-profiles', 'bedrock-runtime converse', 'bedrock-runtime converse'
      $global:BmStub.Calls | Select-Object -Skip 1 | ForEach-Object { Get-ArgValue $_.Args '--region' | Should -Be 'us-west-2' -Because $_.Operation }
      Get-ArgValue (Get-AwsCall 'bedrock list-inference-profiles')[0].Args '--type-equals' | Should -Be 'SYSTEM_DEFINED'
      $converse = Get-AwsCall 'bedrock-runtime converse'
      ($converse | ForEach-Object { Get-ArgValue $_.Args '--model-id' }) | Should -Be 'us.anthropic.claude-opus-5', 'us.anthropic.claude-sonnet-5-5'
      $messages = Get-ArgValue $converse[0].Args '--messages' | ConvertFrom-Json
      $messages[0].role | Should -Be 'user'
      $messages[0].content[0].text | Should -Be 'Reply with the single word OK.'
      (Get-ArgValue $converse[0].Args '--inference-config' | ConvertFrom-Json).maxTokens | Should -Be 64 -Because 'Opus 5 spent 10 on reasoning'
      $r.Output | Should -Match 'PASS \[Req 9\.12\] Bedrock model invocation logging is off in us-west-2'
      $r.Output | Should -Match 'PASS \[Req 5\.14\] claude-opus-5 answers on Bedrock in us-west-2: us\.anthropic\.claude-opus-5 answered "OK"'
      $r.Output | Should -Match 'PASS every check passed \(3\)'
    }

    It 'reads the models from the environment''s models.allowed when -Model isn''t given' {
      $ready = New-Settings @{ '(?m)^(      allowed:) null(?=\s+# G4, G8$)' = '$1 [claude-opus-5-5, claude-haiku-5-5]' }
      $r = Invoke-Check @{ SettingsPath = $ready }
      $r.ExitCode | Should -Be 0 -Because $r.Output
      (Get-AwsCall 'bedrock-runtime converse' | ForEach-Object { Get-ArgValue $_.Args '--model-id' }) | Should -Be 'us.anthropic.claude-opus-5-5', 'us.anthropic.claude-haiku-5-5'
    }

    It 'fails a model the organization denies, naming U4, and still tries the others' {
      $global:BmStub.Denied = @('us.anthropic.claude-fable-5')
      $r = Invoke-Check @{ Model = 'claude-fable-5', 'claude-opus-5' }
      $r.ExitCode | Should -Be 1
      $r.Output | Should -Match 'FAIL \[Req 5\.14\] claude-fable-5 answers on Bedrock in us-east-2: .*service control policy denies it.*U4'
      $r.Output | Should -Match 'PASS \[Req 5\.14\] claude-opus-5 answers'
      $r.Output | Should -Match 'FAIL 1 of 3 checks failed'
    }

    It 'fails a model with no US profile without sending it a request' {
      $r = Invoke-Check @{ Model = 'claude-opus-5-1', 'claude-opus-5' }
      $r.ExitCode | Should -Be 1
      $r.Output | Should -Match 'FAIL \[Req 5\.14\] claude-opus-5-1 answers on Bedrock in us-east-2: no us\.anthropic\.\* inference profile'
      (Get-AwsCall 'bedrock-runtime converse' | ForEach-Object { Get-ArgValue $_.Args '--model-id' }) | Should -Be 'us.anthropic.claude-opus-5'
    }

    It 'fails when Bedrock model invocation logging is on' {
      $global:BmStub.Logging = '{"loggingConfig":{"cloudWatchConfig":{"logGroupName":"/bedrock/invocations"}}}'
      $r = Invoke-Check @{ Model = 'claude-opus-5' }
      $r.ExitCode | Should -Be 1
      $r.Output | Should -Match 'FAIL \[Req 9\.12\] Bedrock model invocation logging is off in us-east-2: .*/bedrock/invocations'
    }
  }
}
