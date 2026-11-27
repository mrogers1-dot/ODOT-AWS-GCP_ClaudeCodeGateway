# Tests for images/token-refresher/build.ps1. They need neither Docker nor AWS: docker and
# aws are replaced by stub functions, and while they run PATH holds only System32 and a
# folder with a terraform.cmd, so the real tools can't be reached. Task 7.3 builds and
# pushes the image for real.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  $script:build = Join-Path $PSScriptRoot 'build.ps1'
  $script:settings = Get-Content -Raw (Join-Path $PSScriptRoot '..\..\config\settings.yaml')

  # Runs build.ps1 on a copy of settings.yaml whose images.aws_cli_image_tag line is
  # replaced by $Line, and returns its exit code and output.
  function Invoke-Build([string] $Line) {
    $pattern = '(?m)^  aws_cli_image_tag:.*$'
    if ([regex]::Matches($settings, $pattern).Count -ne 1) { throw 'settings.yaml must have one images.aws_cli_image_tag line.' }
    $path = Join-Path $TestDrive 'settings.yaml'
    Set-Content -Path $path -Value ([regex]::Replace($settings, $pattern, $Line)) -NoNewline
    $output = & $build -SettingsPath $path *>&1 | Out-String
    [pscustomobject] @{ ExitCode = $LASTEXITCODE; Output = $output }
  }
}

Describe 'images/token-refresher/build.ps1' {
  BeforeEach {
    function docker { throw "build.ps1 called docker $args before checking the settings" }
    function aws { throw "build.ps1 called aws $args before checking the settings" }
  }

  It 'refuses to run while images.aws_cli_image_tag is null' {
    $r = Invoke-Build '  aws_cli_image_tag: null'
    $r.ExitCode | Should -Be 1 -Because $r.Output
    $r.Output | Should -Match 'images\.aws_cli_image_tag'
    $r.Output | Should -Not -Match 'called (docker|aws)'
  }

  It 'refuses <Tag>, which isn''t a pinned AWS CLI 2.x version' -ForEach @(
    @{ Tag = '"latest"' }
    @{ Tag = '"2"' }
    @{ Tag = '"2.41"' }
    @{ Tag = '"1.36.0"' }
    @{ Tag = '"2.41.1-arm64"' }
  ) {
    $r = Invoke-Build "  aws_cli_image_tag: $Tag"
    $r.ExitCode | Should -Be 1 -Because $r.Output
    $r.Output | Should -Match 'images\.aws_cli_image_tag'
    $r.Output | Should -Not -Match 'called (docker|aws)'
  }
}

Describe 'images/token-refresher/build.ps1 signing in to ECR' {
  BeforeEach {
    $script:saved = @{}
    foreach ($name in 'PATH', 'DOCKER_CONFIG', 'DOCKER_HOST', 'AWS_CONFIG_FILE') { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
    # build.ps1 reads the settings with Terraform, so a terraform.cmd calls it by its full
    # path. Terraform's own folder isn't put on PATH: it can hold other tools, such as
    # Chocolatey's docker shim.
    $bin = Join-Path $TestDrive 'bin'
    New-Item -ItemType Directory -Force $bin | Out-Null
    Set-Content (Join-Path $bin 'terraform.cmd') "@`"$((Get-Command terraform -CommandType Application).Source)`" %*"
    $env:PATH = "$bin;$(Join-Path $env:SystemRoot 'System32')"
    $env:DOCKER_CONFIG = $null
    $env:DOCKER_HOST = $null
    $env:AWS_CONFIG_FILE = Join-Path $TestDrive 'no-profiles'
    Set-Content $env:AWS_CONFIG_FILE ''
    Get-Command docker, aws -CommandType Application -ErrorAction SilentlyContinue | Should -BeNullOrEmpty -Because 'the real tools must not run'

    # What docker saw at each call: its arguments, its pipeline input, the two variables
    # that choose its config and engine, and the config file's text. The stubs keep their
    # state in global variables: called from build.ps1, $script: would mean build.ps1's scope.
    $global:BuildTestDockerCalls = [Collections.Generic.List[object]]::new()
    $global:BuildTestPushExitCode = 0
    function docker {
      $config = if ($env:DOCKER_CONFIG) { Join-Path $env:DOCKER_CONFIG 'config.json' }
      $global:BuildTestDockerCalls.Add([pscustomobject] @{
          Args = @($args); Input = @($input); DockerConfig = $env:DOCKER_CONFIG; DockerHost = $env:DOCKER_HOST; Path = $env:PATH
          ConfigJson = if ($config -and (Test-Path $config)) { Get-Content -Raw $config }
        })
      $global:LASTEXITCODE = 0
      switch ($args[0]) {
        'context' { 'npipe:////./pipe/dockerDesktopLinuxEngine' }
        'buildx' {
          $metadata = $args[[array]::IndexOf($args, '--metadata-file') + 1]
          Set-Content $metadata (@{ 'containerimage.digest' = 'sha256:' + ('a' * 64) } | ConvertTo-Json)
          $global:LASTEXITCODE = $global:BuildTestPushExitCode
        }
      }
    }
    function aws {
      $global:LASTEXITCODE = 0
      if ($args -contains 'list-images') { '[]' }
      elseif ($args -contains 'get-login-password') { 'stub-ecr-password' }
    }
  }

  AfterEach {
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    Remove-Variable -Scope Global -Name BuildTestDockerCalls, BuildTestPushExitCode -ErrorAction SilentlyContinue
  }

  It 'signs in and pushes with a temporary Docker config that has no credential store, then deletes it' {
    # The ECR password is longer than Windows Credential Manager allows, so Docker's usual
    # credential store can't save it.
    $output = & $build *>&1 | Out-String
    $LASTEXITCODE | Should -Be 0 -Because $output

    $login = @($global:BuildTestDockerCalls | Where-Object { $_.Args[0] -eq 'login' })
    $login.Count | Should -Be 1
    $login[0].Input | Should -Be 'stub-ecr-password'
    $login[0].DockerConfig | Should -Not -BeNullOrEmpty -Because 'the login must not use the default Docker config'
    $login[0].ConfigJson | Should -Not -BeNullOrEmpty
    $config = $login[0].ConfigJson | ConvertFrom-Json
    $config.PSObject.Properties.Name | Should -Not -Contain 'credsStore'
    $config.PSObject.Properties.Name | Should -Not -Contain 'credHelpers'
    # A new config has no Docker Desktop context, so the engine is named explicitly.
    $login[0].DockerHost | Should -Be 'npipe:////./pipe/dockerDesktopLinuxEngine'

    $push = @($global:BuildTestDockerCalls | Where-Object { $_.Args[0] -eq 'buildx' })
    $push.Count | Should -Be 1
    $push[0].DockerConfig | Should -Be $login[0].DockerConfig -Because 'the push needs the login'
    $push[0].DockerHost | Should -Be $login[0].DockerHost

    Test-Path $login[0].DockerConfig | Should -BeFalse -Because 'the password must not be left on disk'
    $env:DOCKER_CONFIG | Should -BeNullOrEmpty
    $env:DOCKER_HOST | Should -BeNullOrEmpty
    $output | Should -Match ('Digest  sha256:' + ('a' * 64))
  }

  It 'hides docker-credential-* helpers from PATH while it signs in and pushes, then restores PATH' {
    # With no credential store configured, Docker on Windows falls back to
    # docker-credential-wincred when it's on PATH, which has the same size limit. Docker
    # Desktop keeps its helpers in the same folder as docker.exe.
    $helpers = Join-Path $TestDrive 'docker-desktop-bin'
    New-Item -ItemType Directory -Force $helpers | Out-Null
    Set-Content (Join-Path $helpers 'docker-credential-wincred.cmd') '@exit /b 1'
    Set-Content (Join-Path $helpers 'docker-credential-desktop.cmd') '@exit /b 1'
    $env:PATH = "$env:PATH;$helpers"
    $before = $env:PATH

    $output = & $build *>&1 | Out-String
    $LASTEXITCODE | Should -Be 0 -Because $output

    foreach ($call in $global:BuildTestDockerCalls | Where-Object { $_.Args[0] -in 'login', 'buildx' }) {
      $found = @(($call.Path -split ';') | Where-Object { $_ } | ForEach-Object { Get-ChildItem $_ -Filter 'docker-credential-*' -File -ErrorAction SilentlyContinue })
      $found.Name | Should -BeNullOrEmpty -Because "docker $($call.Args[0]) must not find a credential helper"
    }
    $env:PATH | Should -Be $before
  }

  It 'deletes the temporary Docker config and restores DOCKER_CONFIG and DOCKER_HOST when the push fails' {
    $global:BuildTestPushExitCode = 1
    $env:DOCKER_CONFIG = Join-Path $TestDrive 'callers-docker-config'
    $env:DOCKER_HOST = 'npipe:////./pipe/callers-engine'
    $output = & $build *>&1 | Out-String
    $LASTEXITCODE | Should -Be 1 -Because $output
    $output | Should -Match 'docker buildx build failed'

    $login = @($global:BuildTestDockerCalls | Where-Object { $_.Args[0] -eq 'login' })
    $login[0].DockerConfig | Should -Not -Be (Join-Path $TestDrive 'callers-docker-config')
    $login[0].DockerHost | Should -Be 'npipe:////./pipe/callers-engine' -Because 'a DOCKER_HOST the caller set names the engine'
    Test-Path $login[0].DockerConfig | Should -BeFalse -Because 'the password must not be left on disk'
    $env:DOCKER_CONFIG | Should -Be (Join-Path $TestDrive 'callers-docker-config')
    $env:DOCKER_HOST | Should -Be 'npipe:////./pipe/callers-engine'
  }
}
