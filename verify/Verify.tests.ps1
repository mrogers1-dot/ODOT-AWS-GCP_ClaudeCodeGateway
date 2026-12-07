# Tests for verify/Verify.psm1, the helpers every verify/ script shares: the PASS and FAIL
# results and their summary, AWS calls, and address ranges. aws is replaced by a stub, a
# global function, because the module looks it up from its own scope.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  $script:module = Join-Path $PSScriptRoot 'Verify.psm1'
  Import-Module $module -Force

  # Runs $Body as a script that imports the module, as the verify scripts do, so its exit
  # code and printed lines can be checked.
  function Invoke-AsScript([string] $Body) {
    $file = Join-Path $TestDrive "script-$([guid]::NewGuid().ToString('N')).ps1"
    Set-Content $file "Import-Module '$module' -Force`n$Body"
    $output = & $file *>&1 | Out-String
    [pscustomobject] @{ ExitCode = $LASTEXITCODE; Output = $output }
  }

  $script:settings = [pscustomobject] @{
    aws = [pscustomobject] @{ account_id = '577881328002'; account_name = 'DOT-Web-Internal'; region = 'us-east-2'; sso_profile = 'dot-web-internal' }
  }
}

Describe 'Test-InCidr' {
  It 'matches the addresses inside a block and no others' {
    Test-InCidr '10.231.231.255' '10.231.230.0/23' | Should -BeTrue
    Test-InCidr '10.231.232.0' '10.231.230.0/23' | Should -BeFalse
    Test-InCidr '10.231.229.255' '10.231.230.0/23' | Should -BeFalse
    Test-InCidr '8.8.8.8' '0.0.0.0/0' | Should -BeTrue
  }

  It 'matches no IPv6 address, because every block it checks is IPv4' {
    Test-InCidr 'fd00::1' '0.0.0.0/0' | Should -BeFalse
  }
}

Describe 'Test-PrivateAddress' {
  It 'is true for RFC 1918 addresses only' {
    '10.0.0.1', '10.231.230.184', '172.16.0.1', '172.31.255.255', '192.168.1.1' | ForEach-Object { Test-PrivateAddress $_ | Should -BeTrue -Because $_ }
    # Shared (RFC 6598), loopback, link-local, public, and IPv6 addresses aren't RFC 1918.
    '172.32.0.1', '172.15.255.255', '100.64.0.1', '127.0.0.1', '169.254.1.1', '8.8.8.8', 'fd00::1' | ForEach-Object { Test-PrivateAddress $_ | Should -BeFalse -Because $_ }
  }
}

Describe 'The results and their summary' {
  It 'prints each result with its item and detail' {
    $r = Invoke-AsScript @'
Reset-CheckResult
Add-CheckResult 'Step 4' 'Resolves to private addresses' $true '10.231.230.184'
Add-CheckResult 'Step 5' 'Discovery' $false 'HTTP 503'
Add-CheckResult 'Step 6' 'Device sign-in' $true
'@
    $r.Output | Should -Match '(?m)^PASS \[Step 4\] Resolves to private addresses: 10\.231\.230\.184\r?$'
    $r.Output | Should -Match '(?m)^FAIL \[Step 5\] Discovery: HTTP 503\r?$'
    $r.Output | Should -Match '(?m)^PASS \[Step 6\] Device sign-in\r?$'
  }

  It 'records the checks a module function returns, made with New-Check' {
    $r = Invoke-AsScript @'
Reset-CheckResult
Add-Check @((New-Check 'Req 9.10' 'first' $true 'fine'), (New-Check 'Req 9.10' 'second' $false 'why'))
Add-Check (New-Check 'Step 4' 'third' $true)
Complete-Check -PassMessage 'never printed'
'@
    $r.Output | Should -Match '(?m)^PASS \[Req 9\.10\] first: fine\r?$'
    $r.Output | Should -Match '(?m)^FAIL \[Req 9\.10\] second: why\r?$'
    $r.Output | Should -Match '(?m)^PASS \[Step 4\] third\r?$'
    $r.Output | Should -Match 'FAIL 1 of 3 checks failed'
  }

  It 'exits 1 and lists only the failures when any check failed' {
    $r = Invoke-AsScript @'
Reset-CheckResult
Add-CheckResult 'A' 'first' $true
Add-CheckResult 'B' 'second' $false 'why'
Complete-Check -PassMessage 'all good'
'never printed'
'@
    $r.ExitCode | Should -Be 1
    $r.Output | Should -Match 'FAIL 1 of 2 checks failed:\s+\[B\] second: why'
    $r.Output | Should -Not -Match 'all good|never printed'
  }

  It 'exits 0 with the pass message when every check passed' {
    $r = Invoke-AsScript @'
Reset-CheckResult
Add-CheckResult 'A' 'first' $true
Add-CheckResult 'B' 'second' $true
Complete-Check -PassMessage 'all good'
'@
    $r.ExitCode | Should -Be 0
    $r.Output | Should -Match 'PASS every check passed \(2\)\. all good'
  }

  It 'starts empty after Reset-CheckResult' {
    $r = Invoke-AsScript @'
Add-CheckResult 'A' 'from an earlier run' $false
Reset-CheckResult
Add-CheckResult 'B' 'this run' $true
Complete-Check -PassMessage 'clean'
'@
    $r.ExitCode | Should -Be 0
    $r.Output | Should -Match 'every check passed \(1\)'
  }

  It 'fails a run with no checks, because nothing was proved' {
    $r = Invoke-AsScript @'
Reset-CheckResult
Complete-Check -PassMessage 'nothing'
'@
    $r.ExitCode | Should -Be 1
  }

  It 'Stop-Check prints its reason and ends the script with exit code 1' {
    $r = Invoke-AsScript @'
Stop-Check 'the settings file is missing.'
'never printed'
'@
    $r.ExitCode | Should -Be 1
    $r.Output | Should -Match '(?m)^FAIL the settings file is missing\.'
    $r.Output | Should -Not -Match 'never printed'
  }
}

Describe 'The repository''s .aws/config' {
  It 'makes the project''s profile use the classic S3 transfer client, which trusts Netskope''s certificate through REQUESTS_CA_BUNDLE' {
    # The CRT client, which AWS CLI 2.43 uses for aws s3 commands by default, ignores
    # REQUESTS_CA_BUNDLE, so it fails Netskope's re-signed S3 certificate on state machines.
    $config = Get-Content -Raw (Join-Path (Resolve-Path (Join-Path $PSScriptRoot '..')).Path '.aws\config')
    $profileSection = [regex]::Match($config, "(?ms)^\[profile $([regex]::Escape($settings.aws.sso_profile))\]\r?\n(?<body>.*?)(?=^\[|\z)").Groups['body'].Value
    $profileSection | Should -Match '(?m)^s3\s*=\s*\r?\n(?:[ \t]+\S.*\r?\n)*?[ \t]+preferred_transfer_client\s*=\s*classic\s*$'
  }
}

Describe 'Connect-Aws and Invoke-Aws' {
  BeforeEach {
    $script:savedConfig = $env:AWS_CONFIG_FILE
    $global:VerifyAwsStub = @{ Calls = [Collections.Generic.List[object]]::new(); Account = '577881328002'; Fail = @{} ; Output = @{} }
    function global:aws {
      $s = $global:VerifyAwsStub
      $s.Calls.Add(@($args))
      $operation = "$($args[0]) $($args[1])"
      if ($s.Fail.ContainsKey($operation)) {
        $global:LASTEXITCODE = 254
        return $s.Fail[$operation]
      }
      $global:LASTEXITCODE = 0
      if ($s.Output.ContainsKey($operation)) { return $s.Output[$operation] }
      if ($operation -eq 'sts get-caller-identity') { return "{`"Account`":`"$($s.Account)`"}" }
      '{}'
    }
  }

  AfterEach {
    [Environment]::SetEnvironmentVariable('AWS_CONFIG_FILE', $savedConfig)
    # Function:\ without global: is the form that removes it from inside a test.
    Remove-Item Function:\aws -ErrorAction SilentlyContinue
    Remove-Variable -Scope Global -Name VerifyAwsStub -ErrorAction SilentlyContinue
  }

  It 'checks the signed-in account, and then adds the profile, region, and JSON output to every call' {
    $identity = Connect-Aws -Settings $settings
    $identity.Account | Should -Be '577881328002'
    $null = Invoke-Aws @('ec2', 'describe-vpcs')
    $calls = $global:VerifyAwsStub.Calls
    $calls[0][0..1] | Should -Be 'sts', 'get-caller-identity'
    $calls[1] | Should -Be 'ec2', 'describe-vpcs', '--profile', 'dot-web-internal', '--region', 'us-east-2', '--no-cli-pager', '--output', 'json'
  }

  It 'uses another region for one call when asked, and names the region once' {
    $null = Connect-Aws -Settings $settings
    $null = Invoke-Aws @('bedrock', 'get-model-invocation-logging-configuration') -Region 'us-west-2'
    $call = $global:VerifyAwsStub.Calls[-1]
    @($call | Where-Object { $_ -eq '--region' }) | Should -HaveCount 1
    $call[[array]::IndexOf($call, '--region') + 1] | Should -Be 'us-west-2'
  }

  It 'returns the JSON as objects, and nothing for empty output' {
    $null = Connect-Aws -Settings $settings
    $global:VerifyAwsStub.Output['ec2 describe-vpcs'] = '{"Vpcs":[{"VpcId":"vpc-1"}]}'
    $global:VerifyAwsStub.Output['bedrock get-model-invocation-logging-configuration'] = ''
    (Invoke-Aws @('ec2', 'describe-vpcs')).Vpcs[0].VpcId | Should -Be 'vpc-1'
    Invoke-Aws @('bedrock', 'get-model-invocation-logging-configuration') | Should -BeNullOrEmpty
  }

  It 'throws with AWS''s message when a call fails' {
    $null = Connect-Aws -Settings $settings
    $global:VerifyAwsStub.Fail['rds describe-db-instances'] = 'An error occurred (DBInstanceNotFound) when calling the DescribeDBInstances operation: DBInstance claude-gateway-dev not found.'
    { Invoke-Aws @('rds', 'describe-db-instances') } | Should -Throw '*aws rds describe-db-instances failed. AWS said: *DBInstanceNotFound*'
  }

  It 'tells the operator to sign in when AWS can''t be called' {
    $global:VerifyAwsStub.Fail['sts get-caller-identity'] = 'Error when retrieving token from sso: Token has expired and refresh failed'
    # Both lines, because the profile is only in the repository's .aws/config.
    { Connect-Aws -Settings $settings } | Should -Throw ("couldn't call AWS. Sign in from the repository root, in this PowerShell window:*" +
      '$env:AWS_CONFIG_FILE = "$PWD\.aws\config"*aws sso login --profile dot-web-internal*Token has expired*')
  }

  It 'refuses another account' {
    $global:VerifyAwsStub.Account = '111111111111'
    { Connect-Aws -Settings $settings } | Should -Throw 'signed in to account 111111111111, not 577881328002 (DOT-Web-Internal).'
  }

  It 'uses the repository''s .aws/config unless AWS_CONFIG_FILE is already set' {
    $env:AWS_CONFIG_FILE = $null
    $null = Connect-Aws -Settings $settings
    $env:AWS_CONFIG_FILE | Should -Be (Join-Path (Resolve-Path (Join-Path $PSScriptRoot '..')).Path '.aws\config')
    $env:AWS_CONFIG_FILE = 'C:\elsewhere\config'
    $null = Connect-Aws -Settings $settings
    $env:AWS_CONFIG_FILE | Should -Be 'C:\elsewhere\config'
  }
}
