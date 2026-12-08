# The environment check's logic (tasks 14 and 18): verification steps 4 to 6, the Bedrock
# invocation logging check, and the task and database checks. verify/verify-env.ps1 makes
# the AWS calls and passes the results in. The DNS, certificate, and HTTPS helpers here go
# to the network, from this machine, because that's what the steps check.
#
# Each Get-*Check function returns one or more checks (Item, Check, Passed, Detail) for
# Add-CheckResult in verify/Verify.psm1.

# New-Check, Test-PrivateAddress, and Test-InCidr, shared with the other verify/ scripts.
Import-Module (Join-Path $PSScriptRoot 'Verify.psm1')

# Verification step 4 and Requirement 1.6, from this machine's resolver: the hostname
# resolves only to RFC 1918 addresses (Requirement 1.2), has no AAAA record, and is a CNAME
# to its environment's load balancer, not an A record, because a load balancer's addresses
# change. It asks DNS itself, skipping the hosts file, so a local entry can't pass.
# $LoadBalancerProblem says why $LoadBalancerDnsName is unknown, when it is.
function Get-DnsCheck {
  param(
    [Parameter(Mandatory)] [string] $HostName,
    [string] $LoadBalancerDnsName,
    [string] $LoadBalancerProblem = "the load balancer's DNS name isn't known"
  )
  $answers = @{}
  $problems = @{}
  foreach ($type in 'A', 'AAAA') {
    try { $answers[$type] = @(Resolve-DnsName -Name $HostName -Type $type -DnsOnly -NoHostsFile -ErrorAction Stop) }
    catch { $problems[$type] = $_.Exception.Message }
  }
  $records = { param($type, $recordType) @($answers[$type] | Where-Object { $_ -and $_.Section -eq 'Answer' -and $_.Type -eq $recordType }) }

  $check = "$HostName resolves only to private (RFC 1918) addresses"
  if ($problems.A) { New-Check 'Step 4' $check $false $problems.A }
  else {
    $addresses = @(& $records 'A' 'A' | ForEach-Object IPAddress)
    $public = @($addresses | Where-Object { -not (Test-PrivateAddress $_) })
    if ($addresses.Count -eq 0) { New-Check 'Step 4' $check $false 'no A record' }
    elseif ($public.Count -gt 0) { New-Check 'Step 4' $check $false "not RFC 1918: $($public -join ', ')" }
    else { New-Check 'Step 4' $check $true ($addresses -join ', ') }
  }

  $check = "$HostName has no AAAA record"
  if ($problems.AAAA) { New-Check 'Step 4' $check $false $problems.AAAA }
  else {
    $v6 = @(& $records 'AAAA' 'AAAA' | ForEach-Object IPAddress)
    if ($v6.Count -gt 0) { New-Check 'Step 4' $check $false "AAAA: $($v6 -join ', '). Claude Code's private-address check fails on it, and the gateway is IPv4 only" }
    else { New-Check 'Step 4' $check $true }
  }

  $check = "$HostName is a CNAME to its load balancer"
  if ($problems.A) { New-Check 'Req 1.6' $check $false $problems.A }
  else {
    $cname = @(& $records 'A' 'CNAME' | Where-Object { $_.Name -eq $HostName }) | Select-Object -First 1
    $target = if ($cname) { "$($cname.NameHost)".TrimEnd('.') }
    if (-not $cname) {
      New-Check 'Req 1.6' $check $false ("not a CNAME: $HostName has its own A records, which break when the load balancer's " +
        'addresses change. Replace them with a CNAME to the load balancer (docs/handoff-dns.md)')
    } elseif (-not $LoadBalancerDnsName) {
      New-Check 'Req 1.6' $check $false "it points at $target, but $LoadBalancerProblem"
    } elseif ($target -ne $LoadBalancerDnsName.TrimEnd('.')) {
      New-Check 'Req 1.6' $check $false "it points at $target, not $LoadBalancerDnsName"
    } else {
      New-Check 'Req 1.6' $check $true $target
    }
  }
}

# The IPv4 addresses $HostName resolves to, from DNS itself, skipping the hosts file: one
# per load balancer node in service. Throws with DNS's message when there's no answer.
function Get-HostAddress([Parameter(Mandatory)] [string] $HostName) {
  @(Resolve-DnsName -Name $HostName -Type A -DnsOnly -NoHostsFile -ErrorAction Stop |
      Where-Object { $_.Section -eq 'Answer' -and $_.Type -eq 'A' } | ForEach-Object IPAddress | Sort-Object -Unique)
}

# Connects to $HostName on $Port and reads the certificate it presents, and what Windows
# makes of it: PolicyErrors is None when Windows trusts the chain and the certificate names
# the host. It doesn't use a proxy, as Claude Code doesn't once the host is in NO_PROXY.
# -Address connects to that address instead, such as one load balancer node, and still
# checks the certificate against $HostName. Error says why there's no certificate.
function Get-TlsCertificate([Parameter(Mandatory)] [string] $HostName, [string] $Address, [int] $Port = 443, [int] $TimeoutSeconds = 10) {
  $client = [Net.Sockets.TcpClient]::new()
  $ssl = $null
  try {
    if (-not $client.ConnectAsync($(if ($Address) { $Address } else { $HostName }), $Port).Wait([TimeSpan]::FromSeconds($TimeoutSeconds))) {
      throw "no answer on port $Port in $TimeoutSeconds s"
    }
    $client.ReceiveTimeout = $TimeoutSeconds * 1000
    $client.SendTimeout = $TimeoutSeconds * 1000
    # The callback records Windows' verdict and accepts the certificate, so its details can
    # be read even when it isn't trusted.
    $state = @{ Errors = $null }
    $callback = { param($sender, $certificate, $chain, $errors) $state.Errors = $errors; $true }.GetNewClosure()
    $ssl = [Net.Security.SslStream]::new($client.GetStream(), $false, $callback)
    $ssl.AuthenticateAsClient($HostName)
    $certificate = [Security.Cryptography.X509Certificates.X509Certificate2]::new($ssl.RemoteCertificate)
    [pscustomobject] @{
      Subject      = $certificate.Subject
      Issuer       = $certificate.Issuer
      NotAfter     = $certificate.NotAfter
      Sha256       = $certificate.GetCertHashString('SHA256')
      PolicyErrors = "$($state.Errors)"
      Error        = $null
    }
  } catch {
    $e = $_.Exception
    while ($e.InnerException) { $e = $e.InnerException }
    [pscustomobject] @{ Subject = $null; Issuer = $null; NotAfter = $null; Sha256 = $null; PolicyErrors = $null; Error = $e.Message }
  } finally {
    if ($ssl) { $ssl.Dispose() }
    $client.Dispose()
  }
}

# Verification step 5's certificate, from Get-TlsCertificate: Windows trusts it for the
# hostname, and it's ACM's, issued by Amazon. A certificate Netskope re-signed is trusted on
# state machines too, but developers would pin Netskope's certificate, and sign-in can fail
# (design: Developers). The detail gives the SHA-256 fingerprint as Claude Code's /login
# prompt shows it, in lowercase, for docs/developer-setup.md.
function Get-CertificateCheck([Parameter(Mandatory)] [object] $Certificate, [Parameter(Mandatory)] [string] $HostName) {
  $trusted = "$HostName presents a certificate Windows trusts for that name"
  if ($Certificate.Error) {
    New-Check 'Step 5' $trusted $false "couldn't read its certificate: $($Certificate.Error)"
    return
  }
  $about = "SHA-256 fingerprint $($Certificate.Sha256.ToLowerInvariant()), expires $($Certificate.NotAfter.ToString('yyyy-MM-dd'))"
  $errors = "$($Certificate.PolicyErrors)"
  if ($errors -eq 'None') {
    New-Check 'Step 5' $trusted $true $about
  } else {
    $why = @(
      if ($errors -match 'RemoteCertificateNameMismatch') { "the certificate ($($Certificate.Subject)) doesn't name $HostName" }
      if ($errors -match 'RemoteCertificateChainErrors') { "Windows doesn't trust its issuer, $($Certificate.Issuer)" }
      if ($errors -match 'RemoteCertificateNotAvailable') { 'the server sent no certificate' }
    )
    New-Check 'Step 5' $trusted $false "$($why -join '; '). $about"
  }

  $organization = [regex]::Match("$($Certificate.Issuer)", '(?:^|,\s*)O=(?<o>"[^"]*"|[^,]*)').Groups['o'].Value.Trim('"', ' ')
  $acm = 'the certificate is ACM''s, issued by Amazon'
  if ($organization -eq 'Amazon') {
    New-Check 'Step 5' $acm $true $Certificate.Issuer
  } else {
    New-Check 'Step 5' $acm $false ("issued by $($Certificate.Issuer). Something on the way re-signed it. If it's Netskope's " +
      '(ca.stateofohio.goskope.com), ask the Netskope administrators for a do-not-decrypt exception for both gateway hostnames')
  }
}

# Sends one HTTPS request and returns StatusCode, Content, Server, and Location, or Error
# when there's no response. It never follows a redirect, so a redirect is seen, and it
# doesn't use a proxy, as Claude Code doesn't once the host is in NO_PROXY.
# -SkipCertificateCheck is only for a request to a load balancer node's address, whose
# certificate names the hostname, and whose answer doesn't matter, such as the marker
# search's control request.
function Invoke-GatewayRequest {
  param(
    [Parameter(Mandatory)] [string] $Uri,
    [Parameter(Mandatory)] [ValidateSet('Get', 'Post')] [string] $Method,
    [int] $TimeoutSeconds = 15,
    [switch] $SkipCertificateCheck
  )
  $failure = $null
  $response = $null
  # Passed only when set, so the environment check's calls are unchanged.
  $extra = @{}
  if ($SkipCertificateCheck) { $extra.SkipCertificateCheck = $true }
  try {
    # -ErrorAction Stop turns a redirect into an InvalidOperationException in PowerShell
    # 7.6, so the error is collected instead, and the response is still returned.
    $response = Invoke-WebRequest -Uri $Uri -Method $Method -SkipHttpErrorCheck -MaximumRedirection 0 -NoProxy -TimeoutSec $TimeoutSeconds `
      -ErrorAction SilentlyContinue -ErrorVariable failure @extra
  } catch {
    $failure = @($_)
  }
  if (-not $response) {
    $e = if ($failure) { @($failure)[0].Exception } else { [Exception]::new('no response') }
    while ($e.InnerException) { $e = $e.InnerException }
    return [pscustomobject] @{ StatusCode = $null; Content = $null; Server = $null; Location = $null; Error = $e.Message }
  }
  $header = { param($name) if ($response.Headers.ContainsKey($name)) { @($response.Headers[$name])[0] } }
  $content = if ($response.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($response.Content) } else { "$($response.Content)" }
  [pscustomobject] @{ StatusCode = [int] $response.StatusCode; Content = $content; Server = (& $header 'Server'); Location = (& $header 'Location'); Error = $null }
}

# Why a response from Invoke-GatewayRequest isn't a 200 with JSON, or nothing when it is.
# The JSON is returned in [ref] $Json.
function Get-ResponseProblem([object] $Response, [ref] $Json, [string] $RedirectNote) {
  if ($Response.Error) { return "no response: $($Response.Error)" }
  $status = $Response.StatusCode
  if ($status -ge 300 -and $status -lt 400) { return "redirected (HTTP $status) to $($Response.Location)$RedirectNote" }
  if ($status -eq 503 -and "$($Response.Server)" -like 'awselb*') {
    return 'HTTP 503 from the load balancer, which has no healthy gateway task behind it'
  }
  $excerpt = ("$($Response.Content)" -replace '\s+', ' ').Trim()
  if ($excerpt.Length -gt 200) { $excerpt = $excerpt.Substring(0, 200) + '...' }
  if ($status -ne 200) { return "HTTP $status from $(if ($Response.Server) { $Response.Server } else { 'the server' }): $excerpt" }
  try { $Json.Value = $Response.Content | ConvertFrom-Json -ErrorAction Stop }
  catch { return "the response is not JSON: $excerpt" }
  if ($null -eq $Json.Value) { return 'the response is empty' }
  $null
}

# Verification step 5's discovery document: issuer is exactly the environment's Public URL
# (Requirements 2.5 and 11.2), which also shows the gateway booted, because it serves
# nothing until its boot checks pass.
function Get-DiscoveryCheck([Parameter(Mandatory)] [object] $Response, [Parameter(Mandatory)] [string] $PublicUrl) {
  $check = "GET /.well-known/oauth-authorization-server returns issuer $PublicUrl"
  $json = $null
  $problem = Get-ResponseProblem -Response $Response -Json ([ref] $json)
  if ($problem) { return New-Check 'Step 5' $check $false $problem }
  $issuer = $json.issuer
  if ($issuer -ceq $PublicUrl) { New-Check 'Step 5' $check $true "issuer $issuer" }
  else { New-Check 'Step 5' $check $false "issuer is '$issuer', not '$PublicUrl'" }
}

# Verification step 6: a device authorization succeeds, which shows the database is
# reachable and writable (Requirement 11.3). The device code is never printed.
function Get-DeviceAuthorizationCheck([Parameter(Mandatory)] [object] $Response) {
  $check = 'POST /oauth/device_authorization returns a user_code and verification_uri'
  $json = $null
  $problem = Get-ResponseProblem -Response $Response -Json ([ref] $json) -RedirectNote '. Claude Code doesn''t follow redirects on this request (Requirement 2.4)'
  if ($problem) { return New-Check 'Step 6' $check $false $problem }
  $missing = @('user_code', 'verification_uri' | Where-Object { -not $json.$_ })
  if ($missing.Count -gt 0) { New-Check 'Step 6' $check $false "the response has no $($missing -join ' or ')" }
  else { New-Check 'Step 6' $check $true "verification_uri $($json.verification_uri)" }
}

# Requirement 9.12: Bedrock model invocation logging is off in the fallback's region, from
# aws bedrock get-model-invocation-logging-configuration, which prints nothing when it's
# off. Logging would store developers' prompts and responses. $Problem says why the setting
# couldn't be read.
function Get-InvocationLoggingCheck([object] $Configuration, [Parameter(Mandatory)] [string] $Region, [string] $Problem) {
  $check = "Bedrock model invocation logging is off in $Region"
  if ($Problem) { return New-Check 'Req 9.12' $check $false $Problem }
  $logging = if ($Configuration) { $Configuration.loggingConfig }
  if (-not $logging) { return New-Check 'Req 9.12' $check $true 'no configuration' }
  $where = @(
    if ($logging.cloudWatchConfig.logGroupName) { "CloudWatch Logs group $($logging.cloudWatchConfig.logGroupName)" }
    if ($logging.s3Config.bucketName) { "S3 bucket $($logging.s3Config.bucketName)" }
  )
  New-Check 'Req 9.12' $check $false ("it's on, so it stores prompts and responses$(if ($where) { " in $($where -join ' and ')" }). " +
    'Ask whoever turned it on, because it covers the whole account')
}

# The load balancer's gateway tasks, from aws elbv2 describe-target-health: at least
# $MinTasks healthy, and, when the minimum is two or more, healthy tasks in every
# Availability Zone (Requirement 3.3), each found from its address in the zone's app subnet.
# $Problem says why the targets couldn't be read.
function Get-TargetHealthCheck {
  param(
    [AllowEmptyCollection()] [object[]] $TargetHealth,
    [Parameter(Mandatory)] [object[]] $AvailabilityZone,
    [Parameter(Mandatory)] [int] $MinTasks,
    [string] $Problem
  )
  $targets = @($TargetHealth | Where-Object { $_ })
  $healthy = @($targets | Where-Object { $_.TargetHealth.State -eq 'healthy' } | ForEach-Object { $_.Target.Id })
  $item = if ($MinTasks -ge 2) { 'Req 3.3' } else { 'Req 13.6' }
  $check = "at least $MinTasks healthy gateway task$(if ($MinTasks -ne 1) { 's' }) behind the load balancer"
  if ($Problem) { return New-Check $item $check $false $Problem }
  if ($targets.Count -eq 0) { New-Check $item $check $false 'no tasks are registered with the target group' }
  elseif ($healthy.Count -lt $MinTasks) {
    New-Check $item $check $false "$($healthy.Count) healthy: $(($targets | ForEach-Object { "$($_.Target.Id) $($_.TargetHealth.State)" }) -join ', ')"
  } else { New-Check $item $check $true ($healthy -join ', ') }

  if ($MinTasks -lt 2) { return }
  $byZone = @(foreach ($zone in $AvailabilityZone) {
      [pscustomobject] @{ Id = $zone.id; Tasks = @($healthy | Where-Object { Test-InCidr $_ $zone.subnets.app }) }
    })
  $empty = @($byZone | Where-Object { $_.Tasks.Count -eq 0 } | ForEach-Object Id)
  $detail = ($byZone | Where-Object { $_.Tasks.Count -gt 0 } | ForEach-Object { "$($_.Id): $($_.Tasks -join ', ')" }) -join '; '
  if ($empty.Count -gt 0) { New-Check 'Req 3.3' 'the healthy tasks are in every Availability Zone' $false "none in $($empty -join ', ')$(if ($detail) { "; $detail" })" }
  else { New-Check 'Req 3.3' 'the healthy tasks are in every Availability Zone' $true $detail }
}

# Requirement 1.7: the load balancer answers HTTPS in every Availability Zone. Each node is
# an address the hostname resolves to (Ip) and what Get-TlsCertificate read from it
# (Certificate); a node counts for the zone whose load balancer subnet holds its address.
function Get-LoadBalancerZoneCheck {
  param(
    [AllowEmptyCollection()] [object[]] $Node,
    [Parameter(Mandatory)] [object[]] $AvailabilityZone
  )
  $nodes = @($Node | Where-Object { $_ })
  $answering = @($nodes | Where-Object { -not $_.Certificate.Error -and "$($_.Certificate.PolicyErrors)" -eq 'None' })
  $byZone = @(foreach ($zone in $AvailabilityZone) {
      [pscustomobject] @{ Id = $zone.id; Nodes = @($answering | Where-Object { Test-InCidr $_.Ip $zone.subnets.alb } | ForEach-Object Ip) }
    })
  $empty = @($byZone | Where-Object { $_.Nodes.Count -eq 0 } | ForEach-Object Id)
  $why = @(foreach ($n in @($nodes | Where-Object { $_ -notin $answering })) {
      if ($n.Certificate.Error) { "$($n.Ip) didn't answer: $($n.Certificate.Error)" }
      else { "$($n.Ip) answered with a certificate Windows doesn't accept for the hostname: $($n.Certificate.PolicyErrors)" }
    })
  $detail = @(@($byZone | Where-Object { $_.Nodes.Count -gt 0 } | ForEach-Object { "$($_.Id): $($_.Nodes -join ', ')" }) + $why) -join '; '
  $check = 'the load balancer answers HTTPS in every Availability Zone'
  if ($empty.Count -gt 0) { New-Check 'Req 1.7' $check $false "none in $($empty -join ', ')$(if ($detail) { "; $detail" })" }
  else { New-Check 'Req 1.7' $check $true $detail }
}

# The database, from aws rds describe-db-instances: Multi-AZ or not, as the settings say
# (Requirement 4.1 for Production). $Instance is $null when there's no such database, and
# $Problem says why it couldn't be read.
function Get-DatabaseCheck([object] $Instance, [Parameter(Mandatory)] [string] $Identifier, [Parameter(Mandatory)] [bool] $MultiAz, [string] $Problem) {
  $item = if ($MultiAz) { 'Req 4.1' } else { 'Req 13.6' }
  $check = "the database $Identifier is $(if ($MultiAz) { 'Multi-AZ' } else { 'Single-AZ' })"
  if ($Problem) { return New-Check $item $check $false $Problem }
  if (-not $Instance) { return New-Check $item $check $false "there's no database named $Identifier" }
  $detail = "$($Instance.DBInstanceStatus) in $($Instance.AvailabilityZone)$(if ($Instance.SecondaryAvailabilityZone) { ", standby in $($Instance.SecondaryAvailabilityZone)" })"
  New-Check $item $check ([bool] $Instance.MultiAZ -eq $MultiAz) $detail
}

Export-ModuleMember -Function Get-DnsCheck, Get-HostAddress, Get-TlsCertificate, Get-CertificateCheck, Invoke-GatewayRequest, Get-DiscoveryCheck,
  Get-DeviceAuthorizationCheck, Get-InvocationLoggingCheck, Get-TargetHealthCheck, Get-LoadBalancerZoneCheck, Get-DatabaseCheck
