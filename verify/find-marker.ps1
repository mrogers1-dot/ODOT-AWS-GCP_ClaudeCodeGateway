# The marker search, for tasks 15.1 (Development) and 19.1 (Production): the design's
# no-content-in-logs check (Requirement 9.10). A tester sends a prompt that contains a new
# marker, and this script then shows the marker is in none of the environment's log groups
# and none of its load balancer access logs.
#   - Access logs: the load balancer delivers each node's log to S3 every 5 minutes, so a
#     search right after the prompt could miss it. The script first sends a control request,
#     with a control marker in its path, to each load balancer node the hostname resolves
#     to, and waits until every node's access log has it. It then searches every access log
#     file delivered from -Since on.
#   - Log groups: one CloudWatch Logs Insights query, from -Since to when the wait ends,
#     across the environment's ECS and RDS groups, the shared flow log group, and every
#     other group whose name contains claude-gateway-<env>. An expected group that doesn't
#     exist fails, because the marker can't be shown absent from it.
# A match is reported by where it is: the log group, stream, and time, or the access log
# file and line. The matching text is never printed, because it may be a developer's prompt.
#
# Run it from a state network workstation, once the tester's prompt has been answered,
# after signing in from the repository root:
#   $env:AWS_CONFIG_FILE = "$PWD\.aws\config"
#   aws sso login --profile dot-web-internal
#
# Usage:  .\verify\find-marker.ps1 -Environment dev -Marker marker-<16 random characters>
# Exit code 0 when the marker is found nowhere and every log could be searched, otherwise 1.
[CmdletBinding()]
param(
  [Parameter(Mandatory)] [ValidateSet('dev', 'prod')] [string] $Environment,
  # At least 12 letters, digits, dots, underscores, or hyphens.
  [Parameter(Mandatory)] [string] $Marker,
  # The start of the search. The prompt must have been sent after it.
  [datetime] $Since = (Get-Date).AddHours(-24),
  # How long to wait for every load balancer node to log the control request.
  [double] $ControlTimeoutMinutes = 15,
  # The time between looks at the access logs. The tests set it to 0.
  [double] $PollSeconds = 30,
  # For tests: a copy of the settings file to read instead.
  [string] $SettingsPath = (Join-Path $PSScriptRoot '..\config\settings.yaml')
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Verify.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'VerifyEnv.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'FindMarker.psm1') -Force
Reset-CheckResult

$problem = Test-Marker $Marker
if ($problem) { Stop-Check "$problem." }
$sinceUtc = $Since.ToUniversalTime()
if ($sinceUtc -ge [datetime]::UtcNow) { Stop-Check "-Since ($Since) must be in the past." }

$s = Read-Settings -Path $SettingsPath
$e = $s.environments.$Environment
$name = "$($s.project.name)-$Environment"
$hostName = $e.hostname
$bucket = "$name-alb-logs-$($s.aws.account_id)"
$label = @{ dev = 'Development'; prod = 'Production' }[$Environment]
try {
  $null = Connect-Aws -Settings $s
} catch {
  Stop-Check $_.Exception.Message
}
Write-Host "Searching $label's log groups and access logs for $Marker, from $($sinceUtc.ToString('yyyy-MM-dd HH:mm')) UTC. A match is shown by where it is, never by its text."
Write-Host ''

# A control request to each load balancer node. Each goes to the node's address, so the
# certificate, which names the hostname, isn't checked; the request carries nothing.
$control = New-ControlMarker
$nodes = @()
$controlProblem = $null
try {
  $nodes = @(Resolve-DnsName -Name $hostName -Type A -DnsOnly -NoHostsFile -ErrorAction Stop |
      Where-Object { $_.Section -eq 'Answer' -and $_.Type -eq 'A' } | ForEach-Object IPAddress | Sort-Object -Unique)
  if ($nodes.Count -eq 0) { $controlProblem = "$hostName has no A record, so no control request could be sent" }
} catch {
  $controlProblem = "$hostName didn't resolve, so no control request could be sent: $($_.Exception.Message)"
}
foreach ($ip in $nodes) {
  $response = Invoke-GatewayRequest -Uri "https://$ip/$control" -Method Get -SkipCertificateCheck
  if ($response.Error) {
    $controlProblem = "the control request to $ip got no response: $($response.Error). Run this from the state network"
    break
  }
}
if (-not $controlProblem) {
  Write-Host "Sent a control request to $($nodes -join ' and '). Waiting up to $ControlTimeoutMinutes minutes for the access logs to catch up."
}

# The access logs, downloaded into a work folder that's deleted at the end. Each look
# downloads only the files that are new since the last. Each day's files go in a folder
# named for the date, such as 20261203, not under the key's own AWSLogs/... path: the AWS
# CLI on Windows can't write a path longer than 259 characters, and a file's name alone is
# about 125.
$folder = Join-Path ([IO.Path]::GetTempPath()) "find-marker-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
$null = New-Item -ItemType Directory $folder
try {
  $seen = [Collections.Generic.HashSet[string]]::new()
  $searched = [Collections.Generic.HashSet[string]]::new()
  $accessProblem = $null
  $waitStart = Get-Date
  $deadline = $waitStart.AddMinutes($ControlTimeoutMinutes)
  while ($true) {
    try {
      foreach ($prefix in Get-AccessLogPrefix -AccountId $s.aws.account_id -Region $s.aws.region -Since $sinceUtc -Until ([datetime]::UtcNow)) {
        $day = $prefix -replace '^.*/(\d{4})/(\d{2})/(\d{2})/$', '$1$2$3'
        $null = Invoke-Aws @('s3', 'sync', "s3://$bucket/$prefix", (Join-Path $folder $day), '--only-show-errors')
      }
    } catch {
      $accessProblem = $_.Exception.Message
      break
    }
    if ($controlProblem) { break }
    $new = @(Get-ChildItem $folder -Recurse -File -Filter *.log.gz | Where-Object { $searched.Add($_.FullName) } | ForEach-Object FullName)
    foreach ($hit in Find-TextInAccessLog -Path $new -Text $control) { $null = $seen.Add($hit.Node) }
    $waiting = @($nodes | Where-Object { -not $seen.Contains($_) })
    if ($waiting.Count -eq 0 -or (Get-Date) -ge $deadline) { break }
    Write-Host "  waiting for the access logs from $($waiting -join ' and ') ($([math]::Round(((Get-Date) - $waitStart).TotalMinutes, 1)) of $ControlTimeoutMinutes minutes)"
    Start-Sleep -Seconds $PollSeconds
  }
  $controlCheck = Get-ControlCheck -Node $nodes -Seen @($seen) -Minutes ([math]::Round(((Get-Date) - $waitStart).TotalMinutes, 1)) `
    -Problem $(if ($controlProblem) { $controlProblem } elseif ($accessProblem) { "the access logs couldn't be read: $accessProblem" })
  Add-Check $controlCheck

  $files = @(Get-ChildItem $folder -Recurse -File -Filter *.log.gz | ForEach-Object FullName)
  $found = if (-not $accessProblem) { @(Find-TextInAccessLog -Path $files -Text $Marker) }
  Add-Check (Get-AccessLogCheck -Bucket $bucket -Files $files.Count -Found @($found) -CaughtUp $controlCheck.Passed -Problem $accessProblem)
} finally {
  Remove-Item $folder -Recurse -Force -ErrorAction SilentlyContinue
}

# The log groups, searched up to now, after the wait, which gives CloudWatch Logs time to
# take in the prompt's events too.
$untilUtc = [datetime]::UtcNow
$foundGroups = $null
try {
  $foundGroups = @(
    @((Invoke-Aws @('logs', 'describe-log-groups', '--log-group-name-pattern', $name)).logGroups) +
    @((Invoke-Aws @('logs', 'describe-log-groups', '--log-group-name-prefix', "/vpc/$($s.project.name)/flow-logs")).logGroups) |
      Where-Object { $_ } | ForEach-Object logGroupName)
} catch {
  Add-CheckResult 'Req 9.10' "the environment's log groups can be listed" $false $_.Exception.Message
}
if ($null -ne $foundGroups) {
  $groups = Get-MarkerLogGroup -Project $s.project.name -Environment $Environment -Found $foundGroups
  $hits = @()
  $queryProblem = $null
  if ($groups.Search.Count -gt 0) {
    try {
      $start = [DateTimeOffset]::new($sinceUtc).ToUnixTimeSeconds()
      $end = [DateTimeOffset]::new($untilUtc).ToUnixTimeSeconds()
      $query = Invoke-Aws (@('logs', 'start-query', '--log-group-names') + $groups.Search +
        @('--start-time', "$start", '--end-time', "$end", '--query-string', (Get-MarkerQuery $Marker)))
      $queryDeadline = (Get-Date).AddMinutes(10)
      while ($true) {
        $result = Invoke-Aws @('logs', 'get-query-results', '--query-id', $query.queryId)
        if ($result.status -notin 'Scheduled', 'Running') { break }
        if ((Get-Date) -ge $queryDeadline) { $queryProblem = "the query didn't finish in 10 minutes"; break }
        Start-Sleep -Seconds ([math]::Min($PollSeconds, 2))
      }
      if (-not $queryProblem) {
        if ($result.status -ne 'Complete') { $queryProblem = "the Logs Insights query ended $($result.status)" }
        else { $hits = @(ConvertFrom-MarkerQueryResult -Results @($result.results)) }
      }
    } catch {
      $queryProblem = $_.Exception.Message
    }
  }
  Add-Check (Get-LogGroupCheck -Search $groups.Search -Missing $groups.Missing -Hits $hits -Since $sinceUtc -Until $untilUtc -Problem $queryProblem)
}

Write-Host ''
Complete-Check -PassMessage "The marker is in none of $label's log groups or load balancer access logs (Requirement 9.10)."
