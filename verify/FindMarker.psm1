# The marker search's logic (tasks 15.1 and 19.1, Requirement 9.10). verify/find-marker.ps1
# makes the AWS calls and passes the results in.
#
# Each Get-*Check function returns one or more checks (Item, Check, Passed, Detail) for
# Add-CheckResult in verify/Verify.psm1.

# New-Check, shared with the other verify/ scripts.
Import-Module (Join-Path $PSScriptRoot 'Verify.psm1')

# Why $Marker can't be searched for, or nothing when it can. It must be at least 12
# characters, so ordinary log text can't match it by chance, and use only ASCII letters,
# digits, dots, underscores, and hyphens. Those need no quoting in a Logs Insights query
# and no percent-encoding in a URL, so a marker in a request path is logged as it was
# typed.
function Test-Marker([string] $Marker) {
  if ($Marker.Length -lt 12) { return "the marker must be at least 12 characters; '$Marker' is $($Marker.Length)" }
  if ($Marker -cnotmatch '^[A-Za-z0-9._-]+$') { return "the marker may use only letters, digits, dots, underscores, and hyphens; '$Marker' has others" }
}

# A new control marker, which the script puts in the path of its own request to each load
# balancer node. Its name says where it came from, for anyone who finds it in a log.
function New-ControlMarker {
  $alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789'
  $chars = 1..16 | ForEach-Object { $alphabet[[Security.Cryptography.RandomNumberGenerator]::GetInt32($alphabet.Length)] }
  "find-marker-control-$(-join $chars)"
}

# The CloudWatch Logs Insights query for $Marker, which Test-Marker has accepted. It
# matches in any case, in case a log changes the text's case, and returns only how many
# events matched in each log group and stream, and when. It never returns @message, so the
# script can't print a developer's prompt.
function Get-MarkerQuery([Parameter(Mandatory)] [string] $Marker) {
  "filter @message like /(?i)$([regex]::Escape($Marker))/ | " +
  'stats count(*) as events, min(@timestamp) as first, max(@timestamp) as last by @log, @logStream'
}

# The log groups to search, from the names of those that exist ($Found). The environment's
# ECS and RDS groups and the shared flow log group must exist: the names are the gateway
# module's and the network stack's. Any that doesn't is Missing, because the script can't
# show a marker is absent from a group that isn't there. Every other group found for the
# environment, such as Container Insights' or one added later, is searched too.
function Get-MarkerLogGroup {
  param(
    [Parameter(Mandatory)] [string] $Project,
    [Parameter(Mandatory)] [string] $Environment,
    [AllowEmptyCollection()] [string[]] $Found
  )
  $name = "$Project-$Environment"
  $expected = "/ecs/$name", "/aws/rds/instance/$name/postgresql", "/aws/rds/instance/$name/upgrade", "/vpc/$Project/flow-logs"
  $existing = @($Found | Where-Object { $_ })
  [pscustomobject] @{
    Search  = @($existing | Sort-Object -Unique)
    Missing = @($expected | Where-Object { $_ -notin $existing } | Sort-Object)
  }
}

# The access log folders to search: one for each UTC date from $Since to $Until. The load
# balancer names each folder for the date it delivered the files in it (load balancer
# documentation, Access log files).
function Get-AccessLogPrefix {
  param(
    [Parameter(Mandatory)] [string] $AccountId,
    [Parameter(Mandatory)] [string] $Region,
    [Parameter(Mandatory)] [datetime] $Since,
    [Parameter(Mandatory)] [datetime] $Until
  )
  $day = $Since.ToUniversalTime().Date
  while ($day -le $Until.ToUniversalTime().Date) {
    "AWSLogs/$AccountId/elasticloadbalancing/$Region/$($day.ToString('yyyy/MM/dd', [Globalization.CultureInfo]::InvariantCulture))/"
    $day = $day.AddDays(1)
  }
}

# The load balancer node that wrote an access log file, from the file's name:
# <account>_elasticloadbalancing_<region>_app.<id>_<end-time>_<node address>_<random>.log.gz.
function Get-AccessLogNode([Parameter(Mandatory)] [string] $Name) {
  $m = [regex]::Match($Name, '_\d{8}T\d{4}Z_(?<ip>\d{1,3}(?:\.\d{1,3}){3})_[A-Za-z0-9]+\.log\.gz$')
  if ($m.Success) { $m.Groups['ip'].Value }
}

# Searches gzipped access log files for $Text, in any case. Returns each file that has it,
# with its Name, the load balancer Node that wrote it, and the numbers of the Lines it's
# on. It never returns a line, which could hold a developer's text.
function Find-TextInAccessLog {
  param(
    [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $Path,
    [Parameter(Mandatory)] [string] $Text
  )
  foreach ($p in $Path) {
    $lines = [Collections.Generic.List[int]]::new()
    $file = [IO.File]::OpenRead($p)
    try {
      $reader = [IO.StreamReader]::new([IO.Compression.GZipStream]::new($file, [IO.Compression.CompressionMode]::Decompress))
      $number = 0
      while ($null -ne ($line = $reader.ReadLine())) {
        $number++
        if ($line.IndexOf($Text, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $lines.Add($number) }
      }
      $reader.Dispose()
    } finally { $file.Dispose() }
    if ($lines.Count -gt 0) {
      $name = Split-Path $p -Leaf
      [pscustomobject] @{ Name = $name; Node = (Get-AccessLogNode $name); Lines = $lines.ToArray() }
    }
  }
}

# The rows of Get-MarkerQuery's results, from aws logs get-query-results, each with its
# log group (without the account in front), stream, event count, and first and last times.
function ConvertFrom-MarkerQueryResult([AllowEmptyCollection()] [object[]] $Results) {
  foreach ($row in $Results) {
    $field = @{}
    foreach ($f in @($row)) { $field[$f.field] = $f.value }
    [pscustomobject] @{
      Group  = ($field['@log'] -split ':', 2)[-1]
      Stream = $field['@logStream']
      Events = [int] $field['events']
      First  = $field['first']
      Last   = $field['last']
    }
  }
}

# Whether the access logs have caught up: every load balancer node in $Node logged the
# control request, which the script sent after the tester's prompt. A node not in $Seen
# may still be delivering a log with the marker in it. $Problem says why no control
# request could be sent.
function Get-ControlCheck {
  param(
    [AllowEmptyCollection()] [string[]] $Node,
    [AllowEmptyCollection()] [string[]] $Seen,
    [double] $Minutes,
    [string] $Problem
  )
  $check = 'the access logs have caught up: each load balancer node logged a control request sent after the prompt'
  if ($Problem) { return New-Check 'Req 9.10' $check $false $Problem }
  $waiting = @($Node | Where-Object { $_ -notin $Seen })
  if ($waiting.Count -gt 0) {
    return New-Check 'Req 9.10' $check $false "after $Minutes minutes, no access log from $($waiting -join ', ') has the control request"
  }
  New-Check 'Req 9.10' $check $true (@($Node | Sort-Object) -join ', ')
}

# The access log search: no file in $Bucket has the marker. $Files is how many were
# searched, and $Found is Find-TextInAccessLog's result. When the logs haven't caught up
# ($CaughtUp is false), finding nothing proves nothing. $Problem says why they couldn't be
# read.
function Get-AccessLogCheck {
  param(
    [Parameter(Mandatory)] [string] $Bucket,
    [int] $Files,
    [AllowEmptyCollection()] [object[]] $Found,
    [bool] $CaughtUp,
    [string] $Problem
  )
  $check = "no access log in s3://$Bucket has the marker"
  if ($Problem) { return New-Check 'Req 9.10' $check $false $Problem }
  $hits = @($Found | Where-Object { $_ })
  if ($hits.Count -gt 0) {
    $where = ($hits | ForEach-Object { "$($_.Name) line$(if (@($_.Lines).Count -gt 1) { 's' }) $(@($_.Lines) -join ', ')" }) -join '; '
    return New-Check 'Req 9.10' $check $false "found in $($hits.Count) of $Files files: $where"
  }
  if (-not $CaughtUp) {
    return New-Check 'Req 9.10' $check $false "none of $Files files has it, but the logs may not have caught up (see the control request check)"
  }
  New-Check 'Req 9.10' $check $true "$Files files searched"
}

# The log group search: one check for each group, searched groups first. $Hits is
# ConvertFrom-MarkerQueryResult's result for the query from $Since to $Until. A missing
# group fails, because the marker can't be shown absent from it. $Problem says why the
# query didn't finish, which fails every searched group.
function Get-LogGroupCheck {
  param(
    [AllowEmptyCollection()] [string[]] $Search,
    [AllowEmptyCollection()] [string[]] $Missing,
    [AllowEmptyCollection()] [object[]] $Hits,
    [Parameter(Mandatory)] [datetime] $Since,
    [Parameter(Mandatory)] [datetime] $Until,
    [string] $Problem
  )
  $format = { param($t) $t.ToUniversalTime().ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture) }
  foreach ($group in @($Search | Where-Object { $_ })) {
    $check = "no event in $group has the marker"
    if ($Problem) { New-Check 'Req 9.10' $check $false $Problem; continue }
    $streams = @($Hits | Where-Object { $_ -and $_.Group -eq $group })
    if ($streams.Count -eq 0) {
      New-Check 'Req 9.10' $check $true "searched $(& $format $Since) to $(& $format $Until) UTC"
      continue
    }
    $events = ($streams | Measure-Object -Property Events -Sum).Sum
    $where = ($streams | ForEach-Object { "$($_.Stream) ($($_.Events), $($_.First) to $($_.Last) UTC)" }) -join '; '
    New-Check 'Req 9.10' $check $false "$events event$(if ($events -ne 1) { 's' }) in $($streams.Count) stream$(if ($streams.Count -ne 1) { 's' }): $where"
  }
  foreach ($group in @($Missing | Where-Object { $_ })) {
    New-Check 'Req 9.10' "no event in $group has the marker" $false 'the log group doesn''t exist, so this can''t show the marker isn''t in it'
  }
}

Export-ModuleMember -Function Test-Marker, New-ControlMarker, Get-MarkerQuery, Get-MarkerLogGroup, Get-AccessLogPrefix,
  Get-AccessLogNode, Find-TextInAccessLog, ConvertFrom-MarkerQueryResult, Get-ControlCheck, Get-AccessLogCheck, Get-LogGroupCheck
