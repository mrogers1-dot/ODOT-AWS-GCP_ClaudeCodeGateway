# Tests for verify/network-check.sh (task 12), the script the network check's one-off task
# runs. Each test runs it the way the task does: in the token-refresher image, as user
# 65532 on a read-only root filesystem, passed to sh -c. A second container on the same
# Docker network stands in for Google, AWS STS, and checkip. The tests need a running
# Docker engine; without one they're skipped, and test.ps1 lists them as skipped.
#
# Run with .\test.ps1 at the repository root.

BeforeDiscovery {
  $dockerReady = $false
  if (Get-Command docker -ErrorAction SilentlyContinue) {
    $null = docker info --format '{{.ServerVersion}}' 2>$null
    $dockerReady = $LASTEXITCODE -eq 0
  }
}

Describe 'verify/network-check.sh (needs a running Docker engine)' -Skip:(-not $dockerReady) {
  BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
    $script:checkScript = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'network-check.sh'))

    # The image the task runs, built from the same Dockerfile and base tag.
    $tag = (Read-Settings).images.aws_cli_image_tag
    $script:image = 'claude-gateway-network-check:test'
    $out = docker build --platform linux/amd64 --build-arg "AWS_CLI_IMAGE_TAG=$tag" -t $image (Join-Path $root 'images\token-refresher') 2>&1
    if ($LASTEXITCODE -ne 0) { throw "docker build failed:`n$($out -join "`n")" }

    # The stand-in for the internet: an HTTP server whose /ip answers like checkip.
    $script:net = "claude-gateway-nc-test-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
    docker network create $net | Out-Null
    $serve = 'mkdir -p /tmp/srv && echo 203.0.113.7 > /tmp/srv/ip && cd /tmp/srv && exec python3 -m http.server 8000'
    docker run -d --name "$net-web" --network $net --network-alias web --entrypoint /bin/sh $image -c $serve | Out-Null
    $deadline = (Get-Date).AddSeconds(30)
    do {
      Start-Sleep -Milliseconds 500
      $null = docker run --rm --network $net --entrypoint curl $image -sf -o /dev/null http://web:8000/ip 2>&1
    } until ($LASTEXITCODE -eq 0 -or (Get-Date) -gt $deadline)
    if ($LASTEXITCODE -ne 0) { throw 'The stand-in web server didn''t start.' }

    # The settings every test starts from; each test changes what it needs.
    $script:baseEnv = @{
      CHECK_URLS     = 'http://web:8000/'
      CHECK_DNS_NAME = 'web'
      EGRESS_IP_URL  = 'http://web:8000/ip'
      LISTEN_PORT    = '443'
      LISTEN_SECONDS = '1'
      BANNER         = 'claude-gateway-network-check az1'
      CURL_TIMEOUT   = '5'
    }

    # Runs the check script as the task does and returns its exit code and output lines.
    # $Sysctl sets the lowest port a non-root user may listen on; the task definition sets
    # 443.
    function Invoke-Check([hashtable] $Env = @{}, [string[]] $DockerArgs = @(), [string] $Sysctl = '443', [switch] $Detach, [string] $Name) {
      $all = $baseEnv.Clone()
      foreach ($k in $Env.Keys) { $all[$k] = $Env[$k] }
      $runArgs = @('run', '--read-only', '--network', $net, '--sysctl', "net.ipv4.ip_unprivileged_port_start=$Sysctl")
      $runArgs += if ($Detach) { '-d', '--name', $Name, '--network-alias', 'check' } else { '--rm' }
      foreach ($k in $all.Keys) { $runArgs += '-e', "$k=$($all[$k])" }
      $runArgs += $DockerArgs
      $output = @(docker @runArgs --entrypoint /bin/sh $image -c $checkScript 2>&1 | ForEach-Object { "$_" })
      [pscustomobject] @{ ExitCode = $LASTEXITCODE; Output = $output; Text = $output -join "`n" }
    }
  }

  AfterAll {
    docker rm -f "$net-web" 2>&1 | Out-Null
    docker network rm $net 2>&1 | Out-Null
    docker image rm -f $image 2>&1 | Out-Null
  }

  Context 'outbound checks' {
    It 'passes every check and exits 0 when each URL, the DNS name, and the egress IP answer' {
      $r = Invoke-Check
      $r.ExitCode | Should -Be 0 -Because $r.Text
      $r.Output | Should -Contain 'RESULT PASS https http://web:8000/ http=200'
      $r.Text | Should -Match '(?m)^RESULT PASS dns web 172\.\d+\.\d+\.\d+ ?$'
      $r.Output | Should -Contain 'RESULT PASS egress-ip 203.0.113.7'
      $r.Output | Should -Contain 'CHECKS_DONE failed=0'
    }

    It 'fails a URL it can''t reach, naming curl''s exit code, and still runs the other checks' {
      $r = Invoke-Check @{ CHECK_URLS = 'http://nothing.invalid/ http://web:8000/' }
      $r.ExitCode | Should -Be 1 -Because $r.Text
      $r.Text | Should -Match '(?m)^RESULT FAIL https http://nothing\.invalid/ curl exit 6: '
      $r.Output | Should -Contain 'RESULT PASS https http://web:8000/ http=200'
      $r.Output | Should -Contain 'RESULT PASS egress-ip 203.0.113.7'
      $r.Output | Should -Contain 'CHECKS_DONE failed=1'
    }

    It 'counts any HTTP status as reached, because the check is about the network path' {
      $r = Invoke-Check @{ CHECK_URLS = 'http://web:8000/no-such-page' }
      $r.ExitCode | Should -Be 0 -Because $r.Text
      $r.Output | Should -Contain 'RESULT PASS https http://web:8000/no-such-page http=404'
    }

    It 'fails a DNS name that doesn''t resolve' {
      $r = Invoke-Check @{ CHECK_DNS_NAME = 'nothing.invalid' }
      $r.ExitCode | Should -Be 1 -Because $r.Text
      $r.Output | Should -Contain 'RESULT FAIL dns nothing.invalid no IPv4 address'
    }

    It 'fails a DNS name that resolves to a public address, because the state name must come from the shared Resolver rule' {
      $r = Invoke-Check @{ CHECK_DNS_NAME = 'public.test' } -DockerArgs '--add-host', 'public.test:198.51.100.9'
      $r.ExitCode | Should -Be 1 -Because $r.Text
      $r.Text | Should -Match '(?m)^RESULT FAIL dns public\.test 198\.51\.100\.9 ?: not all private'
    }

    It 'fails the egress IP when the answer isn''t an IPv4 address' {
      $r = Invoke-Check @{ EGRESS_IP_URL = 'http://web:8000/' }
      $r.ExitCode | Should -Be 1 -Because $r.Text
      $r.Text | Should -Match '(?m)^RESULT FAIL egress-ip '
    }
  }

  Context 'the listener' {
    It 'listens on 443 as user 65532, answers with the banner, logs the caller, and exits 0 on SIGTERM' {
      $name = "$net-check"
      try {
        $null = Invoke-Check @{ LISTEN_SECONDS = '120' } -Detach -Name $name
        $deadline = (Get-Date).AddSeconds(30)
        do { Start-Sleep -Milliseconds 500; $logs = docker logs $name 2>&1 | Out-String } until ($logs -match 'CHECKS_DONE' -or (Get-Date) -gt $deadline)
        $logs | Should -Match 'RESULT PASS listener port 443'

        $client = 'import socket; s = socket.create_connection(("check", 443), 5); print(s.recv(100).decode().strip())'
        $answer = docker run --rm --network $net --entrypoint python3 $image -c $client 2>&1 | Out-String
        $answer.Trim() | Should -Be 'claude-gateway-network-check az1'

        $started = Get-Date
        docker stop -t 20 $name | Out-Null
        ((Get-Date) - $started).TotalSeconds | Should -BeLessThan 10 -Because 'the script must handle SIGTERM at once, not after its wait'
        docker inspect $name --format '{{.State.ExitCode}}' | Should -Be '0'
        $logs = docker logs $name 2>&1 | Out-String
        $logs | Should -Match 'INBOUND 172\.\d+\.\d+\.\d+'
        (docker inspect $name --format '{{.Config.User}}') | Should -Be '65532:65532'
      } finally {
        docker rm -f $name 2>&1 | Out-Null
      }
    }

    It 'fails, and exits 1, when it can''t listen on the port' {
      $r = Invoke-Check -Sysctl '1024'
      $r.ExitCode | Should -Be 1 -Because $r.Text
      $r.Text | Should -Match '(?m)^RESULT FAIL listener port 443: .*Permission denied'
      $r.Output | Should -Contain 'CHECKS_DONE failed=1'
    }

    It 'exits on its own after LISTEN_SECONDS' {
      $started = Get-Date
      $r = Invoke-Check @{ LISTEN_SECONDS = '2' }
      $r.ExitCode | Should -Be 0 -Because $r.Text
      ((Get-Date) - $started).TotalSeconds | Should -BeLessThan 30
    }
  }
}
