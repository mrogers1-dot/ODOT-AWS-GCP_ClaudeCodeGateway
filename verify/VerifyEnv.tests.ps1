# Tests for verify/VerifyEnv.psm1 (tasks 14 and 18): the environment check's logic. DNS is
# replaced by a stub, a global function, because the module looks up Resolve-DnsName from
# its own scope. The certificate and HTTPS helpers run for real against servers these tests
# start on this machine's loopback address, so no packet leaves the machine.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot 'VerifyEnv.psm1') -Force

  $script:devHost = 'claude-gateway-dev.internal.dot.state.oh.us'
  $script:devAlb = 'internal-claude-gateway-dev-alb-1225553812.us-east-2.elb.amazonaws.com'
  $script:prodAlb = 'internal-claude-gateway-prod-alb-1026447074.us-east-2.elb.amazonaws.com'
  $script:publicUrl = "https://$devHost"

  # A DNS record as Resolve-DnsName returns it.
  function New-DnsRecord([string] $Name, [string] $Type, [string] $Value, [string] $Section = 'Answer') {
    [pscustomobject] @{
      Name      = $Name
      Type      = $Type
      Section   = $Section
      IPAddress = if ($Type -in 'A', 'AAAA') { $Value }
      NameHost  = if ($Type -eq 'CNAME') { $Value }
    }
  }

  # What the state resolvers returned for Development's hostname on December 3, 2026.
  function Get-DevAnswer {
    @{
      A    = @((New-DnsRecord $devHost 'CNAME' $devAlb), (New-DnsRecord $devAlb 'A' '10.231.230.184'))
      AAAA = @((New-DnsRecord $devHost 'CNAME' $devAlb), (New-DnsRecord 'us-east-2.elb.amazonaws.com' 'SOA' $null 'Authority'))
    }
  }

  # A self-signed certificate with its private key, which a TLS server can use.
  function New-TestCertificate([string] $Subject) {
    $key = [Security.Cryptography.RSA]::Create(2048)
    $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new($Subject, $key, 'SHA256', [Security.Cryptography.RSASignaturePadding]::Pkcs1)
    $temporary = $request.CreateSelfSigned([DateTimeOffset]::Now.AddDays(-1), [DateTimeOffset]::Now.AddDays(1))
    [Security.Cryptography.X509Certificates.X509Certificate2]::new($temporary.Export('Pfx'))
  }

  # A response as Invoke-GatewayRequest returns it.
  function New-Response([int] $Status, [string] $Content, [string] $Server = 'gateway', [string] $Location) {
    [pscustomobject] @{ StatusCode = $Status; Content = $Content; Server = $Server; Location = $Location; Error = $null }
  }
}

Describe 'Get-DnsCheck' {
  BeforeEach {
    $global:VeDns = @{ Answers = Get-DevAnswer; Calls = [Collections.Generic.List[object]]::new() }
    function global:Resolve-DnsName {
      [CmdletBinding()]
      param([string] $Name, [string] $Type, [switch] $DnsOnly, [switch] $NoHostsFile)
      $global:VeDns.Calls.Add([pscustomobject] @{ Name = $Name; Type = $Type; DnsOnly = [bool] $DnsOnly; NoHostsFile = [bool] $NoHostsFile })
      $answer = $global:VeDns.Answers[$Type]
      if ($answer -is [string]) { throw $answer }
      $answer
    }
  }

  AfterEach {
    Remove-Item Function:\Resolve-DnsName -ErrorAction SilentlyContinue
    Remove-Variable -Scope Global -Name VeDns -ErrorAction SilentlyContinue
  }

  It 'passes the answers the state resolvers gave on December 3, 2026' {
    $checks = @(Get-DnsCheck -HostName $devHost -LoadBalancerDnsName $devAlb)
    $checks | ForEach-Object { $_.Passed | Should -BeTrue -Because "$($_.Check): $($_.Detail)" }
    # An array's .Item is its indexer, so each check's Item is read one by one.
    ($checks | ForEach-Object Item) | Should -Be 'Step 4', 'Step 4', 'Req 1.6'
    $checks[0].Detail | Should -Be '10.231.230.184'
  }

  It 'asks DNS itself, skipping the hosts file, for A and AAAA records' {
    $null = Get-DnsCheck -HostName $devHost -LoadBalancerDnsName $devAlb
    $global:VeDns.Calls.Type | Should -Be 'A', 'AAAA'
    $global:VeDns.Calls | ForEach-Object { $_.Name | Should -Be $devHost; $_.DnsOnly | Should -BeTrue; $_.NoHostsFile | Should -BeTrue }
  }

  It 'fails any address that isn''t RFC 1918, naming it' {
    $global:VeDns.Answers.A += New-DnsRecord $devAlb 'A' '3.16.115.162'
    $global:VeDns.Answers.A += New-DnsRecord $devAlb 'A' '100.64.0.9'
    $check = (Get-DnsCheck -HostName $devHost -LoadBalancerDnsName $devAlb)[0]
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Match '3\.16\.115\.162.*100\.64\.0\.9'
    $check.Detail | Should -Not -Match '10\.231\.230\.184'
  }

  It 'fails a name with no address' {
    $global:VeDns.Answers.A = @(New-DnsRecord $devHost 'CNAME' $devAlb)
    $check = (Get-DnsCheck -HostName $devHost -LoadBalancerDnsName $devAlb)[0]
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Match 'no A record'
  }

  It 'fails an AAAA record, because Claude Code''s private-address check fails on it' {
    $global:VeDns.Answers.AAAA += New-DnsRecord $devAlb 'AAAA' 'fd00:ec2::23'
    $check = (Get-DnsCheck -HostName $devHost -LoadBalancerDnsName $devAlb)[1]
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Match 'fd00:ec2::23'
  }

  It 'fails a CNAME to the other environment''s load balancer' {
    $check = (Get-DnsCheck -HostName $devHost -LoadBalancerDnsName $prodAlb)[2]
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Match ([regex]::Escape($devAlb))
    $check.Detail | Should -Match ([regex]::Escape($prodAlb))
  }

  It 'fails an A record in place of the CNAME, because the load balancer''s addresses change' {
    $global:VeDns.Answers.A = @(New-DnsRecord $devHost 'A' '10.231.230.184')
    $global:VeDns.Answers.AAAA = @()
    $checks = @(Get-DnsCheck -HostName $devHost -LoadBalancerDnsName $devAlb)
    $checks[0].Passed | Should -BeTrue
    $checks[2].Passed | Should -BeFalse
    $checks[2].Detail | Should -Match 'not a CNAME'
  }

  It 'can''t check the CNAME while the load balancer isn''t known' {
    $check = (Get-DnsCheck -HostName $devHost -LoadBalancerDnsName $null)[2]
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Match ([regex]::Escape($devAlb))
    $check.Detail | Should -Match 'load balancer'
  }

  It 'fails every check, with DNS''s message, for a name that doesn''t resolve' {
    $global:VeDns.Answers.A = "$devHost : DNS name does not exist."
    $global:VeDns.Answers.AAAA = "$devHost : DNS name does not exist."
    $checks = @(Get-DnsCheck -HostName $devHost -LoadBalancerDnsName $devAlb)
    $checks | Should -HaveCount 3
    $checks | ForEach-Object { $_.Passed | Should -BeFalse; $_.Detail | Should -Match 'DNS name does not exist' }
  }
}

Describe 'Get-TlsCertificate' {
  BeforeAll {
    $script:certificate = New-TestCertificate 'CN=localhost, O=Verify Test'
    $script:tlsListener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $tlsListener.Start()
    $script:tlsPort = $tlsListener.LocalEndpoint.Port
    $script:tlsJob = Start-ThreadJob -ArgumentList $tlsListener, $certificate {
      param($listener, $certificate)
      try {
        while ($true) {
          $client = $listener.AcceptTcpClient()
          try {
            $ssl = [Net.Security.SslStream]::new($client.GetStream(), $false)
            $ssl.AuthenticateAsServer($certificate)
            $ssl.Dispose()
          } catch { }
          $client.Close()
        }
      } catch { }
    }
  }

  AfterAll {
    $tlsListener.Stop()
    $tlsJob | Wait-Job -Timeout 10 | Remove-Job -Force
  }

  It 'reads the server''s certificate, and that Windows doesn''t trust a self-signed one' {
    $c = Get-TlsCertificate -HostName 'localhost' -Port $tlsPort
    $c.Error | Should -BeNullOrEmpty
    $c.Subject | Should -Be 'CN=localhost, O=Verify Test'
    $c.Issuer | Should -Be 'CN=localhost, O=Verify Test'
    $c.Sha256 | Should -Be $certificate.GetCertHashString('SHA256')
    $c.NotAfter | Should -Be $certificate.NotAfter
    $c.PolicyErrors | Should -Be 'RemoteCertificateChainErrors'
  }

  It 'reports a name mismatch when the certificate doesn''t name the host' {
    (Get-TlsCertificate -HostName '127.0.0.1' -Port $tlsPort).PolicyErrors | Should -Match 'RemoteCertificateNameMismatch'
  }
  It 'connects to -Address, one load balancer node, and checks the certificate against the hostname' {
    $c = Get-TlsCertificate -HostName 'localhost' -Address '127.0.0.1' -Port $tlsPort
    $c.Error | Should -BeNullOrEmpty
    $c.PolicyErrors | Should -Be 'RemoteCertificateChainErrors'
  }

  It 'reports why it couldn''t connect' {
    $c = Get-TlsCertificate -HostName '127.0.0.1' -Port 1
    $c.Error | Should -Match 'refused'
    $c.Sha256 | Should -BeNullOrEmpty
  }
}

Describe 'Get-CertificateCheck' {
  BeforeAll {
    # Development's certificate on December 3, 2026.
    $script:acm = [pscustomobject] @{
      Subject      = "CN=$devHost"
      Issuer       = 'CN=Amazon RSA 2048 S20, O=Amazon, C=US'
      NotAfter     = [datetime] '2027-06-19T15:24:10Z'
      Sha256       = 'D3D239578C39796320A2A1E79A391EFC3DCE68FC9926C9EEC719A0A90F9A3A89'
      PolicyErrors = 'None'
      Error        = $null
    }
  }

  It 'passes a trusted ACM certificate, and gives its fingerprint as Claude Code''s prompt shows it' {
    $checks = @(Get-CertificateCheck -Certificate $acm -HostName $devHost)
    $checks | Should -HaveCount 2
    $checks | ForEach-Object { $_.Passed | Should -BeTrue; $_.Item | Should -Be 'Step 5' }
    $checks[0].Detail | Should -Match 'd3d239578c39796320a2a1e79a391efc3dce68fc9926c9eec719a0a90f9a3a89'
    $checks[0].Detail | Should -Match '2027-06-19'
  }

  It 'fails a certificate Windows doesn''t trust' {
    $c = $acm.PSObject.Copy()
    $c.PolicyErrors = 'RemoteCertificateChainErrors'
    $check = (Get-CertificateCheck -Certificate $c -HostName $devHost)[0]
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Match 'doesn''t trust'
  }

  It 'fails a certificate that doesn''t name the hostname' {
    $c = $acm.PSObject.Copy()
    $c.PolicyErrors = 'RemoteCertificateNameMismatch'
    $check = (Get-CertificateCheck -Certificate $c -HostName $devHost)[0]
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Match ([regex]::Escape($devHost))
  }

  It 'fails a certificate Netskope re-signed, though Windows trusts it, and says what to ask for' {
    $c = $acm.PSObject.Copy()
    $c.Issuer = 'CN=ca.stateofohio.goskope.com, O=State of Ohio'
    $checks = @(Get-CertificateCheck -Certificate $c -HostName $devHost)
    $checks[0].Passed | Should -BeTrue
    $checks[1].Passed | Should -BeFalse
    $checks[1].Detail | Should -Match 'goskope'
    $checks[1].Detail | Should -Match 'do-not-decrypt'
  }

  It 'doesn''t count Amazon in another field of the issuer' {
    $c = $acm.PSObject.Copy()
    $c.Issuer = 'CN=Amazon RSA 2048 S20, O=Not Amazon, C=US'
    (Get-CertificateCheck -Certificate $c -HostName $devHost)[1].Passed | Should -BeFalse
  }

  It 'fails once, with the reason, when there''s no certificate to check' {
    $checks = @(Get-CertificateCheck -Certificate ([pscustomobject] @{ Error = 'No connection could be made' }) -HostName $devHost)
    $checks | Should -HaveCount 1
    $checks[0].Passed | Should -BeFalse
    $checks[0].Detail | Should -Match 'No connection could be made'
  }
}

Describe 'Invoke-GatewayRequest' {
  BeforeAll {
    # Answers by path: /json echoes the request's method as JSON, /redirect sends a 302.
    $script:httpListener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $httpListener.Start()
    $script:httpPort = $httpListener.LocalEndpoint.Port
    $script:httpJob = Start-ThreadJob -ArgumentList $httpListener {
      param($listener)
      try {
        while ($true) {
          $client = $listener.AcceptTcpClient()
          $stream = $client.GetStream()
          $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::ASCII)
          $method, $path = ($reader.ReadLine()) -split ' '
          while ($reader.ReadLine()) { }
          $response = if ($path -eq '/redirect') {
            "HTTP/1.1 302 Found`r`nLocation: https://elsewhere.example/oauth/device_authorization`r`nContent-Length: 0`r`nConnection: close`r`n`r`n"
          } else {
            $body = "{`"method`":`"$method`"}"
            "HTTP/1.1 200 OK`r`nContent-Type: application/json`r`nServer: loopback-test`r`nContent-Length: $($body.Length)`r`nConnection: close`r`n`r`n$body"
          }
          $bytes = [Text.Encoding]::ASCII.GetBytes($response)
          $stream.Write($bytes, 0, $bytes.Length)
          $client.Close()
        }
      } catch { }
    }
  }

  AfterAll {
    $httpListener.Stop()
    $httpJob | Wait-Job -Timeout 10 | Remove-Job -Force
  }

  It 'returns the status, body, and server, with the method it was given' {
    $r = Invoke-GatewayRequest -Uri "http://127.0.0.1:$httpPort/json" -Method Post
    $r.Error | Should -BeNullOrEmpty
    $r.StatusCode | Should -Be 200
    ($r.Content | ConvertFrom-Json).method | Should -Be 'POST'
    $r.Server | Should -Be 'loopback-test'
  }

  It 'returns a redirect without following it' {
    $r = Invoke-GatewayRequest -Uri "http://127.0.0.1:$httpPort/redirect" -Method Post
    $r.StatusCode | Should -Be 302
    $r.Location | Should -Be 'https://elsewhere.example/oauth/device_authorization'
    $r.Error | Should -BeNullOrEmpty
  }

  It 'reports why there was no response' {
    $r = Invoke-GatewayRequest -Uri 'http://127.0.0.1:1/' -Method Get
    $r.StatusCode | Should -BeNullOrEmpty
    $r.Error | Should -Match 'refused'
  }

  Context 'over HTTPS, with a certificate Windows doesn''t trust for the address' {
    BeforeAll {
      # Answers every request with its path, over TLS with a self-signed certificate.
      $script:httpsCertificate = New-TestCertificate 'CN=localhost, O=Verify Test'
      $script:httpsListener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
      $httpsListener.Start()
      $script:httpsPort = $httpsListener.LocalEndpoint.Port
      $script:httpsJob = Start-ThreadJob -ArgumentList $httpsListener, $httpsCertificate {
        param($listener, $certificate)
        try {
          while ($true) {
            $client = $listener.AcceptTcpClient()
            try {
              $ssl = [Net.Security.SslStream]::new($client.GetStream(), $false)
              $ssl.AuthenticateAsServer($certificate)
              $reader = [IO.StreamReader]::new($ssl, [Text.Encoding]::ASCII)
              $null, $path, $null = ($reader.ReadLine()) -split ' '
              while ($reader.ReadLine()) { }
              $response = "HTTP/1.1 404 Not Found`r`nServer: loopback-tls`r`nContent-Length: $($path.Length)`r`nConnection: close`r`n`r`n$path"
              $bytes = [Text.Encoding]::ASCII.GetBytes($response)
              $ssl.Write($bytes, 0, $bytes.Length)
              $ssl.Dispose()
            } catch { }
            $client.Close()
          }
        } catch { }
      }
    }
    AfterAll {
      $httpsListener.Stop()
      $httpsJob | Wait-Job -Timeout 10 | Remove-Job -Force
    }

    It 'refuses the certificate by default' {
      $r = Invoke-GatewayRequest -Uri "https://127.0.0.1:$httpsPort/x" -Method Get
      $r.StatusCode | Should -BeNullOrEmpty
      $r.Error | Should -Not -BeNullOrEmpty
    }

    It 'accepts it with -SkipCertificateCheck, for a request whose answer doesn''t matter' {
      $r = Invoke-GatewayRequest -Uri "https://127.0.0.1:$httpsPort/find-marker-control-x" -Method Get -SkipCertificateCheck
      $r.Error | Should -BeNullOrEmpty
      $r.StatusCode | Should -Be 404
      $r.Content | Should -Be '/find-marker-control-x'
    }
  }
}

Describe 'Get-DiscoveryCheck' {
  It 'passes when issuer is the Public URL' {
    $check = Get-DiscoveryCheck -Response (New-Response 200 "{`"issuer`":`"$publicUrl`",`"token_endpoint`":`"$publicUrl/oauth/token`"}") -PublicUrl $publicUrl
    $check.Passed | Should -BeTrue
    $check.Item | Should -Be 'Step 5'
    $check.Detail | Should -Match ([regex]::Escape($publicUrl))
  }

  It 'fails any other issuer, even one with a trailing slash' {
    $check = Get-DiscoveryCheck -Response (New-Response 200 "{`"issuer`":`"$publicUrl/`"}") -PublicUrl $publicUrl
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Match ([regex]::Escape("'$publicUrl/'"))
  }

  It 'says the load balancer has no healthy task when it answers 503 itself' {
    $check = Get-DiscoveryCheck -Response (New-Response 503 '<html>503 Service Temporarily Unavailable</html>' 'awselb/2.0') -PublicUrl $publicUrl
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Match 'HTTP 503 from the load balancer.*no healthy gateway task'
  }

  It 'fails a redirect, a body that isn''t JSON, and no response' {
    (Get-DiscoveryCheck -Response (New-Response 301 '' 'gateway' 'https://elsewhere.example/') -PublicUrl $publicUrl).Detail | Should -Match 'redirect.*elsewhere\.example'
    (Get-DiscoveryCheck -Response (New-Response 200 '<html>sign in</html>') -PublicUrl $publicUrl).Detail | Should -Match 'not JSON'
    $none = [pscustomobject] @{ StatusCode = $null; Content = $null; Server = $null; Location = $null; Error = 'The operation was canceled.' }
    $check = Get-DiscoveryCheck -Response $none -PublicUrl $publicUrl
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Match 'no response.*canceled'
  }
}

Describe 'Get-DeviceAuthorizationCheck' {
  BeforeAll {
    $script:grant = "{`"device_code`":`"secret-device-code`",`"user_code`":`"WDJB-MJHT`",`"verification_uri`":`"$publicUrl/device`",`"expires_in`":600,`"interval`":5}"
  }

  It 'passes a user_code and verification_uri, and never prints the device code' {
    $check = Get-DeviceAuthorizationCheck -Response (New-Response 200 $grant)
    $check.Passed | Should -BeTrue
    $check.Item | Should -Be 'Step 6'
    $check.Detail | Should -Match ([regex]::Escape("$publicUrl/device"))
    $check.Detail | Should -Not -Match 'secret-device-code'
  }

  It 'fails a response without a user_code or verification_uri' {
    (Get-DeviceAuthorizationCheck -Response (New-Response 200 "{`"verification_uri`":`"$publicUrl/device`"}")).Passed | Should -BeFalse
    (Get-DeviceAuthorizationCheck -Response (New-Response 200 '{"user_code":"WDJB-MJHT"}')).Passed | Should -BeFalse
  }

  It 'fails a redirect, which Claude Code doesn''t follow on this request (Requirement 2.4)' {
    $check = Get-DeviceAuthorizationCheck -Response (New-Response 302 '' 'gateway' 'https://elsewhere.example/oauth/device_authorization')
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Match 'Requirement 2\.4'
  }

  It 'fails the load balancer''s 503' {
    $check = Get-DeviceAuthorizationCheck -Response (New-Response 503 '<html></html>' 'awselb/2.0')
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Match 'HTTP 503 from the load balancer'
  }
}

Describe 'Get-InvocationLoggingCheck' {
  It 'passes when there''s no logging configuration' {
    $check = Get-InvocationLoggingCheck -Configuration $null -Region 'us-east-2'
    $check.Passed | Should -BeTrue
    $check.Item | Should -Be 'Req 9.12'
    $check.Check | Should -Match 'us-east-2'
  }

  It 'fails any logging configuration, naming where it sends content' {
    $configuration = [pscustomobject] @{ loggingConfig = [pscustomobject] @{
        cloudWatchConfig = [pscustomobject] @{ logGroupName = '/bedrock/invocations' }
        s3Config = [pscustomobject] @{ bucketName = 'someone-elses-bucket' }
        textDataDeliveryEnabled = $true
      } }
    $check = Get-InvocationLoggingCheck -Configuration $configuration -Region 'us-east-2'
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Match '/bedrock/invocations'
    $check.Detail | Should -Match 'someone-elses-bucket'
  }

  It 'fails, with the reason, when the setting couldn''t be read' {
    $check = Get-InvocationLoggingCheck -Problem 'AccessDeniedException' -Region 'us-east-2'
    $check.Passed | Should -BeFalse
    $check.Check | Should -Match 'us-east-2'
    $check.Detail | Should -Be 'AccessDeniedException'
  }
}

Describe 'Get-TargetHealthCheck' {
  BeforeAll {
    $script:zones = @(
      [pscustomobject] @{ id = 'use2-az1'; subnets = [pscustomobject] @{ app = '10.231.230.0/25' } }
      [pscustomobject] @{ id = 'use2-az2'; subnets = [pscustomobject] @{ app = '10.231.231.0/25' } }
    )
    function New-Target([string] $Ip, [string] $State) {
      [pscustomobject] @{ Target = [pscustomobject] @{ Id = $Ip; Port = 8080 }; TargetHealth = [pscustomobject] @{ State = $State } }
    }
  }

  It 'passes Production''s two healthy tasks in different Availability Zones' {
    $checks = @(Get-TargetHealthCheck -TargetHealth @((New-Target '10.231.230.12' 'healthy'), (New-Target '10.231.231.40' 'healthy')) -AvailabilityZone $zones -MinTasks 2)
    $checks | Should -HaveCount 2
    $checks | ForEach-Object { $_.Passed | Should -BeTrue -Because $_.Detail; $_.Item | Should -Be 'Req 3.3' }
    $checks[1].Detail | Should -Match 'use2-az1.*use2-az2'
  }

  It 'fails two healthy tasks in the same Availability Zone' {
    $checks = @(Get-TargetHealthCheck -TargetHealth @((New-Target '10.231.230.12' 'healthy'), (New-Target '10.231.230.13' 'healthy')) -AvailabilityZone $zones -MinTasks 2)
    $checks[0].Passed | Should -BeTrue
    $checks[1].Passed | Should -BeFalse
    $checks[1].Detail | Should -Match 'none in use2-az2'
  }

  It 'fails fewer healthy tasks than the minimum, listing the others'' states' {
    $check = (Get-TargetHealthCheck -TargetHealth @((New-Target '10.231.230.12' 'healthy'), (New-Target '10.231.231.40' 'unhealthy')) -AvailabilityZone $zones -MinTasks 2)[0]
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Match '10\.231\.231\.40 unhealthy'
  }

  It 'checks only the count when the minimum is one task, as in Development' {
    $checks = @(Get-TargetHealthCheck -TargetHealth @(New-Target '10.231.231.40' 'healthy') -AvailabilityZone $zones -MinTasks 1)
    $checks | Should -HaveCount 1
    $checks[0].Passed | Should -BeTrue
  }

  It 'fails a target group with no targets' {
    $check = (Get-TargetHealthCheck -TargetHealth @() -AvailabilityZone $zones -MinTasks 1)[0]
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Match 'no tasks are registered'
  }

  It 'fails once, with the reason, when the targets couldn''t be read' {
    $checks = @(Get-TargetHealthCheck -Problem 'TargetGroupNotFound' -AvailabilityZone $zones -MinTasks 2)
    $checks | Should -HaveCount 1
    $checks[0].Passed | Should -BeFalse
    $checks[0].Check | Should -Match 'at least 2 healthy gateway tasks'
    $checks[0].Detail | Should -Be 'TargetGroupNotFound'
  }
}

Describe 'Get-LoadBalancerZoneCheck' {
  BeforeAll {
    $script:albZones = @(
      [pscustomobject] @{ id = 'use2-az1'; subnets = [pscustomobject] @{ alb = '10.231.230.128/26' } }
      [pscustomobject] @{ id = 'use2-az2'; subnets = [pscustomobject] @{ alb = '10.231.231.128/26' } }
    )
    # One address the hostname resolves to, and what Get-TlsCertificate read from it.
    function New-Node([string] $Ip, [string] $PolicyErrors = 'None', [string] $Failure) {
      [pscustomobject] @{
        Ip          = $Ip
        Certificate = [pscustomobject] @{ Subject = "CN=$devHost"; PolicyErrors = $(if (-not $Failure) { $PolicyErrors }); Error = $(if ($Failure) { $Failure }) }
      }
    }
  }

  It 'passes a node in each Availability Zone that answers with a certificate Windows trusts for the hostname' {
    $check = Get-LoadBalancerZoneCheck -Node @((New-Node '10.231.230.184'), (New-Node '10.231.231.162')) -AvailabilityZone $albZones
    $check.Item | Should -Be 'Req 1.7'
    $check.Passed | Should -BeTrue -Because $check.Detail
    $check.Detail | Should -Be 'use2-az1: 10.231.230.184; use2-az2: 10.231.231.162'
  }

  It 'fails a zone with no node, as Production''s load balancer had until its tasks registered' {
    $check = Get-LoadBalancerZoneCheck -Node @(New-Node '10.231.230.146') -AvailabilityZone $albZones
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Be 'none in use2-az2; use2-az1: 10.231.230.146'
  }

  It 'fails a node that doesn''t answer HTTPS, or answers with a certificate Windows doesn''t trust for the hostname, and says why' {
    $check = Get-LoadBalancerZoneCheck -Node @((New-Node '10.231.230.184' -Failure 'no answer on port 443 in 10 s'), (New-Node '10.231.231.162' 'RemoteCertificateChainErrors')) -AvailabilityZone $albZones
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Be ('none in use2-az1, use2-az2; 10.231.230.184 didn''t answer: no answer on port 443 in 10 s; ' +
      '10.231.231.162 answered with a certificate Windows doesn''t accept for the hostname: RemoteCertificateChainErrors')
  }
}

Describe 'Get-DatabaseCheck' {
  It 'passes when Multi-AZ matches the settings, and names its zones' {
    $instance = [pscustomobject] @{ DBInstanceStatus = 'available'; MultiAZ = $true; AvailabilityZone = 'us-east-2a'; SecondaryAvailabilityZone = 'us-east-2b' }
    $check = Get-DatabaseCheck -Instance $instance -Identifier 'claude-gateway-prod' -MultiAz $true
    $check.Passed | Should -BeTrue
    $check.Item | Should -Be 'Req 4.1'
    $check.Check | Should -Match 'claude-gateway-prod is Multi-AZ'
    $check.Detail | Should -Match 'us-east-2a.*us-east-2b'
  }

  It 'fails when it doesn''t match' {
    $instance = [pscustomobject] @{ DBInstanceStatus = 'available'; MultiAZ = $false; AvailabilityZone = 'us-east-2a' }
    (Get-DatabaseCheck -Instance $instance -Identifier 'claude-gateway-prod' -MultiAz $true).Passed | Should -BeFalse
    $check = Get-DatabaseCheck -Instance $instance -Identifier 'claude-gateway-dev' -MultiAz $false
    $check.Passed | Should -BeTrue
    $check.Check | Should -Match 'Single-AZ'
  }

  It 'fails when the database doesn''t exist yet' {
    $check = Get-DatabaseCheck -Instance $null -Identifier 'claude-gateway-dev' -MultiAz $false
    $check.Passed | Should -BeFalse
    $check.Detail | Should -Match 'no database named claude-gateway-dev'
  }

  It 'fails, with the reason, when the database couldn''t be read' {
    $check = Get-DatabaseCheck -Problem 'AccessDenied' -Identifier 'claude-gateway-prod' -MultiAz $true
    $check.Passed | Should -BeFalse
    $check.Check | Should -Match 'claude-gateway-prod is Multi-AZ'
    $check.Detail | Should -Be 'AccessDenied'
  }
}
