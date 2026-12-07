# Tests for verify/FindMarker.psm1, the marker search's logic (tasks 15.1 and 19.1). None
# of it calls AWS: verify/find-marker.tests.ps1 tests the script with a stubbed aws.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot 'FindMarker.psm1') -Force
}

Describe 'Test-Marker' {
  It 'accepts a marker of at least 12 letters, digits, dots, underscores, and hyphens' {
    Test-Marker 'marker-a1B2c3D4e5F6g7H8' | Should -BeNullOrEmpty
    Test-Marker '10.226.90.193' | Should -BeNullOrEmpty
    Test-Marker 'abc_DEF.123-' | Should -BeNullOrEmpty
  }

  It 'refuses a marker shorter than 12 characters, which could match ordinary log text by chance' {
    Test-Marker 'marker-1234' | Should -Match 'at least 12 characters'
    Test-Marker '' | Should -Match 'at least 12 characters'
  }

  It 'refuses any character a query or URL would have to escape' {
    foreach ($bad in 'marker abcdefghij', 'marker"abcdefghij', 'marker/abcdefghij', 'marker*abcdefghij', 'marker%abcdefghij', "marker`tabcdefghij", 'markerébcdefghij') {
      Test-Marker $bad | Should -Match 'only letters, digits' -Because "'$bad'"
    }
  }
}

Describe 'New-ControlMarker' {
  It 'makes a new marker each time, which names the script and passes Test-Marker' {
    $first = New-ControlMarker
    $first | Should -Match '^find-marker-control-[a-z0-9]{16}$'
    Test-Marker $first | Should -BeNullOrEmpty
    New-ControlMarker | Should -Not -Be $first
  }
}

Describe 'Get-MarkerQuery' {
  It 'matches the marker in any case, with its dots escaped, and counts the events in each log group and stream' {
    $q = Get-MarkerQuery '10.226.90.193'
    $commands = @($q -split '\|' | ForEach-Object Trim)
    $commands[0] | Should -BeExactly 'filter @message like /(?i)10\.226\.90\.193/'
    $commands[1] | Should -BeExactly 'stats count(*) as events, min(@timestamp) as first, max(@timestamp) as last by @log, @logStream'
    $commands | Should -HaveCount 2
  }

  It 'never returns the matching text, which may be a developer''s prompt' {
    $q = Get-MarkerQuery 'marker-a1B2c3D4e5F6g7H8'
    @($q -split '\|' | Where-Object { $_ -match '@message' }) | Should -HaveCount 1
    $q | Should -Not -Match '\b(fields|display)\b'
  }
}

Describe 'Get-MarkerLogGroup' {
  BeforeAll {
    $script:expectedDev = '/aws/rds/instance/claude-gateway-dev/postgresql', '/aws/rds/instance/claude-gateway-dev/upgrade',
    '/ecs/claude-gateway-dev', '/vpc/claude-gateway/flow-logs'
  }

  It 'searches the ECS, RDS, and flow log groups, and every other group found for the environment' {
    $found = '/ecs/claude-gateway-dev', '/aws/ecs/containerinsights/claude-gateway-dev/performance', '/vpc/claude-gateway/flow-logs',
    '/aws/rds/instance/claude-gateway-dev/postgresql', '/aws/rds/instance/claude-gateway-dev/upgrade'
    $groups = Get-MarkerLogGroup -Project 'claude-gateway' -Environment 'dev' -Found $found
    $groups.Search | Should -Be (@($expectedDev) + '/aws/ecs/containerinsights/claude-gateway-dev/performance' | Sort-Object)
    $groups.Missing | Should -BeNullOrEmpty
  }

  It 'lists each expected group that doesn''t exist as missing, and doesn''t search it' {
    $groups = Get-MarkerLogGroup -Project 'claude-gateway' -Environment 'dev' -Found '/ecs/claude-gateway-dev', '/vpc/claude-gateway/flow-logs'
    $groups.Missing | Should -Be '/aws/rds/instance/claude-gateway-dev/postgresql', '/aws/rds/instance/claude-gateway-dev/upgrade'
    $groups.Search | Should -Be '/ecs/claude-gateway-dev', '/vpc/claude-gateway/flow-logs'
  }

  It 'names Production''s groups for prod, with the same shared flow log group' {
    $groups = Get-MarkerLogGroup -Project 'claude-gateway' -Environment 'prod' -Found @()
    $groups.Missing | Should -Be '/aws/rds/instance/claude-gateway-prod/postgresql', '/aws/rds/instance/claude-gateway-prod/upgrade',
    '/ecs/claude-gateway-prod', '/vpc/claude-gateway/flow-logs'
    @($groups.Search) | Should -HaveCount 0
  }
}

Describe 'Get-AccessLogPrefix' {
  It 'gives the access log folder for each UTC date from -Since to -Until, which the load balancer names for the day it delivered' {
    $since = [datetime]::new(2026, 12, 3, 18, 32, 0, [DateTimeKind]::Utc)
    $until = [datetime]::new(2026, 12, 4, 18, 47, 0, [DateTimeKind]::Utc)
    Get-AccessLogPrefix -AccountId '577881328002' -Region 'us-east-2' -Since $since -Until $until |
      Should -Be 'AWSLogs/577881328002/elasticloadbalancing/us-east-2/2026/12/03/', 'AWSLogs/577881328002/elasticloadbalancing/us-east-2/2026/12/04/'
  }

  It 'uses the UTC date, so an evening in Ohio is the next day''s folder' {
    # 8:30 PM Eastern on December 4 is 01:30 UTC on December 5.
    $evening = [DateTimeOffset]::new(2026, 12, 4, 20, 30, 0, [TimeSpan]::FromHours(-5)).UtcDateTime
    Get-AccessLogPrefix -AccountId '577881328002' -Region 'us-east-2' -Since $evening -Until $evening.AddMinutes(10) |
      Should -Be 'AWSLogs/577881328002/elasticloadbalancing/us-east-2/2026/12/05/'
  }
}

Describe 'Find-TextInAccessLog' {
  BeforeAll {
    # A gzipped access log file, named as the load balancer names them, from node $Node.
    function New-AccessLogFile([string] $Node, [string[]] $Lines, [string] $End = '20261204T1835Z') {
      $path = Join-Path $TestDrive "577881328002_elasticloadbalancing_us-east-2_app.claude-gateway-dev-alb.0123456789abcdef_${End}_${Node}_$([guid]::NewGuid().ToString('N').Substring(0, 8)).log.gz"
      $file = [IO.File]::Create($path)
      try {
        $gzip = [IO.Compression.GZipStream]::new($file, [IO.Compression.CompressionLevel]::Optimal)
        $writer = [IO.StreamWriter]::new($gzip, [Text.UTF8Encoding]::new($false))
        $writer.Write(($Lines -join "`n") + "`n")
        $writer.Dispose()
      } finally { $file.Dispose() }
      Get-Item $path
    }
    function New-AccessLogLine([string] $Path) {
      "https 2026-12-04T18:31:07.412Z app/claude-gateway-dev-alb/0123456789abcdef 10.226.90.193:52344 - -1 -1 -1 503 - 230 422 " +
      "`"GET https://claude-gateway-dev.internal.dot.state.oh.us:443$Path HTTP/1.1`" `"Mozilla/5.0`" TLS_AES_128_GCM_SHA256 TLSv1.3 - `"-`" `"-`""
    }
  }

  It 'finds the text in any case, and returns the file, its load balancer node, and the line numbers' {
    $hit = New-AccessLogFile '10.231.230.190' @((New-AccessLogLine '/'), (New-AccessLogLine '/MARKER-a1b2c3d4e5f6'), (New-AccessLogLine '/x?q=marker-a1b2c3d4e5f6'))
    $miss = New-AccessLogFile '10.231.231.75' @((New-AccessLogLine '/'), (New-AccessLogLine '/other'))
    $found = @(Find-TextInAccessLog -Path $hit.FullName, $miss.FullName -Text 'marker-a1b2c3d4e5f6')
    $found | Should -HaveCount 1
    $found[0].Name | Should -Be $hit.Name
    $found[0].Node | Should -Be '10.231.230.190'
    $found[0].Lines | Should -Be 2, 3
  }

  It 'never returns the matching line' {
    $hit = New-AccessLogFile '10.231.230.190' @(New-AccessLogLine '/marker-a1b2c3d4e5f6')
    $found = Find-TextInAccessLog -Path $hit.FullName -Text 'marker-a1b2c3d4e5f6'
    ($found | ConvertTo-Json -Depth 5) | Should -Not -Match 'GET|Mozilla'
  }

  It 'returns nothing when no file has the text' {
    $miss = New-AccessLogFile '10.231.230.190' @(New-AccessLogLine '/')
    Find-TextInAccessLog -Path $miss.FullName -Text 'marker-a1b2c3d4e5f6' | Should -BeNullOrEmpty
  }
}

Describe 'ConvertFrom-MarkerQueryResult' {
  It 'gives each row''s log group, without the account, its stream, its event count, and its first and last times' {
    # As aws logs get-query-results returns it: one list of fields for each row.
    $results = ('{"status":"Complete","results":[[{"field":"@log","value":"577881328002:/vpc/claude-gateway/flow-logs"},{"field":"@logStream","value":"eni-0a1b2c3d4e5f60718-all"},' +
      '{"field":"events","value":"12"},{"field":"first","value":"2026-12-03 16:05:12.000"},{"field":"last","value":"2026-12-03 16:15:40.000"}]]}' | ConvertFrom-Json).results
    $rows = @(ConvertFrom-MarkerQueryResult -Results $results)
    $rows | Should -HaveCount 1
    $rows[0].Group | Should -Be '/vpc/claude-gateway/flow-logs'
    $rows[0].Stream | Should -Be 'eni-0a1b2c3d4e5f60718-all'
    $rows[0].Events | Should -Be 12
    $rows[0].First | Should -Be '2026-12-03 16:05:12.000'
    $rows[0].Last | Should -Be '2026-12-03 16:15:40.000'
  }

  It 'gives nothing for no rows' {
    ConvertFrom-MarkerQueryResult -Results @() | Should -BeNullOrEmpty
  }
}

Describe 'Get-ControlCheck' {
  It 'passes when every load balancer node logged the control request' {
    $check = Get-ControlCheck -Node '10.231.230.190', '10.231.231.75' -Seen '10.231.231.75', '10.231.230.190' -Minutes 6
    $check.Passed | Should -BeTrue
    $check.Item | Should -Be 'Req 9.10'
    $check.Check | Should -Match 'access logs have caught up'
    $check.Detail | Should -Match '10\.231\.230\.190, 10\.231\.231\.75'
  }

  It 'fails, naming each node whose logs haven''t caught up, so a marker sent through it could still be on its way' {
    $check = Get-ControlCheck -Node '10.231.230.190', '10.231.231.75' -Seen '10.231.230.190' -Minutes 15
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Match 'after 15 minutes, no access log from 10\.231\.231\.75 has the control request'
  }

  It 'fails with the reason when no control request could be sent' {
    $check = Get-ControlCheck -Node @() -Seen @() -Minutes 0 -Problem 'the hostname didn''t resolve'
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Be 'the hostname didn''t resolve'
  }
}

Describe 'Get-AccessLogCheck' {
  BeforeAll {
    $script:bucket = 'claude-gateway-dev-alb-logs-577881328002'
  }

  It 'passes when the logs have caught up and no file has the marker' {
    $check = Get-AccessLogCheck -Bucket $bucket -Files 7 -Found @() -CaughtUp $true
    $check.Passed | Should -BeTrue
    $check.Item | Should -Be 'Req 9.10'
    $check.Check | Should -Be "no access log in s3://$bucket has the marker"
    $check.Detail | Should -Be '7 files searched'
  }

  It 'fails with each file and its line numbers when the marker is found' {
    $found = @(
      [pscustomobject] @{ Name = 'a_20261204T1835Z_10.231.230.190_x1.log.gz'; Node = '10.231.230.190'; Lines = @(2, 3) }
      [pscustomobject] @{ Name = 'b_20261204T1840Z_10.231.231.75_x2.log.gz'; Node = '10.231.231.75'; Lines = @(9) }
    )
    $check = Get-AccessLogCheck -Bucket $bucket -Files 7 -Found $found -CaughtUp $true
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Be 'found in 2 of 7 files: a_20261204T1835Z_10.231.230.190_x1.log.gz lines 2, 3; b_20261204T1840Z_10.231.231.75_x2.log.gz line 9'
  }

  It 'still fails a found marker when the logs haven''t caught up' {
    $found = @([pscustomobject] @{ Name = 'a.log.gz'; Node = '10.231.230.190'; Lines = @(1) })
    (Get-AccessLogCheck -Bucket $bucket -Files 1 -Found $found -CaughtUp $false).Detail | Should -Match '^found in 1 of 1 files'
  }

  It 'fails when no file has the marker but the logs haven''t caught up, because it could still be on its way' {
    $check = Get-AccessLogCheck -Bucket $bucket -Files 3 -Found @() -CaughtUp $false
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Match 'none of 3 files has it, but the logs may not have caught up'
  }

  It 'fails with the reason when the logs couldn''t be read' {
    $check = Get-AccessLogCheck -Bucket $bucket -Files 0 -Found @() -CaughtUp $true -Problem 'aws s3 sync failed. AWS said: NoSuchBucket'
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Be 'aws s3 sync failed. AWS said: NoSuchBucket'
  }
}

Describe 'Get-LogGroupCheck' {
  BeforeAll {
    $script:window = @{
      Since = [datetime]::new(2026, 12, 3, 18, 32, 0, [DateTimeKind]::Utc)
      Until = [datetime]::new(2026, 12, 4, 18, 47, 0, [DateTimeKind]::Utc)
    }
    function New-Hit([string] $Group, [string] $Stream, [int] $Events) {
      [pscustomobject] @{ Group = $Group; Stream = $Stream; Events = $Events; First = '2026-12-04 18:31:07.412'; Last = '2026-12-04 18:33:51.009' }
    }
  }

  It 'passes each searched group with no event, naming the window' {
    $checks = @(Get-LogGroupCheck -Search '/ecs/claude-gateway-dev', '/vpc/claude-gateway/flow-logs' -Missing @() -Hits @() @window)
    $checks | Should -HaveCount 2
    $checks[0].Check | Should -Be 'no event in /ecs/claude-gateway-dev has the marker'
    $checks | ForEach-Object { $_.Passed | Should -BeTrue; $_.Item | Should -Be 'Req 9.10'; $_.Detail | Should -Be 'searched 2026-12-03 18:32 to 2026-12-04 18:47 UTC' }
  }

  It 'fails a group with events, naming each stream, its count, and when, and passes the others' {
    $hits = (New-Hit '/ecs/claude-gateway-dev' 'gateway/gateway/0a1b2c3d' 2), (New-Hit '/ecs/claude-gateway-dev' 'gateway/token-refresher/0a1b2c3d' 1)
    $checks = @(Get-LogGroupCheck -Search '/ecs/claude-gateway-dev', '/vpc/claude-gateway/flow-logs' -Missing @() -Hits $hits @window)
    $checks[0].Passed | Should -BeFalse
    $checks[0].Detail | Should -Be ('3 events in 2 streams: gateway/gateway/0a1b2c3d (2, 2026-12-04 18:31:07.412 to 2026-12-04 18:33:51.009 UTC); ' +
      'gateway/token-refresher/0a1b2c3d (1, 2026-12-04 18:31:07.412 to 2026-12-04 18:33:51.009 UTC)')
    $checks[1].Passed | Should -BeTrue
  }

  It 'fails each missing group, because the marker can''t be shown absent from a group that isn''t there' {
    $checks = @(Get-LogGroupCheck -Search '/ecs/claude-gateway-dev' -Missing '/aws/rds/instance/claude-gateway-dev/postgresql' -Hits @() @window)
    $checks | Should -HaveCount 2
    $checks[1].Check | Should -Be 'no event in /aws/rds/instance/claude-gateway-dev/postgresql has the marker'
    $checks[1].Passed | Should -BeFalse
    $checks[1].Detail | Should -Be 'the log group doesn''t exist, so this can''t show the marker isn''t in it'
  }

  It 'fails every searched group with the reason when the query failed' {
    $checks = @(Get-LogGroupCheck -Search '/ecs/claude-gateway-dev', '/vpc/claude-gateway/flow-logs' -Missing @() -Hits @() -Problem 'the query ended Failed' @window)
    $checks | ForEach-Object { $_.Passed | Should -BeFalse; $_.Detail | Should -Be 'the query ended Failed' }
  }
}
