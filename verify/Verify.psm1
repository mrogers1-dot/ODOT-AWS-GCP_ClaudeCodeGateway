# Helpers every verify/ script shares: the PASS and FAIL results and their summary, AWS
# calls with the project's profile and region, and address ranges. Each script imports this
# module, calls Reset-CheckResult and Connect-Aws, records each check with Add-CheckResult,
# and ends with Complete-Check.

$script:results = [Collections.Generic.List[object]]::new()
$script:awsProfile = $null
$script:awsRegion = $null

# Empties the results, so a run doesn't count an earlier run's checks.
function Reset-CheckResult {
  $script:results.Clear()
}

# Records one check's result and prints it. $Item names what the check proves: a
# verification step, a requirement, or the part of a request such as N3.
function Add-CheckResult([string] $Item, [string] $Check, [bool] $Passed, [string] $Detail) {
  $script:results.Add([pscustomobject] @{ Item = $Item; Check = $Check; Passed = $Passed; Detail = $Detail })
  Write-Host "$(if ($Passed) { 'PASS' } else { 'FAIL' }) [$Item] $Check$(if ($Detail) { ": $Detail" })"
}

function Get-CheckResult { $script:results.ToArray() }

# One check's result, for a module function to return and the script to record with
# Add-Check, so the module's logic can be tested without printing.
function New-Check([string] $Item, [string] $Check, [bool] $Passed, [string] $Detail) {
  [pscustomobject] @{ Item = $Item; Check = $Check; Passed = $Passed; Detail = $Detail }
}

# Records and prints each check New-Check made.
function Add-Check([object[]] $Checks) {
  foreach ($c in $Checks) { Add-CheckResult $c.Item $c.Check $c.Passed $c.Detail }
}

# Prints the summary and ends the calling script: exit code 0 when every check passed, 1
# when any failed or none ran, because a run with no checks proved nothing.
function Complete-Check([Parameter(Mandatory)] [string] $PassMessage) {
  $failed = @($script:results | Where-Object { -not $_.Passed })
  if ($script:results.Count -eq 0) {
    Write-Host 'FAIL no check ran.'
    exit 1
  }
  if ($failed.Count -gt 0) {
    Write-Host "FAIL $($failed.Count) of $($script:results.Count) checks failed:"
    foreach ($f in $failed) { Write-Host "  [$($f.Item)] $($f.Check)$(if ($f.Detail) { ": $($f.Detail)" })" }
    exit 1
  }
  Write-Host "PASS every check passed ($($script:results.Count)). $PassMessage"
  exit 0
}

# Prints why the check can't go on and ends the calling script with exit code 1. For a
# problem that leaves nothing to check, such as the wrong account.
function Stop-Check([string] $Message) {
  Write-Host "FAIL $Message"
  exit 1
}

# Sets the profile and region every Invoke-Aws call uses, from the settings file, and points
# the AWS CLI at the repository's .aws/config unless AWS_CONFIG_FILE is already set. Then
# checks that the operator is signed in to the project's account, and returns who they are.
# Throws a message for the operator when AWS can't be called or the account is another.
function Connect-Aws([Parameter(Mandatory)] [object] $Settings) {
  if (-not $env:AWS_CONFIG_FILE) { $env:AWS_CONFIG_FILE = Join-Path (Resolve-Path (Join-Path $PSScriptRoot '..')).Path '.aws\config' }
  $script:awsProfile = $Settings.aws.sso_profile
  $script:awsRegion = $Settings.aws.region
  try {
    $identity = Invoke-Aws @('sts', 'get-caller-identity')
  } catch {
    # Both lines: the profile is only in the repository's .aws/config, and this script's
    # AWS_CONFIG_FILE doesn't reach the operator's PowerShell window.
    throw ("couldn't call AWS. Sign in from the repository root, in this PowerShell window:`n" +
      "  `$env:AWS_CONFIG_FILE = `"`$PWD\.aws\config`"`n  aws sso login --profile $($Settings.aws.sso_profile)`n$($_.Exception.Message)")
  }
  if ($identity.Account -ne $Settings.aws.account_id) {
    throw "signed in to account $($identity.Account), not $($Settings.aws.account_id) ($($Settings.aws.account_name))."
  }
  $identity
}

# Runs aws with the profile and region Connect-Aws set, or -Region for this call, and
# returns its JSON output as objects, or nothing for empty output. Throws with AWS's message
# on failure.
function Invoke-Aws([Parameter(Mandatory)] [string[]] $Arguments, [string] $Region) {
  if (-not $script:awsProfile) { throw 'Invoke-Aws needs Connect-Aws first.' }
  $common = @('--profile', $script:awsProfile, '--region', $(if ($Region) { $Region } else { $script:awsRegion }), '--no-cli-pager', '--output', 'json')
  $raw = aws @Arguments @common 2>&1
  $text = ($raw | ForEach-Object { "$_" }) -join "`n"
  if ($LASTEXITCODE -ne 0) { throw "aws $($Arguments[0]) $($Arguments[1]) failed. AWS said: $text" }
  if ($text.Trim()) { $text | ConvertFrom-Json }
}

# True when the IPv4 address $Address is in the IPv4 block $Cidr. An IPv6 address is in
# none.
function Test-InCidr([string] $Address, [string] $Cidr) {
  $ip = [Net.IPAddress]::Parse($Address)
  if ($ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) { return $false }
  $network, $bits = $Cidr -split '/'
  $toNumber = { param($a) $b = $a.GetAddressBytes(); [Array]::Reverse($b); [BitConverter]::ToUInt32($b, 0) }
  $mask = if ([int] $bits -eq 0) { [uint32] 0 } else { [uint32] ([uint32]::MaxValue -shl (32 - [int] $bits)) }
  ((& $toNumber $ip) -band $mask) -eq ((& $toNumber ([Net.IPAddress]::Parse($network))) -band $mask)
}

# True when $Address is a private IPv4 address under RFC 1918: 10/8, 172.16/12, or
# 192.168/16. Shared (RFC 6598), loopback, and link-local addresses aren't.
function Test-PrivateAddress([string] $Address) {
  [bool] (@('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16') | Where-Object { Test-InCidr $Address $_ })
}

Export-ModuleMember -Function Reset-CheckResult, Add-CheckResult, Get-CheckResult, New-Check, Add-Check, Complete-Check, Stop-Check,
  Connect-Aws, Invoke-Aws, Test-InCidr, Test-PrivateAddress
