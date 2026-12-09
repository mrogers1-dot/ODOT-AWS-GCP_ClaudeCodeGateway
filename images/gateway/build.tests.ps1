# Tests for images/gateway/build.ps1 (task 8.1). They need neither Docker, AWS, nor the
# internet: docker and aws are replaced by stub functions that fail if called, and the
# release comes from a copy of tests/fixture-release, a real release's signed manifest,
# through a file: URL. The checks they cover all come before the build touches Docker.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  $script:build = Join-Path $PSScriptRoot 'build.ps1'
  $script:settings = Get-Content -Raw (Join-Path $PSScriptRoot '..\..\config\settings.yaml')
  $script:fixture = Join-Path $PSScriptRoot 'tests\fixture-release'

  # Runs build.ps1 on a copy of settings.yaml whose images.claude_code_version line is
  # replaced by $Line, with the release from $Release, a folder laid out like Anthropic's
  # release bucket, and returns its exit code and output.
  function Invoke-Build([string] $Line, [string] $Release = $script:fixture) {
    $pattern = '(?m)^  claude_code_version:.*$'
    if ([regex]::Matches($settings, $pattern).Count -ne 1) { throw 'settings.yaml must have one images.claude_code_version line.' }
    $path = Join-Path $TestDrive 'settings.yaml'
    Set-Content -Path $path -Value ([regex]::Replace($settings, $pattern, $Line)) -NoNewline
    $output = & $build -SettingsPath $path -ReleaseBaseUrl ([uri] (Resolve-Path $Release).Path).AbsoluteUri -CacheDir (Join-Path $TestDrive 'cache') *>&1 | Out-String
    [pscustomobject] @{ ExitCode = $LASTEXITCODE; Output = $output }
  }
}

Describe 'images/gateway/build.ps1' {
  BeforeEach {
    function docker { throw "build.ps1 called docker $args before the release was verified" }
    function aws { throw "build.ps1 called aws $args before the release was verified" }
  }

  It 'refuses to run while images.claude_code_version is null' {
    $r = Invoke-Build '  claude_code_version: null'
    $r.ExitCode | Should -Be 1 -Because $r.Output
    $r.Output | Should -Match 'FAIL images\.claude_code_version'
    $r.Output | Should -Not -Match 'called (docker|aws)'
  }

  It 'refuses <Version>, which is below 2.1.295 or isn''t a pinned version' -ForEach @(
    @{ Version = '"2.1.294"' }
    @{ Version = '"2.0.400"' }
    @{ Version = '"latest"' }
    @{ Version = '"stable"' }
    @{ Version = '"2.1"' }
    @{ Version = '"2.1.332-beta"' }
  ) {
    $r = Invoke-Build "  claude_code_version: $Version"
    $r.ExitCode | Should -Be 1 -Because $r.Output
    $r.Output | Should -Match 'FAIL images\.claude_code_version must be a pinned Claude Code version, at least 2\.1\.295'
    $r.Output | Should -Not -Match 'called (docker|aws)'
  }

  Context 'with a release that doesn''t verify' {
    BeforeEach {
      # A copy of the fixture release to tamper with, and a stand-in binary.
      $script:release = Join-Path $TestDrive 'release'
      Remove-Item -Recurse -Force $release -ErrorAction SilentlyContinue
      Copy-Item -Recurse $fixture $release
      New-Item -ItemType Directory -Force (Join-Path $release '2.1.332\linux-x64') | Out-Null
      Set-Content (Join-Path $release '2.1.332\linux-x64\claude') 'not the real binary' -NoNewline
    }

    It 'stops when the manifest''s signature doesn''t verify' {
      $path = Join-Path $release '2.1.332\manifest.json'
      $bytes = [IO.File]::ReadAllBytes($path)
      $bytes[100] = $bytes[100] -bxor 1
      [IO.File]::WriteAllBytes($path, $bytes)
      $r = Invoke-Build '  claude_code_version: "2.1.332"' $release
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'FAIL the 2\.1\.332 manifest isn''t signed by Anthropic''s release key: .*BADSIG'
      $r.Output | Should -Not -Match 'called (docker|aws)'
      Test-Path (Join-Path $TestDrive 'cache\2.1.332') | Should -BeFalse -Because 'nothing unverified is kept'
    }

    It 'stops when the binary''s checksum doesn''t match the signed manifest' {
      # The manifest is genuine, so its signature verifies; the binary isn't the one it lists.
      $r = Invoke-Build '  claude_code_version: "2.1.332"' $release
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'FAIL the 2\.1\.332 linux-x64 binary''s SHA-256 is [0-9a-f]{64}, not a2df1f41bb00250992926420d0063f89b127cb81abdd284dbefb80c50ff1d026'
      $r.Output | Should -Not -Match 'called (docker|aws)'
      Test-Path (Join-Path $TestDrive 'cache\2.1.332') | Should -BeFalse -Because 'nothing unverified is kept'
    }
  }
}
