# Tests for the token-refresher image (task 7.1). Most build the image and run its scripts
# inside it, the way ECS runs them, with a stub aws command first on PATH. They need a
# running Docker engine; without one they're skipped, and test.ps1 lists them as skipped.
# The line-ending and Dockerfile checks run anywhere.
#
# Run with .\test.ps1 at the repository root.

BeforeDiscovery {
  # Skipped, not failed, when Docker isn't installed or its engine isn't running.
  $dockerReady = $false
  if (Get-Command docker -ErrorAction SilentlyContinue) {
    $null = docker info --format '{{.ServerVersion}}' 2>$null
    $dockerReady = $LASTEXITCODE -eq 0
  }
  $scripts = @(Get-ChildItem $PSScriptRoot -Filter *.sh | ForEach-Object { @{ Name = $_.Name } })
}

BeforeAll {
  $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
  Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force

  # Writes $Text with LF line endings, which the image's shell needs.
  function Set-LfContent([string] $Path, [string] $Text) { [IO.File]::WriteAllText($Path, ($Text -replace "`r`n", "`n")) }
}

Describe 'token-refresher image (needs a running Docker engine)' -Skip:(-not $dockerReady) {
  BeforeAll {
    $script:uid = '65532'
    $script:tag = (Read-Settings).images.aws_cli_image_tag
    if (-not $tag) { throw 'images.aws_cli_image_tag in config/settings.yaml is null, so the image can''t be built.' }
    $script:image = 'claude-gateway-token-refresher:test'
    $out = docker build --platform linux/amd64 --build-arg "AWS_CLI_IMAGE_TAG=$tag" -t $image $PSScriptRoot 2>&1
    if ($LASTEXITCODE -ne 0) { throw "docker build failed:`n$($out -join "`n")" }

    # The same image with a stub aws command first on PATH. The stub records each call's
    # arguments in /stub-state/calls/<n>, one per line, then acts on the nth word of
    # STUB_MODES, or its last word once they run out: ok prints a token, fail exits with an
    # error, empty prints nothing, and hang never returns.
    $context = Join-Path $TestDrive 'stub'
    New-Item -ItemType Directory $context | Out-Null
    Set-LfContent (Join-Path $context 'aws') @'
#!/bin/sh
mkdir -p /stub-state/calls
n=$(( $(ls /stub-state/calls | wc -l) + 1 ))
printf '%s\n' "$@" > "/stub-state/calls/$n"
modes=${STUB_MODES:-ok}
mode=$(printf '%s\n' "$modes" | cut -s -d, -f"$n")
[ -n "$mode" ] || mode=${modes##*,}
case "$mode" in
  ok) printf 'stub-token-%s\n' "$n" ;;
  fail) echo 'An error occurred (AccessDenied) when calling the GetWebIdentityToken operation: stub' >&2; exit 254 ;;
  empty) ;;
  hang) exec sleep 600 ;;
esac
'@
    Set-LfContent (Join-Path $context 'Dockerfile') @"
FROM $image
COPY --chmod=0755 aws /stub/aws
ENV PATH=/stub:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
"@
    $script:stubImage = 'claude-gateway-token-refresher:test-stub'
    $out = docker build -t $stubImage $context 2>&1
    if ($LASTEXITCODE -ne 0) { throw "docker build of the stub image failed:`n$($out -join "`n")" }

    $script:audience = '//iam.googleapis.com/projects/123456789012/locations/global/workloadIdentityPools/claude-gateway/providers/claude-gateway-dev'

    # Runs a container the way ECS runs the task's containers: a read-only root
    # filesystem, with /run/gateway and /run/gcp on volumes that start as copies of the
    # image's directories. $Env values go through this process's environment, so any text
    # arrives unchanged; '' sets a variable to empty.
    function Invoke-Image {
      param([string[]] $Arguments, [hashtable] $Env = @{}, [string] $Entrypoint, [string] $Image = $script:stubImage, [switch] $Detach)
      $saved = @{}
      $runArgs = @('run', '--read-only', '-v', "$($script:volume)-gateway:/run/gateway", '-v', "$($script:volume)-gcp:/run/gcp",
        '--mount', 'type=tmpfs,dst=/stub-state,tmpfs-mode=1777', $(if ($Detach) { '-d' } else { '--rm' }))
      foreach ($k in $Env.Keys) {
        if ($Env[$k] -eq '') { $runArgs += '-e', "$k="; continue }
        $saved[$k] = [Environment]::GetEnvironmentVariable($k)
        [Environment]::SetEnvironmentVariable($k, $Env[$k])
        $runArgs += '-e', $k
      }
      if ($Entrypoint) { $runArgs += '--entrypoint', $Entrypoint }
      try {
        $output = @(docker @runArgs $Image @Arguments 2>&1 | ForEach-Object { "$_" })
        [pscustomobject] @{ ExitCode = $LASTEXITCODE; Output = $output; Text = $output -join "`n" }
      } finally {
        foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
      }
    }

    function Invoke-Shell([string] $Script, [hashtable] $Env = @{}) {
      Invoke-Image -Entrypoint /bin/sh -Arguments '-c', $Script -Env $Env
    }

    # Splits output into the sections a script starts with "== <name>" lines.
    function ConvertFrom-Section([string[]] $Lines) {
      $sections = @{}
      $current = $null
      foreach ($line in $Lines) {
        if ($line -match '^== (\w+)$') { $current = $Matches[1]; $sections[$current] = [Collections.Generic.List[string]]::new() }
        elseif ($current) { $sections[$current].Add($line) }
      }
      $sections
    }

    # Runs refresh for $Seconds, stops it with SIGTERM as ECS does, and returns its exit
    # code, its log, the number of aws calls, the first call's arguments, the files in
    # /run/gcp, and the token file's text.
    function Invoke-Refresh([double] $Seconds, [hashtable] $Env = @{}) {
      $sh = @'
refresh > /stub-state/log 2>&1 &
pid=$!
sleep __SECONDS__
kill "$pid" 2>/dev/null
wait "$pid"
code=$?
echo "== exit"; echo "$code"
echo "== log"; cat /stub-state/log
echo "== calls"; ls /stub-state/calls 2>/dev/null | wc -l
echo "== args"; cat /stub-state/calls/1 2>/dev/null
echo "== files"; ls -A /run/gcp
echo "== token"; base64 -w0 /run/gcp/token 2>/dev/null; echo
'@ -replace '__SECONDS__', $Seconds
      $s = ConvertFrom-Section (Invoke-Shell $sh -Env $Env).Output
      $token = ($s.token -join '').Trim()
      [pscustomobject] @{
        ExitCode = [int] ($s.exit -join '')
        Log      = $s.log -join "`n"
        Calls    = [int] ($s.calls -join '')
        Args     = @($s.args)
        Files    = @($s.files)
        Token    = if ($token) { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($token)) }
      }
    }
  }

  AfterAll {
    docker image rm -f $stubImage $image 2>&1 | Out-Null
  }

  BeforeEach {
    $script:volume = "claude-gateway-refresher-test-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
  }

  AfterEach {
    docker volume rm -f "$volume-gateway" "$volume-gcp" 2>&1 | Out-Null
  }

  Context 'the image' {
    It 'passes Docker''s Dockerfile checks, so a build shows no warnings' {
      $r = @(docker build --check --build-arg "AWS_CLI_IMAGE_TAG=$tag" $PSScriptRoot 2>&1 | ForEach-Object { "$_" })
      $LASTEXITCODE | Should -Be 0 -Because (($r | Where-Object { $_ -match 'WARN' }) -join "`n")
    }

    It 'runs as user 65532, not root' {
      docker image inspect $image --format '{{.Config.User}}' | Should -Be "${uid}:${uid}"
      (Invoke-Shell 'echo "$(id -u):$(id -g)"').Output | Should -Be "${uid}:${uid}"
    }

    It 'creates /run/gateway and /run/gcp owned by that user, so the task volumes are too' {
      # Fargate gives a task volume the ownership of the matching directory in the first
      # image that mounts it, as Docker does for a new named volume.
      (Invoke-Shell 'stat -c "%n %u:%g %a" /run/gateway /run/gcp').Output |
        Should -Be "/run/gateway ${uid}:${uid} 750", "/run/gcp ${uid}:${uid} 750"
    }

    It 'runs the pinned AWS CLI, which has sts get-web-identity-token, as that user on a read-only root filesystem' {
      # The real image, without the stub.
      $version = Invoke-Image -Image $image -Arguments 'aws', '--version'
      $version.Text | Should -Match "^aws-cli/$([regex]::Escape($tag)) "
      $skeleton = Invoke-Image -Image $image -Arguments 'aws', 'sts', 'get-web-identity-token', '--generate-cli-skeleton'
      $skeleton.ExitCode | Should -Be 0 -Because $skeleton.Text
      $skeleton.Text | Should -Match '"SigningAlgorithm"'
    }
  }

  Context 'write-config' {
    It 'writes gateway.yaml and credentials.json byte for byte, each with mode 0640, and exits 0' {
      # The ${...} references are for the gateway to expand, so they must arrive unchanged,
      # and nothing in the text may be read as a printf format or an option.
      $yaml = "listen:`n  public_url: https://claude-gateway-dev.internal.dot.state.oh.us`nstore:`n  url: postgres://gateway:`${GATEWAY_DB_PASSWORD}@db/claude_gateway?sslmode=verify-full`n-n: 100% \n `"double`" 'single'`n"
      $json = '{"type":"external_account","credential_source":{"file":"/run/gcp/token"}}'
      $r = Invoke-Image -Arguments 'write-config' -Env @{ GATEWAY_YAML = $yaml; GCP_CREDENTIALS_JSON = $json }
      $r.ExitCode | Should -Be 0 -Because $r.Text

      $b64 = { param($s) [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($s)) }
      (Invoke-Shell 'for f in /run/gateway/gateway.yaml /run/gcp/credentials.json; do echo "$(stat -c "%a %u" "$f") $(base64 -w0 "$f")"; done').Output |
        Should -Be "640 $uid $(& $b64 $yaml)", "640 $uid $(& $b64 $json)"
    }

    It 'exits non-zero and writes nothing when <Name> is <State>' -ForEach @(
      @{ Name = 'GATEWAY_YAML'; State = 'unset' }
      @{ Name = 'GATEWAY_YAML'; State = 'empty' }
      @{ Name = 'GCP_CREDENTIALS_JSON'; State = 'unset' }
      @{ Name = 'GCP_CREDENTIALS_JSON'; State = 'empty' }
    ) {
      $vars = @{ GATEWAY_YAML = 'listen: {}'; GCP_CREDENTIALS_JSON = '{}' }
      if ($State -eq 'unset') { $vars.Remove($Name) } else { $vars[$Name] = '' }
      $r = Invoke-Image -Arguments 'write-config' -Env $vars
      $r.ExitCode | Should -Not -Be 0
      $r.Text | Should -Match $Name
      (Invoke-Shell 'ls -A /run/gateway; ls -A /run/gcp').Output | Should -BeNullOrEmpty
    }
  }

  Context 'refresh' {
    It 'calls sts get-web-identity-token at the us-east-2 endpoint, for the audience, RS256, and 3600 seconds' {
      $r = Invoke-Refresh 1.5 @{ GCP_TOKEN_AUDIENCE = $audience }
      $r.Args -join ' ' | Should -Be (@(
          'sts', 'get-web-identity-token', '--region', 'us-east-2', '--endpoint-url', 'https://sts.us-east-2.amazonaws.com',
          '--audience', $audience, '--signing-algorithm', 'RS256', '--duration-seconds', '3600',
          '--query', 'WebIdentityToken', '--output', 'text') -join ' ')
      $r.ExitCode | Should -Be 0 -Because "it exits 0 on SIGTERM: $($r.Log)"
    }

    It 'writes only the token, with no newline, to /run/gcp/token, replacing the file through token.tmp at each refresh' {
      # A rename replaces the file, so the token file's inode changes; writing in place
      # would keep it, and a reader could see a partial token.
      $sh = @'
refresh > /stub-state/log 2>&1 &
pid=$!
i=0; until [ -s /run/gcp/token ] || [ $i -ge 50 ]; do sleep 0.1; i=$((i+1)); done
first=$(stat -c %i /run/gcp/token)
i=0; until grep -q stub-token-2 /run/gcp/token 2>/dev/null || [ $i -ge 50 ]; do sleep 0.1; i=$((i+1)); done
second=$(stat -c %i /run/gcp/token)
kill "$pid"; wait "$pid"
echo "== inodes"; echo "$first $second"
echo "== files"; ls -A /run/gcp
echo "== mode"; stat -c '%a %u' /run/gcp/token
echo "== token"; base64 -w0 /run/gcp/token; echo
echo "== calls"; ls /stub-state/calls | wc -l
'@
      $s = ConvertFrom-Section (Invoke-Shell $sh -Env @{ GCP_TOKEN_AUDIENCE = $audience; REFRESH_INTERVAL_SECONDS = '1' }).Output
      $first, $second = ($s.inodes -join '') -split ' '
      $second | Should -Not -Be $first -Because 'each token must replace the file by renaming token.tmp'
      $s.files | Should -Be 'token' -Because 'token.tmp must not be left behind'
      $s.mode | Should -Be "640 $uid"
      $token = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($s.token -join '').Trim()))
      $token | Should -BeExactly "stub-token-$($s.calls -join '')" -Because 'the file must hold the latest token and nothing else'
    }

    It 'logs TOKEN_REFRESH_FAILED, with the error, and retries after the retry interval when a call fails' {
      $r = Invoke-Refresh 2.5 @{ GCP_TOKEN_AUDIENCE = $audience; STUB_MODES = 'fail,ok'; RETRY_INTERVAL_SECONDS = '1' }
      $r.Log | Should -Match 'TOKEN_REFRESH_FAILED'
      $r.Log | Should -Match 'AccessDenied'
      $r.Calls | Should -Be 2
      $r.Token | Should -BeExactly 'stub-token-2'
    }

    It 'keeps the current token when a call fails or returns nothing' {
      $r = Invoke-Refresh 3 @{ GCP_TOKEN_AUDIENCE = $audience; STUB_MODES = 'ok,fail,empty'; REFRESH_INTERVAL_SECONDS = '1'; RETRY_INTERVAL_SECONDS = '1' }
      $r.Calls | Should -BeGreaterOrEqual 3
      @([regex]::Matches($r.Log, 'TOKEN_REFRESH_FAILED')).Count | Should -Be ($r.Calls - 1) -Because 'every call after the first fails or returns nothing'
      $r.Token | Should -BeExactly 'stub-token-1'
      $r.Files | Should -Be 'token'
    }

    It 'stops a call that hangs after the call timeout, logs TOKEN_REFRESH_FAILED, and retries' {
      $r = Invoke-Refresh 4 @{ GCP_TOKEN_AUDIENCE = $audience; STUB_MODES = 'hang,ok'; TOKEN_CALL_TIMEOUT_SECONDS = '1'; RETRY_INTERVAL_SECONDS = '1' }
      $r.Log | Should -Match 'TOKEN_REFRESH_FAILED.*timed out'
      $r.Token | Should -BeExactly 'stub-token-2'
    }

    It 'never writes the token to its log' {
      $r = Invoke-Refresh 2.5 @{ GCP_TOKEN_AUDIENCE = $audience; STUB_MODES = 'ok,fail,ok'; REFRESH_INTERVAL_SECONDS = '1'; RETRY_INTERVAL_SECONDS = '1' }
      $r.Calls | Should -BeGreaterOrEqual 3
      $r.Log | Should -Not -Match 'stub-token'
    }

    It 'starts with a 900 s refresh interval, a 60 s retry interval, and a 60 s call timeout unless told otherwise' {
      $r = Invoke-Refresh 1 @{ GCP_TOKEN_AUDIENCE = $audience }
      $r.Log | Should -Match 'refresh every 900 s, retry after 60 s, call timeout 60 s'
    }

    It 'exits non-zero without calling aws when GCP_TOKEN_AUDIENCE is not set' {
      $r = Invoke-Refresh 1
      $r.ExitCode | Should -Not -Be 0
      $r.Log | Should -Match 'GCP_TOKEN_AUDIENCE'
      $r.Calls | Should -Be 0
    }

    It 'exits 0 within seconds when ECS stops it, as the container''s main process' {
      # The image's own command, so refresh runs as process 1, which ignores SIGTERM unless
      # it handles it. Exit code 0 also keeps the restart policy from restarting it.
      $id = (Invoke-Image -Detach -Arguments 'refresh' -Env @{ GCP_TOKEN_AUDIENCE = $audience }).Output[-1]
      try {
        Start-Sleep 2
        $sw = [Diagnostics.Stopwatch]::StartNew()
        docker stop -t 20 $id | Out-Null
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 10
        docker inspect $id --format '{{.State.ExitCode}}' | Should -Be '0'
      } finally {
        docker rm -f $id 2>&1 | Out-Null
      }
    }
  }

  Context 'healthcheck' {
    It 'exits <Expected> when the token is <Case>' -ForEach @(
      @{ Case = 'non-empty and just written'; Setup = 'printf t > /run/gcp/token'; Expected = 'zero' }
      @{ Case = 'non-empty and 1790 s old'; Setup = 'printf t > /run/gcp/token; touch -d "@$(( $(date +%s) - 1790 ))" /run/gcp/token'; Expected = 'zero' }
      @{ Case = 'missing'; Setup = ':'; Expected = 'non-zero' }
      @{ Case = 'empty'; Setup = ': > /run/gcp/token'; Expected = 'non-zero' }
      @{ Case = 'non-empty and 1810 s old'; Setup = 'printf t > /run/gcp/token; touch -d "@$(( $(date +%s) - 1810 ))" /run/gcp/token'; Expected = 'non-zero' }
    ) {
      $r = Invoke-Shell ($Setup + '; healthcheck; echo "exit=$?"')
      $code = [int] (($r.Output | Where-Object { $_ -match '^exit=\d+$' } | Select-Object -Last 1) -replace '^exit=', '')
      if ($Expected -eq 'zero') { $code | Should -Be 0 -Because $r.Text } else { $code | Should -Not -Be 0 -Because $r.Text }
    }
  }
}

Describe 'token-refresher sources' {
  It '<Name> has LF line endings in Git and in this checkout' -ForEach $scripts {
    # A CR at the end of the #! line stops the script from running in the image.
    git -C $root check-attr eol -- "images/token-refresher/$Name" | Should -Match ': eol: lf$'
    [IO.File]::ReadAllText((Join-Path $PSScriptRoot $Name)) | Should -Not -Match "`r"
  }

  It 'the Dockerfile installs no packages and names the Socket Firewall for any that are added later' {
    # Requirement 8.14. Only shell scripts are added to the AWS CLI image.
    $dockerfile = Get-Content -Raw (Join-Path $PSScriptRoot 'Dockerfile')
    $dockerfile | Should -Match 'sfw\.dot\.state\.oh\.us'
    $runs = [regex]::Matches($dockerfile, '(?m)^\s*RUN\s.*$') | ForEach-Object Value
    $runs | Should -Not -Match '\b(pip3?|npm|npx|yarn|pnpm|gem|cargo|go|mvn|gradle|dotnet|nuget|dnf|yum|microdnf|rpm)\b'
  }
}
