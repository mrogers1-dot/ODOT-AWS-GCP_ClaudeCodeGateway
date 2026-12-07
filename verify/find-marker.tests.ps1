# Tests for verify/find-marker.ps1 (tasks 15.1 and 19.1). Nothing leaves this machine:
#   - aws, Resolve-DnsName, and Invoke-WebRequest are replaced by stubs, global functions,
#     because the modules look them up from their own scopes. The stubs' state lives in a
#     global variable for the same reason.
#   - The aws stub keeps a pretend access log bucket. A control request to a load balancer
#     node adds a line with its path to that node's next log file, which the bucket gets
#     after a set number of syncs, as the load balancer delivers its logs every 5 minutes.
#   - While the tests run, PATH reaches only Terraform, which Read-Settings needs, and
#     System32, so the real aws can't be reached. TEMP points into the test drive, so the
#     script's work folder can be checked.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
  Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
  $script:script = Join-Path $PSScriptRoot 'find-marker.ps1'

  $script:marker = 'marker-a1B2c3D4e5F6g7H8'
  $script:hosts = @{ dev = 'claude-gateway-dev.internal.dot.state.oh.us'; prod = 'claude-gateway.internal.dot.state.oh.us' }
  $script:albs = @{
    dev  = 'internal-claude-gateway-dev-alb-1225553812.us-east-2.elb.amazonaws.com'
    prod = 'internal-claude-gateway-prod-alb-1026447074.us-east-2.elb.amazonaws.com'
  }

  # Runs find-marker.ps1 with no waiting between polls, and returns its exit code and output.
  function Invoke-Search([string] $Environment = 'dev', [hashtable] $Parameters = @{}) {
    $p = @{ Environment = $Environment; Marker = $marker; PollSeconds = 0; ControlTimeoutMinutes = 0.05 }
    foreach ($key in $Parameters.Keys) { $p[$key] = $Parameters[$key] }
    $output = & $script @p *>&1 | Out-String
    [pscustomobject] @{ ExitCode = $LASTEXITCODE; Output = $output }
  }

  function Get-AwsCall([string] $Operation) { @($global:FmStub.AwsCalls | Where-Object Operation -eq $Operation) }

  # How many times the script looked at the access logs: each look syncs today's folder
  # once, and the folder of each earlier date in the window.
  function Get-PollCount {
    $today = "/$([datetime]::UtcNow.ToString('yyyy/MM/dd'))/"
    @(Get-AwsCall 's3 sync' | Where-Object { $_.Args[2].EndsWith($today) }).Count
  }

  # The values after $Name in one recorded aws call, up to the next option.
  function Get-ArgValue([object] $Call, [string] $Name) {
    $a = @($Call.Args)
    $i = [array]::IndexOf($a, $Name)
    if ($i -lt 0) { return }
    for ($j = $i + 1; $j -lt $a.Count -and -not "$($a[$j])".StartsWith('--'); $j++) { $a[$j] }
  }

  function New-DnsRecord([string] $Name, [string] $Type, [string] $Value) {
    [pscustomobject] @{ Name = $Name; Type = $Type; Section = 'Answer'; IPAddress = if ($Type -eq 'A') { $Value }; NameHost = if ($Type -eq 'CNAME') { $Value } }
  }

  # One access log line, for a request from the admin workstation to $Path.
  function New-AccessLogLine([string] $Path, [string] $Environment = 'dev') {
    "https $([datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')) app/claude-gateway-$Environment-alb/0123456789abcdef 10.226.90.193:52344 - -1 -1 -1 503 - 230 422 " +
    "`"GET https://$($hosts[$Environment]):443$Path HTTP/1.1`" `"Mozilla/5.0`" TLS_AES_128_GCM_SHA256 TLSv1.3 - `"-`" `"-`""
  }

  # An access log file in the pretend bucket, delivered today by load balancer node $Node.
  function New-AccessLogObject([string] $Node, [string[]] $Lines, [string] $Environment = 'dev') {
    $now = [datetime]::UtcNow
    $name = "577881328002_elasticloadbalancing_us-east-2_app.claude-gateway-$Environment-alb.0123456789abcdef_$($now.ToString('yyyyMMddTHHmm'))Z_${Node}_$([guid]::NewGuid().ToString('N').Substring(0, 8)).log.gz"
    @{ Key = "AWSLogs/577881328002/elasticloadbalancing/us-east-2/$($now.ToString('yyyy/MM/dd'))/$name"; Lines = $Lines }
  }

  # A row of the marker query's results, as aws logs get-query-results returns it.
  function New-QueryRow([string] $Group, [string] $Stream, [int] $Events) {
    , @(
      @{ field = '@log'; value = "577881328002:$Group" }
      @{ field = '@logStream'; value = $Stream }
      @{ field = 'events'; value = "$Events" }
      @{ field = 'first'; value = '2026-12-04 18:31:07.412' }
      @{ field = 'last'; value = '2026-12-04 18:33:51.009' }
    )
  }

  # What AWS, DNS, and the load balancer answer for a deployed environment $Environment,
  # with two load balancer nodes. Each test changes what it needs.
  function New-Stub([string] $Environment) {
    $name = "claude-gateway-$Environment"
    @{
      Environment   = $Environment
      AwsCalls      = [Collections.Generic.List[object]]::new()
      WebCalls      = [Collections.Generic.List[object]]::new()
      Account       = '577881328002'
      Dns           = @((New-DnsRecord $hosts[$Environment] 'CNAME' $albs[$Environment]), (New-DnsRecord $albs[$Environment] 'A' '10.231.230.190'), (New-DnsRecord $albs[$Environment] 'A' '10.231.231.75'))
      Unreachable   = $false
      # Syncs after a control request before its node's log file is in the bucket.
      DeliveryDelay = 1
      Syncs         = 0
      Pending       = [Collections.Generic.List[object]]::new()
      Bucket        = [Collections.Generic.List[object]]::new()
      LogGroups     = @("/ecs/$name", "/aws/rds/instance/$name/postgresql", "/aws/rds/instance/$name/upgrade", '/vpc/claude-gateway/flow-logs',
        "/aws/ecs/containerinsights/$name/performance", '/ecs/claude-gateway-other')
      # Statuses get-query-results returns before Complete, and the rows it then returns.
      QueryStatuses = [Collections.Generic.List[string]]::new()
      QueryRows     = @()
      AwsErrors     = @{}
    }
  }
}

Describe 'verify/find-marker.ps1' {
  BeforeEach {
    $script:savedEnv = @{ PATH = $env:PATH; AWS_CONFIG_FILE = $env:AWS_CONFIG_FILE; TEMP = $env:TEMP; TMP = $env:TMP }
    $null = Set-TerraformOnlyPath (Join-Path $TestDrive 'bin')
    $env:AWS_CONFIG_FILE = Join-Path $TestDrive 'no-profiles'
    Set-Content $env:AWS_CONFIG_FILE ''
    $env:TEMP = $env:TMP = (New-Item -ItemType Directory -Force (Join-Path $TestDrive 'tmp')).FullName
    $global:FmStub = New-Stub 'dev'

    function global:aws {
      $s = $global:FmStub
      $call = @($args)
      $operation = "$($args[0]) $($args[1])"
      $s.AwsCalls.Add([pscustomobject] @{ Operation = $operation; Args = $call })
      $global:LASTEXITCODE = 0
      if ($s.AwsErrors.ContainsKey($operation)) {
        $global:LASTEXITCODE = 254
        return "aws: [ERROR]: An error occurred ($($s.AwsErrors[$operation])) when calling the operation"
      }
      switch ($operation) {
        'sts get-caller-identity' { "{`"Account`":`"$($s.Account)`"}" }
        's3 sync' {
          # Delivers the log files that are due, then copies those under the prefix.
          $s.Syncs++
          foreach ($p in @($s.Pending | Where-Object { $_.Due -le $s.Syncs })) {
            $s.Bucket.Add((New-AccessLogObject $p.Node @($p.Line) $s.Environment))
            $null = $s.Pending.Remove($p)
          }
          $source = [regex]::Match($call[2], '^s3://(?<bucket>[^/]+)/(?<prefix>.*)$')
          if ($source.Groups['bucket'].Value -ne "claude-gateway-$($s.Environment)-alb-logs-577881328002") {
            $global:LASTEXITCODE = 1
            return 'fatal error: An error occurred (NoSuchBucket) when calling the ListObjectsV2 operation: The specified bucket does not exist'
          }
          foreach ($o in @($s.Bucket | Where-Object { $_.Key.StartsWith($source.Groups['prefix'].Value) })) {
            $path = Join-Path $call[3] (Split-Path $o.Key -Leaf)
            if (Test-Path $path) { continue }
            # The AWS CLI on Windows can't write a path longer than 259 characters (MAX_PATH)
            # unless long paths are turned on, and it writes each file first under its name
            # with a 9-character suffix, such as .EADf066E. PowerShell, which writes the
            # files here, has no such limit, so the stub refuses them as the CLI did on
            # December 7, 2026.
            if ($path.Length + 9 -gt 259) {
              $global:LASTEXITCODE = 1
              return "download failed: s3://$($source.Groups['bucket'].Value)/$($o.Key) to $path [Errno 2] No such file or directory: '$path.EADf066E'"
            }
            New-Item -ItemType Directory -Force $call[3] | Out-Null
            $file = [IO.File]::Create($path)
            try {
              $writer = [IO.StreamWriter]::new([IO.Compression.GZipStream]::new($file, [IO.Compression.CompressionLevel]::Fastest))
              $writer.Write(($o.Lines -join "`n") + "`n")
              $writer.Dispose()
            } finally { $file.Dispose() }
          }
        }
        'logs describe-log-groups' {
          $pattern = Get-ArgValue ([pscustomobject] @{ Args = $call }) '--log-group-name-pattern'
          $prefix = Get-ArgValue ([pscustomobject] @{ Args = $call }) '--log-group-name-prefix'
          $groups = @($s.LogGroups | Where-Object { ($pattern -and $_.Contains($pattern)) -or ($prefix -and $_.StartsWith($prefix)) })
          @{ logGroups = @($groups | ForEach-Object { @{ logGroupName = $_ } }) } | ConvertTo-Json -Depth 5
        }
        'logs start-query' { '{"queryId":"0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0"}' }
        'logs get-query-results' {
          if ($s.QueryStatuses.Count -gt 0) {
            $status = $s.QueryStatuses[0]
            $s.QueryStatuses.RemoveAt(0)
            if ($status -ne 'Complete') { return (@{ status = $status; results = @() } | ConvertTo-Json -Depth 6) }
          }
          @{ status = 'Complete'; results = @($s.QueryRows); statistics = @{ recordsMatched = 0 } } | ConvertTo-Json -Depth 6
        }
        default { throw "find-marker.ps1 made an unexpected aws call: aws $args" }
      }
    }

    function global:Resolve-DnsName {
      [CmdletBinding()]
      param([string] $Name, [string] $Type, [switch] $DnsOnly, [switch] $NoHostsFile)
      if ($Name -ne $hosts[$global:FmStub.Environment]) { throw "DNS name does not exist: $Name" }
      $global:FmStub.Dns
    }

    function global:Invoke-WebRequest {
      [CmdletBinding()]
      param([string] $Uri, [string] $Method, [switch] $SkipHttpErrorCheck, [int] $MaximumRedirection = 5, [switch] $NoProxy, [int] $TimeoutSec, [switch] $SkipCertificateCheck)
      $s = $global:FmStub
      $u = [uri] $Uri
      $s.WebCalls.Add([pscustomobject] @{ Uri = $Uri; Method = $Method; NoProxy = [bool] $NoProxy; SkipCertificateCheck = [bool] $SkipCertificateCheck })
      if ($s.Unreachable) { throw [Net.Http.HttpRequestException]::new('A connection attempt failed because the connected party did not properly respond') }
      $s.Pending.Add(@{ Node = $u.Host; Line = (New-AccessLogLine $u.AbsolutePath $s.Environment); Due = $s.Syncs + $s.DeliveryDelay })
      [pscustomobject] @{ StatusCode = 503; Content = '<html>503 Service Temporarily Unavailable</html>'; Headers = @{ Server = @('awselb/2.0') } }
    }
  }

  AfterEach {
    foreach ($name in $savedEnv.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnv[$name]) }
    # Function:\ without global: is the form that removes them from inside a test.
    Remove-Item Function:\aws, Function:\Resolve-DnsName, Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
    Remove-Variable -Scope Global -Name FmStub -ErrorAction SilentlyContinue
  }

  Context 'once the environment is deployed' {
    It 'passes when the marker is in no log group and no access log, once both nodes logged the control request, and exits 0' {
      $global:FmStub.Bucket.Add((New-AccessLogObject '10.231.230.190' @((New-AccessLogLine '/'), (New-AccessLogLine '/v1/messages'))))
      $r = Invoke-Search
      $r.ExitCode | Should -Be 0 -Because $r.Output
      $r.Output | Should -Not -Match '(?m)^FAIL'
      $r.Output | Should -Match 'PASS \[Req 9\.10\] the access logs have caught up: .*: 10\.231\.230\.190, 10\.231\.231\.75'
      $r.Output | Should -Match 'PASS \[Req 9\.10\] no access log in s3://claude-gateway-dev-alb-logs-577881328002 has the marker: 3 files searched'
      foreach ($group in '/ecs/claude-gateway-dev', '/aws/rds/instance/claude-gateway-dev/postgresql', '/aws/rds/instance/claude-gateway-dev/upgrade',
        '/vpc/claude-gateway/flow-logs', '/aws/ecs/containerinsights/claude-gateway-dev/performance') {
        $r.Output | Should -Match "PASS \[Req 9\.10\] no event in $([regex]::Escape($group)) has the marker: searched "
      }
      $r.Output | Should -Match 'PASS every check passed \(7\)'
    }

    It 'fails when a log group has the marker, naming the stream and times but not the text, and exits 1' {
      $global:FmStub.QueryRows = @(New-QueryRow '/ecs/claude-gateway-dev' 'gateway/gateway/0a1b2c3d4e5f' 2)
      $r = Invoke-Search
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'FAIL \[Req 9\.10\] no event in /ecs/claude-gateway-dev has the marker: 2 events in 1 stream: gateway/gateway/0a1b2c3d4e5f \(2, 2026-12-04 18:31:07\.412 to 2026-12-04 18:33:51\.009 UTC\)'
      $r.Output | Should -Match 'PASS \[Req 9\.10\] no event in /vpc/claude-gateway/flow-logs has the marker'
      $r.Output | Should -Match 'FAIL 1 of 7 checks failed'
    }

    It 'fails when an access log has the marker, naming the file and line but not the text' {
      $object = New-AccessLogObject '10.231.231.75' @((New-AccessLogLine '/'), (New-AccessLogLine "/v1/messages?note=$marker"))
      $global:FmStub.Bucket.Add($object)
      $r = Invoke-Search
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match "FAIL \[Req 9\.10\] no access log in s3://claude-gateway-dev-alb-logs-577881328002 has the marker: found in 1 of 3 files: $([regex]::Escape((Split-Path $object.Key -Leaf))) line 2"
      $r.Output | Should -Not -Match 'v1/messages|Mozilla'
    }

    It 'searches the access logs case-insensitively' {
      $global:FmStub.Bucket.Add((New-AccessLogObject '10.231.230.190' @(New-AccessLogLine "/$($marker.ToUpperInvariant())")))
      (Invoke-Search).Output | Should -Match 'FAIL \[Req 9\.10\] no access log in .* has the marker: found in 1 of 3 files'
    }

    It 'waits for a node whose log is late, and then passes' {
      $global:FmStub.DeliveryDelay = 3
      $r = Invoke-Search
      $r.ExitCode | Should -Be 0 -Because $r.Output
      $r.Output | Should -Match 'waiting for the access logs from 10\.231\.230\.190 and 10\.231\.231\.75'
      (Get-PollCount) | Should -BeGreaterThan 1
    }

    It 'sends one control request to each node''s address, with a new control marker in the path, following no redirect and using no proxy' {
      $null = Invoke-Search
      $calls = @($global:FmStub.WebCalls)
      $calls | Should -HaveCount 2
      ($calls | ForEach-Object { ([uri] $_.Uri).Host }) | Should -Be '10.231.230.190', '10.231.231.75'
      $calls | ForEach-Object {
        $_.Uri | Should -Match '^https://[0-9.]+/find-marker-control-[a-z0-9]{16}$'
        $_.Method | Should -Be 'Get'
        $_.NoProxy | Should -BeTrue
        $_.SkipCertificateCheck | Should -BeTrue
      }
      ([uri] $calls[0].Uri).AbsolutePath | Should -Be ([uri] $calls[1].Uri).AbsolutePath
    }

    It 'queries every searched group from -Since to the end of the wait, with the marker query' {
      $since = (Get-Date).AddHours(-3)
      $before = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
      $null = Invoke-Search 'dev' @{ Since = $since }
      $describe = Get-AwsCall 'logs describe-log-groups'
      (Get-ArgValue $describe[0] '--log-group-name-pattern') | Should -Be 'claude-gateway-dev'
      (Get-ArgValue $describe[1] '--log-group-name-prefix') | Should -Be '/vpc/claude-gateway/flow-logs'
      $query = (Get-AwsCall 'logs start-query')[0]
      (Get-ArgValue $query '--log-group-names') | Should -Be '/aws/ecs/containerinsights/claude-gateway-dev/performance', '/aws/rds/instance/claude-gateway-dev/postgresql',
      '/aws/rds/instance/claude-gateway-dev/upgrade', '/ecs/claude-gateway-dev', '/vpc/claude-gateway/flow-logs'
      [long] (Get-ArgValue $query '--start-time') | Should -Be ([DateTimeOffset]::new($since.ToUniversalTime()).ToUnixTimeSeconds())
      [long] (Get-ArgValue $query '--end-time') | Should -BeGreaterOrEqual $before
      $q = $query.Args[[array]::IndexOf(@($query.Args), '--query-string') + 1]
      $q | Should -Match ([regex]::Escape("like /(?i)$([regex]::Escape($marker))/"))
      $q | Should -Not -Match '\bfields\b'
    }

    It 'syncs the access log folder for each UTC date from -Since, from the environment''s bucket' {
      $since = [datetime]::UtcNow.AddDays(-1)
      $null = Invoke-Search 'dev' @{ Since = $since }
      $sources = @(Get-AwsCall 's3 sync' | ForEach-Object { $_.Args[2] } | Sort-Object -Unique)
      $sources | Should -Be ("s3://claude-gateway-dev-alb-logs-577881328002/AWSLogs/577881328002/elasticloadbalancing/us-east-2/$($since.ToString('yyyy/MM/dd'))/",
        "s3://claude-gateway-dev-alb-logs-577881328002/AWSLogs/577881328002/elasticloadbalancing/us-east-2/$([datetime]::UtcNow.ToString('yyyy/MM/dd'))/")
      (Get-AwsCall 's3 sync')[0].Args | Should -Contain '--only-show-errors'
    }

    It 'waits for a query that''s still running' {
      $global:FmStub.QueryStatuses.AddRange([string[]] @('Scheduled', 'Running'))
      $r = Invoke-Search
      $r.ExitCode | Should -Be 0 -Because $r.Output
      Get-AwsCall 'logs get-query-results' | Should -HaveCount 3
    }

    It 'fails every searched group when the query doesn''t complete' {
      $global:FmStub.QueryStatuses.Add('Failed')
      $r = Invoke-Search
      $r.ExitCode | Should -Be 1 -Because $r.Output
      ([regex]::Matches($r.Output, 'FAIL \[Req 9\.10\] no event in \S+ has the marker: the Logs Insights query ended Failed')).Count | Should -Be 5
    }

    It 'deletes its work folder, with the downloaded access logs' {
      $null = Invoke-Search
      $global:FmStub.Syncs | Should -BeGreaterThan 0
      @(Get-ChildItem $env:TEMP -Directory -Filter 'find-marker-*') | Should -HaveCount 0
    }

    It 'searches Production''s bucket, nodes, and groups for prod' {
      $global:FmStub = New-Stub 'prod'
      $r = Invoke-Search 'prod'
      $r.ExitCode | Should -Be 0 -Because $r.Output
      $r.Output | Should -Match 's3://claude-gateway-prod-alb-logs-577881328002'
      $r.Output | Should -Match 'no event in /ecs/claude-gateway-prod has the marker'
      $r.Output | Should -Match 'no event in /vpc/claude-gateway/flow-logs has the marker'
      $r.Output | Should -Not -Match 'claude-gateway-dev'
    }
  }

  Context 'today, before the full apply' {
    BeforeEach {
      # One load balancer node, and no RDS or Container Insights log groups yet.
      $global:FmStub.Dns = @($global:FmStub.Dns[0], $global:FmStub.Dns[1])
      $global:FmStub.LogGroups = @('/ecs/claude-gateway-dev', '/vpc/claude-gateway/flow-logs')
    }

    It 'fails each RDS log group, which doesn''t exist yet, passes the rest, and exits 1' {
      $r = Invoke-Search
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'PASS \[Req 9\.10\] the access logs have caught up: .*: 10\.231\.230\.190'
      $r.Output | Should -Match 'PASS \[Req 9\.10\] no event in /ecs/claude-gateway-dev has the marker'
      $r.Output | Should -Match 'FAIL \[Req 9\.10\] no event in /aws/rds/instance/claude-gateway-dev/postgresql has the marker: the log group doesn''t exist'
      $r.Output | Should -Match 'FAIL \[Req 9\.10\] no event in /aws/rds/instance/claude-gateway-dev/upgrade has the marker: the log group doesn''t exist'
      $r.Output | Should -Match 'FAIL 2 of 6 checks failed'
      (Get-ArgValue (Get-AwsCall 'logs start-query')[0] '--log-group-names') | Should -Be '/ecs/claude-gateway-dev', '/vpc/claude-gateway/flow-logs'
    }
  }

  Context 'when the access logs can''t show the marker is absent' {
    It 'fails the control and access log checks after the wait when a node never logs the control request, and still searches the log groups' {
      $global:FmStub.DeliveryDelay = 1000
      $r = Invoke-Search 'dev' @{ ControlTimeoutMinutes = 0 }
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'FAIL \[Req 9\.10\] the access logs have caught up: .*: after 0 minutes, no access log from 10\.231\.230\.190, 10\.231\.231\.75 has the control request'
      $r.Output | Should -Match 'FAIL \[Req 9\.10\] no access log in .* has the marker: none of 0 files has it, but the logs may not have caught up'
      $r.Output | Should -Match 'PASS \[Req 9\.10\] no event in /ecs/claude-gateway-dev has the marker'
    }

    It 'still fails a marker found in the access logs when they haven''t caught up' {
      $global:FmStub.DeliveryDelay = 1000
      $global:FmStub.Bucket.Add((New-AccessLogObject '10.231.230.190' @(New-AccessLogLine "/$marker")))
      (Invoke-Search 'dev' @{ ControlTimeoutMinutes = 0 }).Output | Should -Match 'FAIL \[Req 9\.10\] no access log in .* has the marker: found in 1 of 1 files'
    }

    It 'doesn''t wait when a control request gets no response, and says to run it from the state network' {
      $global:FmStub.Unreachable = $true
      $r = Invoke-Search 'dev' @{ ControlTimeoutMinutes = 15 }
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'FAIL \[Req 9\.10\] the access logs have caught up: .*: the control request to 10\.231\.230\.190 got no response: .*Run this from the state network'
      $r.Output | Should -Match 'FAIL \[Req 9\.10\] no access log in .* has the marker: none of 0 files has it, but the logs may not have caught up'
      (Get-PollCount) | Should -Be 1
    }

    It 'fails when the hostname doesn''t resolve' {
      $global:FmStub.Dns = @()
      $r = Invoke-Search
      $r.Output | Should -Match 'FAIL \[Req 9\.10\] the access logs have caught up: .*: claude-gateway-dev\.internal\.dot\.state\.oh\.us has no A record'
      $global:FmStub.WebCalls | Should -HaveCount 0
    }

    It 'fails both access log checks with AWS''s message when the bucket can''t be read' {
      $global:FmStub.AwsErrors['s3 sync'] = 'NoSuchBucket'
      $r = Invoke-Search
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'FAIL \[Req 9\.10\] the access logs have caught up: .*: the access logs couldn''t be read: aws s3 sync failed.*NoSuchBucket'
      $r.Output | Should -Match 'FAIL \[Req 9\.10\] no access log in .* has the marker: aws s3 sync failed.*NoSuchBucket'
    }
  }

  Context 'refusing to start' {
    It 'refuses a marker that''s too short or needs escaping, before calling AWS' {
      foreach ($bad in 'marker-1', 'marker /etc/passwd') {
        $r = Invoke-Search 'dev' @{ Marker = $bad }
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match '(?m)^FAIL the marker '
      }
      $global:FmStub.AwsCalls | Should -HaveCount 0
    }

    It 'refuses a -Since in the future' {
      $r = Invoke-Search 'dev' @{ Since = (Get-Date).AddHours(1) }
      $r.ExitCode | Should -Be 1
      $r.Output | Should -Match 'FAIL -Since .* must be in the past'
      $global:FmStub.AwsCalls | Should -HaveCount 0
    }

    It 'stops before any request when signed in to another account' {
      $global:FmStub.Account = '111111111111'
      $r = Invoke-Search
      $r.ExitCode | Should -Be 1
      $r.Output | Should -Match 'FAIL signed in to account 111111111111, not 577881328002'
      $global:FmStub.WebCalls | Should -HaveCount 0
    }

    It 'refuses an environment other than dev or prod' {
      { & $script -Environment 'staging' -Marker $marker } | Should -Throw
    }
  }
}
