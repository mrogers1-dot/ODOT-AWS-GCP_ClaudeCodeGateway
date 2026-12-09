# Tests for verify/database-isolation.sh (task 19.1), the script the isolation check's
# one-off tasks run. Each test runs it the way a task does: in the token-refresher image, as
# user 65532 on a read-only root filesystem, passed to sh -c. It runs on an internal Docker
# network, which reaches nothing outside it, with a stand-in database that accepts TCP on
# 5432 and a container with nothing listening there. The tests need a running Docker
# engine; without one they're skipped, and test.ps1 lists them as skipped.
#
# Run with .\test.ps1 at the repository root.
BeforeDiscovery {
  $dockerReady = $false
  if (Get-Command docker -ErrorAction SilentlyContinue) {
    $null = docker info --format '{{.ServerVersion}}' 2>$null
    $dockerReady = $LASTEXITCODE -eq 0
  }
}
Describe 'verify/database-isolation.sh (needs a running Docker engine)' -Skip:(-not $dockerReady) {
  BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'NetworkCheck.psm1') -Force
    $script:isolationScript = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'database-isolation.sh'))
    $tag = (Read-Settings).images.aws_cli_image_tag
    $script:image = 'claude-gateway-database-isolation:test'
    $out = docker build --platform linux/amd64 --build-arg "AWS_CLI_IMAGE_TAG=$tag" -t $image (Join-Path $root 'images\token-refresher') 2>&1
    if ($LASTEXITCODE -ne 0) { throw "docker build failed:`n$($out -join "`n")" }

    $script:net = "claude-gateway-di-test-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
    docker network create --internal $net | Out-Null
    $subnet = docker network inspect $net --format '{{(index .IPAM.Config 0).Subnet}}'
    # An address in the network that no container has: a connection to it gets no answer.
    $script:unused = ($subnet -replace '\.\d+/\d+$', '.250')
    $listener = 'import socket; s = socket.socket(); s.bind(("0.0.0.0", 5432)); s.listen(8)' + "`n" + 'while True: s.accept()[0].close()'
    docker run -d --name "$net-db" --network $net --network-alias own-db --user 65532:65532 --entrypoint python3 $image -c $listener | Out-Null
    docker run -d --name "$net-none" --network $net --network-alias no-db --user 65532:65532 --entrypoint python3 $image -c 'import time; time.sleep(3600)' | Out-Null
    $deadline = (Get-Date).AddSeconds(30)
    do {
      Start-Sleep -Milliseconds 500
      $null = docker run --rm --network $net --entrypoint python3 $image -c 'import socket; socket.create_connection(("own-db", 5432), 2).close()' 2>&1
    } until ($LASTEXITCODE -eq 0 -or (Get-Date) -gt $deadline)
    if ($LASTEXITCODE -ne 0) { throw 'The stand-in database didn''t start.' }

    # Runs database-isolation.sh as a task does, and returns its exit code, log, and time.
    function Invoke-Isolation([hashtable] $Environment = @{}) {
      $all = [ordered] @{ OWN_DB_HOST = 'own-db'; OTHER_DB_HOST = $unused; DB_PORT = '5432'; CONNECT_TIMEOUT = '2' }
      foreach ($k in $Environment.Keys) { $all[$k] = $Environment[$k] }
      $envArgs = @($all.Keys | ForEach-Object { '-e'; "$_=$($all[$_])" })
      $sw = [Diagnostics.Stopwatch]::StartNew()
      $lines = @(docker run --rm --network $net --user 65532:65532 --read-only @envArgs --entrypoint /bin/sh $image -c $isolationScript 2>&1 | ForEach-Object { "$_" })
      [pscustomobject] @{ ExitCode = $LASTEXITCODE; Lines = $lines; Log = Read-NetworkCheckLog $lines; Seconds = $sw.Elapsed.TotalSeconds }
    }
    function Get-Result($Run, [string] $Check) { @($Run.Log.Results | Where-Object Check -eq $Check)[0] }
  }

  AfterAll {
    docker rm -f "$net-db" "$net-none" 2>$null | Out-Null
    docker network rm $net 2>$null | Out-Null
  }

  It 'passes when its own database answers and the other''s doesn''t, and exits 0' {
    $r = Invoke-Isolation
    $r.ExitCode | Should -Be 0 -Because ($r.Lines -join "`n")
    $r.Log.Done | Should -BeTrue
    ($r.Log.Results | ForEach-Object Check) | Should -Be 'own-database', 'other-database'
    (Get-Result $r 'own-database').Detail | Should -Match '^connected to own-db:5432 \(\d+\.\d+\.\d+\.\d+\)$'
    (Get-Result $r 'other-database').Detail | Should -Match "^$([regex]::Escape($unused)):5432 timeout $([regex]::Escape($unused)) no answer in 2s$"
  }

  It 'fails when the other environment''s database accepts the connection' {
    $r = Invoke-Isolation @{ OTHER_DB_HOST = 'own-db' }
    $r.ExitCode | Should -Be 1
    (Get-Result $r 'other-database').Passed | Should -BeFalse
    (Get-Result $r 'other-database').Detail | Should -Match '^connected to own-db:5432 .*: the security groups let this environment reach the other''s database'
  }

  It 'fails when the other environment''s database host refuses, because a refusal means packets reached it' {
    $r = Invoke-Isolation @{ OTHER_DB_HOST = 'no-db' }
    $r.ExitCode | Should -Be 1
    (Get-Result $r 'other-database').Detail | Should -Match '^no-db:5432 refused the connection, so packets reached it'
  }

  It 'fails, as untested, when the other database''s name doesn''t resolve' {
    $r = Invoke-Isolation @{ OTHER_DB_HOST = 'missing.invalid' }
    $r.ExitCode | Should -Be 1
    (Get-Result $r 'other-database').Detail | Should -Match '^couldn''t test missing\.invalid:5432: dns-error'
  }

  It 'fails when its own database doesn''t answer, so a broken network can''t pass as isolation' {
    $r = Invoke-Isolation @{ OWN_DB_HOST = $unused }
    $r.ExitCode | Should -Be 1
    (Get-Result $r 'own-database').Passed | Should -BeFalse
    (Get-Result $r 'own-database').Detail | Should -Match "^expected a connection to $([regex]::Escape($unused)):5432, got timeout"
    (Get-Result $r 'other-database').Passed | Should -BeTrue
  }

  It 'gives up on each connection after CONNECT_TIMEOUT seconds' {
    $r = Invoke-Isolation @{ OWN_DB_HOST = $unused; CONNECT_TIMEOUT = '1' }
    $r.Seconds | Should -BeLessThan 15 -Because 'two one-second timeouts and the container''s start'
    $r.Log.Failed | Should -Be 1
  }
}
