# The environment check, for tasks 14 (Development) and 18 (Production). It runs the
# design's verification steps 4 to 6 against one environment, from this machine, and the
# checks each task's Green step names:
#   - Step 4 (Requirements 1.2 and 11.1): the hostname resolves only to RFC 1918 addresses,
#     with no AAAA record. It must also be a CNAME to the environment's own load balancer
#     (Requirement 1.6).
#   - Step 5 (Requirements 2.1, 2.5, and 11.2): the certificate is trusted by Windows for the
#     hostname and issued by Amazon, so a certificate Netskope re-signed fails, and the
#     discovery document's issuer is exactly the Public URL. The certificate's SHA-256
#     fingerprint is printed for docs/developer-setup.md.
#   - Step 6 (Requirement 11.3): POST /oauth/device_authorization returns a user_code, which
#     shows the gateway reaches its database and can write to it. Each run creates one
#     device grant, which expires on its own after 10 minutes.
#   - Requirement 9.12: Bedrock model invocation logging is off in the environment's
#     bedrock.region.
#   - The tasks and the database match the settings: at least gateway.min_tasks healthy
#     tasks behind the load balancer, in every Availability Zone when the minimum is two or
#     more (Requirement 3.3), and the database Multi-AZ when database.multi_az says so
#     (Requirement 4.1).
#   - Requirement 1.7, when the minimum is two or more: every address the hostname resolves
#     to answers with a certificate Windows trusts for the hostname, with one in each
#     Availability Zone's load balancer subnet.
# Every check runs even when an earlier one fails. The HTTPS requests use no proxy and
# follow no redirect, as Claude Code does once the hostname is in NO_PROXY.
#
# Run it from a state network workstation, after signing in from the repository root:
#   $env:AWS_CONFIG_FILE = "$PWD\.aws\config"
#   aws sso login --profile dot-web-internal
#
# Usage:  .\verify\verify-env.ps1 -Environment dev
# Exit code 0 when every check passes, otherwise 1.
[CmdletBinding()]
param(
  [Parameter(Mandatory)] [ValidateSet('dev', 'prod')] [string] $Environment,
  # For tests: a copy of the settings file to read instead.
  [string] $SettingsPath = (Join-Path $PSScriptRoot '..\config\settings.yaml')
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Verify.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'VerifyEnv.psm1') -Force
Reset-CheckResult

$s = Read-Settings -Path $SettingsPath
$e = $s.environments.$Environment
$name = "$($s.project.name)-$Environment"
$hostName = $e.hostname
$publicUrl = "https://$hostName"
$label = @{ dev = 'Development'; prod = 'Production' }[$Environment]

try {
  $null = Connect-Aws -Settings $s
} catch {
  Stop-Check $_.Exception.Message
}
Write-Host "Checking $label ($publicUrl) from this machine."
Write-Host ''

# Step 4, and the CNAME to the load balancer, whose DNS name comes from AWS.
$dnsArgs = @{ HostName = $hostName }
try {
  $dnsArgs.LoadBalancerDnsName = @((Invoke-Aws @('elbv2', 'describe-load-balancers', '--names', "$name-alb")).LoadBalancers)[0].DNSName
} catch {
  $dnsArgs.LoadBalancerProblem = "the load balancer $name-alb couldn't be read: $($_.Exception.Message)"
}
Add-Check (Get-DnsCheck @dnsArgs)

# Step 5: the certificate, then the discovery document.
Add-Check (Get-CertificateCheck -Certificate (Get-TlsCertificate -HostName $hostName) -HostName $hostName)
Add-Check (Get-DiscoveryCheck -Response (Invoke-GatewayRequest -Uri "$publicUrl/.well-known/oauth-authorization-server" -Method Get) -PublicUrl $publicUrl)

# Step 6.
Add-Check (Get-DeviceAuthorizationCheck -Response (Invoke-GatewayRequest -Uri "$publicUrl/oauth/device_authorization" -Method Post))

# Requirement 9.12. The setting covers the whole account in a region, so it's checked even
# while the fallback is off.
$loggingArgs = @{ Region = $e.bedrock.region }
try { $loggingArgs.Configuration = Invoke-Aws @('bedrock', 'get-model-invocation-logging-configuration') -Region $e.bedrock.region }
catch { $loggingArgs.Problem = $_.Exception.Message }
Add-Check (Get-InvocationLoggingCheck @loggingArgs)

# The gateway tasks behind the load balancer.
$targetArgs = @{ AvailabilityZone = @($s.network.availability_zones); MinTasks = [int] $e.gateway.min_tasks }
try {
  $targetGroupArn = @((Invoke-Aws @('elbv2', 'describe-target-groups', '--names', "$name-gateway")).TargetGroups)[0].TargetGroupArn
  $targetArgs.TargetHealth = @((Invoke-Aws @('elbv2', 'describe-target-health', '--target-group-arn', $targetGroupArn)).TargetHealthDescriptions)
} catch {
  $targetArgs.Problem = $_.Exception.Message
}
Add-Check (Get-TargetHealthCheck @targetArgs)

# Requirement 1.7, where the tasks must be in every Availability Zone: each address the
# hostname resolves to, a load balancer node, answers with the trusted certificate. ELB
# creates a zone's node only once a target is registered there (requirements, Confirmed
# environment, Load balancers).
if ([int] $e.gateway.min_tasks -ge 2) {
  # A hostname that doesn't resolve leaves no node; the DNS check above says why.
  $addresses = try { @(Get-HostAddress -HostName $hostName) } catch { @() }
  $nodes = @($addresses | ForEach-Object { [pscustomobject] @{ Ip = $_; Certificate = Get-TlsCertificate -HostName $hostName -Address $_ } })
  Add-Check (Get-LoadBalancerZoneCheck -Node $nodes -AvailabilityZone @($s.network.availability_zones))
}

# The database. Not found is a result; any other error is a problem reading it.
$databaseArgs = @{ Identifier = $name; MultiAz = [bool] $e.database.multi_az }
try {
  $databaseArgs.Instance = @((Invoke-Aws @('rds', 'describe-db-instances', '--db-instance-identifier', $name)).DBInstances)[0]
} catch {
  if ($_.Exception.Message -notmatch 'DBInstanceNotFound') { $databaseArgs.Problem = $_.Exception.Message }
}
Add-Check (Get-DatabaseCheck @databaseArgs)

Write-Host ''
Complete-Check -PassMessage ("$label is verified: $hostName resolves privately to its load balancer, serves a trusted ACM certificate, " +
  'and the gateway booted with the right issuer and reaches its database. Bedrock invocation logging is off, and the tasks and ' +
  'database match the settings.')
