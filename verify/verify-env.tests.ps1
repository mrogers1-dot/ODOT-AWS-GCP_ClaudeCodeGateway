# Tests for verify/verify-env.ps1 (tasks 14 and 18). Nothing leaves this machine:
#   - aws, Resolve-DnsName, and Invoke-WebRequest are replaced by stubs, global functions,
#     because the modules look them up from their own scopes. The stubs' state lives in a
#     global variable for the same reason.
#   - Get-TlsCertificate, which the script calls itself, is replaced with Pester's Mock.
#     verify/VerifyEnv.tests.ps1 tests the real one against a loopback TLS server.
#   - While the tests run, PATH reaches only Terraform, which Read-Settings needs, and
#     System32, so the real aws can't be reached.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
  Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
  Import-Module (Join-Path $PSScriptRoot 'VerifyEnv.psm1') -Force
  $script:check = Join-Path $PSScriptRoot 'verify-env.ps1'

  $script:hosts = @{ dev = 'claude-gateway-dev.internal.dot.state.oh.us'; prod = 'claude-gateway.internal.dot.state.oh.us' }
  $script:albs = @{
    dev  = 'internal-claude-gateway-dev-alb-1225553812.us-east-2.elb.amazonaws.com'
    prod = 'internal-claude-gateway-prod-alb-1026447074.us-east-2.elb.amazonaws.com'
  }

  # Runs verify-env.ps1 and returns its exit code and output.
  function Invoke-Check([string] $Environment, [hashtable] $Parameters = @{}) {
    $output = & $check -Environment $Environment @Parameters *>&1 | Out-String
    [pscustomobject] @{ ExitCode = $LASTEXITCODE; Output = $output }
  }

  function Get-AwsCall([string] $Operation) { @($global:VeStub.AwsCalls | Where-Object Operation -eq $Operation) }

  # The value after $Name in one recorded aws call.
  function Get-ArgValue([object] $Call, [string] $Name) {
    $a = @($Call.Args)
    $i = [array]::IndexOf($a, $Name)
    if ($i -ge 0) { $a[$i + 1] }
  }

  function New-DnsRecord([string] $Name, [string] $Type, [string] $Value, [string] $Section = 'Answer') {
    [pscustomobject] @{ Name = $Name; Type = $Type; Section = $Section; IPAddress = if ($Type -in 'A', 'AAAA') { $Value }; NameHost = if ($Type -eq 'CNAME') { $Value } }
  }

  # What AWS, DNS, and the gateway answer for a deployed environment $Environment. Each
  # test changes what it needs.
  function New-Stub([string] $Environment) {
    $h = $hosts[$Environment]
    $alb = $albs[$Environment]
    $url = "https://$h"
    @{
      AwsCalls  = [Collections.Generic.List[object]]::new()
      WebCalls  = [Collections.Generic.List[object]]::new()
      DnsCalls  = [Collections.Generic.List[object]]::new()
      Account   = '577881328002'
      AlbDns    = $alb
      Dns       = @{
        A    = @((New-DnsRecord $h 'CNAME' $alb), (New-DnsRecord $alb 'A' '10.231.230.184'), (New-DnsRecord $alb 'A' '10.231.231.150'))
        AAAA = @((New-DnsRecord $h 'CNAME' $alb), (New-DnsRecord 'us-east-2.elb.amazonaws.com' 'SOA' $null 'Authority'))
      }
      Web       = @{
        '/.well-known/oauth-authorization-server' = @{ Status = 200; Server = $null; Body = "{`"issuer`":`"$url`",`"token_endpoint`":`"$url/oauth/token`"}" }
        '/oauth/device_authorization'             = @{ Status = 200; Server = $null; Body = "{`"device_code`":`"dc`",`"user_code`":`"WDJB-MJHT`",`"verification_uri`":`"$url/device`",`"expires_in`":600}" }
      }
      Targets   = @(
        @{ Target = @{ Id = '10.231.230.21'; Port = 8080 }; TargetHealth = @{ State = 'healthy' } }
        @{ Target = @{ Id = '10.231.231.37'; Port = 8080 }; TargetHealth = @{ State = 'healthy' } }
      )
      Database  = @{ DBInstanceIdentifier = "claude-gateway-$Environment"; DBInstanceStatus = 'available'; MultiAZ = ($Environment -eq 'prod'); AvailabilityZone = 'us-east-2a'; SecondaryAvailabilityZone = if ($Environment -eq 'prod') { 'us-east-2b' } }
      Logging   = ''
      AwsErrors = @{}
    }
  }

  # The load balancer's own 503, which it sends while no task is healthy behind it.
  $script:albBusy = @{ Status = 503; Server = 'awselb/2.0'; Body = '<html><head><title>503 Service Temporarily Unavailable</title></head></html>' }

  # Development's certificate on December 3, 2026.
  $script:acmCertificate = [pscustomobject] @{
    Subject      = "CN=$($hosts.dev)"
    Issuer       = 'CN=Amazon RSA 2048 S20, O=Amazon, C=US'
    NotAfter     = [datetime] '2027-06-19T15:24:10Z'
    Sha256       = 'D3D239578C39796320A2A1E79A391EFC3DCE68FC9926C9EEC719A0A90F9A3A89'
    PolicyErrors = 'None'
    Error        = $null
  }
}

Describe 'verify/verify-env.ps1' {
  BeforeEach {
    $script:savedEnv = @{ PATH = $env:PATH; AWS_CONFIG_FILE = $env:AWS_CONFIG_FILE }
    $null = Set-TerraformOnlyPath (Join-Path $TestDrive 'bin')
    $env:AWS_CONFIG_FILE = Join-Path $TestDrive 'no-profiles'
    Set-Content $env:AWS_CONFIG_FILE ''
    $global:VeStub = New-Stub 'dev'

    Mock Get-TlsCertificate { $acmCertificate }

    function global:aws {
      $s = $global:VeStub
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
        'elbv2 describe-load-balancers' { @{ LoadBalancers = @(@{ LoadBalancerName = $call[3]; DNSName = $s.AlbDns }) } | ConvertTo-Json -Depth 5 }
        'elbv2 describe-target-groups' { @{ TargetGroups = @(@{ TargetGroupName = $call[3]; TargetGroupArn = "arn:aws:elasticloadbalancing:us-east-2:577881328002:targetgroup/$($call[3])/0123456789abcdef" }) } | ConvertTo-Json -Depth 5 }
        'elbv2 describe-target-health' { @{ TargetHealthDescriptions = @($s.Targets) } | ConvertTo-Json -Depth 5 }
        'rds describe-db-instances' {
          if (-not $s.Database) {
            $global:LASTEXITCODE = 254
            "aws: [ERROR]: An error occurred (DBInstanceNotFound) when calling the DescribeDBInstances operation: DBInstance $($call[3]) not found."
          } else { @{ DBInstances = @($s.Database) } | ConvertTo-Json -Depth 5 }
        }
        'bedrock get-model-invocation-logging-configuration' { $s.Logging }
        default { throw "verify-env.ps1 made an unexpected aws call: aws $args" }
      }
    }

    function global:Resolve-DnsName {
      [CmdletBinding()]
      param([string] $Name, [string] $Type, [switch] $DnsOnly, [switch] $NoHostsFile)
      $global:VeStub.DnsCalls.Add([pscustomobject] @{ Name = $Name; Type = $Type })
      $global:VeStub.Dns[$Type]
    }

    function global:Invoke-WebRequest {
      [CmdletBinding()]
      param([string] $Uri, [string] $Method, [switch] $SkipHttpErrorCheck, [int] $MaximumRedirection = 5, [switch] $NoProxy, [int] $TimeoutSec)
      $global:VeStub.WebCalls.Add([pscustomobject] @{ Uri = $Uri; Method = $Method; MaximumRedirection = $MaximumRedirection; NoProxy = [bool] $NoProxy })
      $answer = $global:VeStub.Web[([uri] $Uri).AbsolutePath]
      $headers = @{}
      if ($answer.Server) { $headers['Server'] = @($answer.Server) }
      [pscustomobject] @{ StatusCode = $answer.Status; Content = $answer.Body; Headers = $headers }
    }
  }

  AfterEach {
    foreach ($name in $savedEnv.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnv[$name]) }
    # Function:\ without global: is the form that removes them from inside a test.
    Remove-Item Function:\aws, Function:\Resolve-DnsName, Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
    Remove-Variable -Scope Global -Name VeStub -ErrorAction SilentlyContinue
  }

  Context 'today, before the full apply' {
    BeforeEach {
      # Both load balancers answer 503 themselves, with no tasks or database behind them.
      $global:VeStub.Web['/.well-known/oauth-authorization-server'] = $albBusy
      $global:VeStub.Web['/oauth/device_authorization'] = $albBusy
      $global:VeStub.Targets = @()
      $global:VeStub.Database = $null
      $global:VeStub.Dns.A = @($global:VeStub.Dns.A[0], $global:VeStub.Dns.A[1])
    }

    It 'passes DNS, the certificate, and Bedrock, fails the rest, and exits 1' {
      $r = Invoke-Check 'dev'
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match "PASS \[Step 4\] $([regex]::Escape($hosts.dev)) resolves only to private \(RFC 1918\) addresses: 10\.231\.230\.184"
      $r.Output | Should -Match 'PASS \[Step 4\] .* has no AAAA record'
      $r.Output | Should -Match 'PASS \[Req 1\.6\] .* is a CNAME to its load balancer'
      $r.Output | Should -Match 'PASS \[Step 5\] .* certificate Windows trusts.*d3d239578c39796320a2a1e79a391efc3dce68fc9926c9eec719a0a90f9a3a89'
      $r.Output | Should -Match 'PASS \[Step 5\] the certificate is ACM''s, issued by Amazon'
      $r.Output | Should -Match 'PASS \[Req 9\.12\] Bedrock model invocation logging is off in us-east-2'
      $r.Output | Should -Match 'FAIL \[Step 5\] GET /\.well-known/oauth-authorization-server .*: HTTP 503 from the load balancer, which has no healthy gateway task'
      $r.Output | Should -Match 'FAIL \[Step 6\] POST /oauth/device_authorization .*: HTTP 503 from the load balancer'
      $r.Output | Should -Match 'FAIL \[Req 13\.6\] at least 1 healthy gateway task behind the load balancer: no tasks are registered'
      $r.Output | Should -Match 'FAIL \[Req 13\.6\] the database claude-gateway-dev is Single-AZ: there''s no database named claude-gateway-dev'
      $r.Output | Should -Match 'FAIL 4 of 10 checks failed'
    }
  }

  Context 'once the environment is deployed' {
    It 'passes every check in Production, with two healthy tasks in different zones and a Multi-AZ database, and exits 0' {
      $global:VeStub = New-Stub 'prod'
      $r = Invoke-Check 'prod'
      $r.ExitCode | Should -Be 0 -Because $r.Output
      $r.Output | Should -Not -Match '(?m)^FAIL'
      $r.Output | Should -Match 'PASS \[Step 5\] GET /\.well-known/oauth-authorization-server returns issuer https://claude-gateway\.internal\.dot\.state\.oh\.us'
      $r.Output | Should -Match 'PASS \[Step 6\] POST /oauth/device_authorization returns a user_code and verification_uri'
      $r.Output | Should -Match 'PASS \[Req 3\.3\] at least 2 healthy gateway tasks'
      $r.Output | Should -Match 'PASS \[Req 3\.3\] the healthy tasks are in every Availability Zone: use2-az1: 10\.231\.230\.21; use2-az2: 10\.231\.231\.37'
      $r.Output | Should -Match 'PASS \[Req 1\.7\] the load balancer answers HTTPS in every Availability Zone: use2-az1: 10\.231\.230\.184; use2-az2: 10\.231\.231\.150'
      $r.Output | Should -Match 'PASS \[Req 4\.1\] the database claude-gateway-prod is Multi-AZ: available in us-east-2a, standby in us-east-2b'
      $r.Output | Should -Match 'PASS every check passed \(12\)'
    }

    It 'fails Production when its two tasks are in one zone and its database is Single-AZ' {
      $global:VeStub = New-Stub 'prod'
      $global:VeStub.Targets[1].Target.Id = '10.231.230.99'
      $global:VeStub.Database.MultiAZ = $false
      $r = Invoke-Check 'prod'
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'FAIL \[Req 3\.3\] the healthy tasks are in every Availability Zone: none in use2-az2'
      $r.Output | Should -Match 'FAIL \[Req 4\.1\] the database claude-gateway-prod is Multi-AZ'
    }

    It 'fails Production while its hostname resolves to a load balancer node in one zone only, checking each node at its own address' {
      $global:VeStub = New-Stub 'prod'
      $global:VeStub.Dns.A = @($global:VeStub.Dns.A[0], (New-DnsRecord $albs.prod 'A' '10.231.230.146'))
      $r = Invoke-Check 'prod'
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'FAIL \[Req 1\.7\] the load balancer answers HTTPS in every Availability Zone: none in use2-az2; use2-az1: 10\.231\.230\.146'
      Should -Invoke Get-TlsCertificate -Times 1 -Exactly -ParameterFilter { $HostName -eq $hosts.prod -and $Address -eq '10.231.230.146' }
    }

    It 'doesn''t check the load balancer''s zones in Development, whose one task is in one zone' {
      $r = Invoke-Check 'dev'
      $r.Output | Should -Not -Match 'Req 1\.7'
      Should -Invoke Get-TlsCertificate -Times 0 -Exactly -ParameterFilter { $Address }
    }

    It 'checks only the environment it''s given' {
      $null = Invoke-Check 'dev'
      ($global:VeStub.DnsCalls | ForEach-Object Name | Sort-Object -Unique) | Should -Be $hosts.dev
      ($global:VeStub.WebCalls | ForEach-Object Uri) | Should -Be "https://$($hosts.dev)/.well-known/oauth-authorization-server", "https://$($hosts.dev)/oauth/device_authorization"
      Should -Invoke Get-TlsCertificate -Times 1 -Exactly -ParameterFilter { $HostName -eq $hosts.dev }
      (Get-ArgValue (Get-AwsCall 'elbv2 describe-load-balancers')[0] '--names') | Should -Be 'claude-gateway-dev-alb'
      (Get-ArgValue (Get-AwsCall 'elbv2 describe-target-groups')[0] '--names') | Should -Be 'claude-gateway-dev-gateway'
      (Get-ArgValue (Get-AwsCall 'rds describe-db-instances')[0] '--db-instance-identifier') | Should -Be 'claude-gateway-dev'
    }

    It 'asks for discovery with GET and device authorization with POST, following no redirect and using no proxy' {
      $null = Invoke-Check 'dev'
      ($global:VeStub.WebCalls | ForEach-Object Method) | Should -Be 'Get', 'Post'
      $global:VeStub.WebCalls | ForEach-Object { $_.MaximumRedirection | Should -Be 0; $_.NoProxy | Should -BeTrue }
    }

    It 'fails the CNAME check when the hostname points at the other environment''s load balancer' {
      $global:VeStub.Dns.A[0].NameHost = $albs.prod
      $r = Invoke-Check 'dev'
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match "FAIL \[Req 1\.6\] .*: it points at $([regex]::Escape($albs.prod)), not $([regex]::Escape($albs.dev))"
    }

    It 'fails when Bedrock invocation logging is on' {
      $global:VeStub.Logging = '{"loggingConfig":{"s3Config":{"bucketName":"another-projects-bucket"},"textDataDeliveryEnabled":true}}'
      $r = Invoke-Check 'dev'
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'FAIL \[Req 9\.12\] .*another-projects-bucket'
    }
  }

  Context 'reading AWS' {
    It 'reads Bedrock logging in the environment''s bedrock.region, and everything else in aws.region' {
      $settings = Join-Path $TestDrive 'settings.yaml'
      (Get-Content -Raw (Join-Path $root 'config\settings.yaml')) -replace '(?m)^(\s+region:) us-east-2(\s+# US inference profiles)', '$1 us-west-2$2' |
        Set-Content $settings
      $null = Invoke-Check 'prod' @{ SettingsPath = $settings }
      (Get-ArgValue (Get-AwsCall 'bedrock get-model-invocation-logging-configuration')[0] '--region') | Should -Be 'us-west-2'
      (Get-ArgValue (Get-AwsCall 'elbv2 describe-load-balancers')[0] '--region') | Should -Be 'us-east-2'
    }

    It 'stops before any check when signed in to another account' {
      $global:VeStub.Account = '111111111111'
      $r = Invoke-Check 'dev'
      $r.ExitCode | Should -Be 1
      $r.Output | Should -Match 'FAIL signed in to account 111111111111, not 577881328002'
      $global:VeStub.DnsCalls | Should -HaveCount 0
      $global:VeStub.WebCalls | Should -HaveCount 0
    }

    It 'still runs every other check when the load balancer can''t be read' {
      $global:VeStub.AwsErrors['elbv2 describe-load-balancers'] = 'LoadBalancerNotFound'
      $r = Invoke-Check 'dev'
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match "FAIL \[Req 1\.6\] .*: it points at $([regex]::Escape($albs.dev)), but the load balancer claude-gateway-dev-alb couldn't be read.*LoadBalancerNotFound"
      $r.Output | Should -Match 'PASS \[Step 6\]'
      $r.Output | Should -Match 'PASS \[Req 9\.12\]'
    }

    It 'fails the task check with AWS''s reason when the target group can''t be read' {
      $global:VeStub.AwsErrors['elbv2 describe-target-groups'] = 'TargetGroupNotFound'
      $r = Invoke-Check 'dev'
      $r.Output | Should -Match 'FAIL \[Req 13\.6\] at least 1 healthy gateway task behind the load balancer: .*TargetGroupNotFound'
    }
  }

  It 'refuses an environment other than dev or prod' {
    { & $check -Environment 'staging' } | Should -Throw
  }
}
