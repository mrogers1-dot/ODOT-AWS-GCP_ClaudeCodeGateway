# Tests for the gateway image itself (task 8.1). They build it with images/gateway/build.ps1
# -NoPush, on the Claude Code version in images.claude_code_version, and inspect it with
# Docker. They need a running Docker engine and the internet for the first build of a
# version, which downloads and verifies its binary into .tools\claude-code; later builds
# reuse it. They're skipped while Docker isn't running or the version is null.
#
# To test a version before it's pinned in config/settings.yaml:
#   $c = New-PesterContainer -Path .\images\gateway\image.tests.ps1 -Data @{ Version = '2.1.332' }
#   Invoke-Pester -Container $c -Output Detailed
#
# Run with .\test.ps1 at the repository root.
param([string] $Version)

BeforeDiscovery {
  Import-Module (Join-Path $PSScriptRoot '..\..\infra\tests\TerraformCode.psm1') -Force
  $script:testVersion = if ($Version) { $Version } else { [string] (Read-Settings).images.claude_code_version }
  $dockerReady = $false
  if (Get-Command docker -ErrorAction SilentlyContinue) {
    $null = docker info --format '{{.ServerVersion}}' 2>$null
    $dockerReady = $LASTEXITCODE -eq 0
  }
  $skip = -not $dockerReady -or -not $testVersion
}

Describe 'the gateway image (needs Docker and images.claude_code_version)' -Skip:$skip {
  BeforeAll {
    $script:version = if ($Version) { $Version } else { [string] (Read-Settings).images.claude_code_version }
    $settings = Get-Content -Raw (Join-Path $PSScriptRoot '..\..\config\settings.yaml')
    $path = Join-Path $TestDrive 'settings.yaml'
    Set-Content -Path $path -Value ([regex]::Replace($settings, '(?m)^  claude_code_version:.*$', "  claude_code_version: `"$version`"")) -NoNewline
    $out = & (Join-Path $PSScriptRoot 'build.ps1') -SettingsPath $path -NoPush *>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "build.ps1 -NoPush failed:`n$out" }
    $script:image = "claude-gateway:$version-local"
    $null = docker image inspect $image 2>&1
    if ($LASTEXITCODE -ne 0) { throw "build.ps1 -NoPush left no image $image`:`n$out" }

    # The image's files, with their modes and owners, listed from an exported container,
    # which never runs.
    $container = docker create $image
    try {
      $script:listing = @(docker export $container | tar -tv 2>$null)
      $script:files = @($listing | ForEach-Object { (-split $_)[-1] })
      $script:bundle = Join-Path $TestDrive 'rds-global-bundle.pem'
      docker cp "${container}:/etc/claude/rds-global-bundle.pem" $bundle | Out-Null
    } finally {
      docker rm $container | Out-Null
    }
  }

  It 'runs claude --version, which prints the pinned version, on a read-only root filesystem with a tmpfs /tmp' {
    $out = docker run --rm --read-only --tmpfs /tmp $image --version 2>&1 | Out-String
    $LASTEXITCODE | Should -Be 0 -Because $out
    $out.Trim() | Should -Match "^$([regex]::Escape($version)) \(Claude Code\)$"
  }

  It 'runs as the non-root user 65532, which every container in the task uses' {
    docker image inspect --format '{{.Config.User}}' $image | Should -Be '65532:65532'
  }

  It 'has the RDS CA bundle at /etc/claude/rds-global-bundle.pem, and NODE_EXTRA_CA_CERTS names it' {
    $certificates = [Security.Cryptography.X509Certificates.X509Certificate2Collection]::new()
    $certificates.ImportFromPemFile($bundle)
    $certificates.Count | Should -BeGreaterThan 0
    $certificates | ForEach-Object { $_.Subject | Should -Match 'Amazon RDS' }
    $env = docker image inspect --format '{{json .Config.Env}}' $image | ConvertFrom-Json
    $env | Should -Contain 'NODE_EXTRA_CA_CERTS=/etc/claude/rds-global-bundle.pem'
  }

  It 'lets every user open /etc/claude and read the bundle, and run claude, which only root can change' {
    # COPY --chmod gives a folder it creates the file's mode, which would leave /etc/claude
    # without the execute bit that lets user 65532 open it.
    $mode = { param($name) $line = @($listing | Where-Object { (-split $_)[-1] -eq $name })[0]; if ($line) { (-split $line)[0] } }
    & $mode 'etc/claude/' | Should -Match '^d.{6}r.x$'
    & $mode 'etc/claude/rds-global-bundle.pem' | Should -Match '^-.{6}r..$'
    & $mode 'usr/local/bin/claude' | Should -Match '^-.{6}r.x$'
    & $mode 'usr/local/bin/claude' | Should -Match '^-.{4}-..-.'
  }

  It 'has no gateway.yaml anywhere' {
    $files.Count | Should -BeGreaterThan 0
    @($files | Where-Object { $_ -match '(^|/)gateway\.ya?ml$' }) | Should -BeNullOrEmpty
  }
}
