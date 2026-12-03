# Tests for images/promote.ps1 (task 9.1). aws is replaced by a stub that answers the way
# ECR and Inspector do, and while the tests run PATH reaches only Terraform and System32,
# so the real aws can't be reached. The stub's state lives in global variables because
# the script, and any module it imports, look up aws and its state from their own scope.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '..\infra\tests\TerraformCode.psm1') -Force
  $script:promote = Join-Path $PSScriptRoot 'promote.ps1'
  $script:repo = 'claude-gateway-token-refresher'
  $script:digest = 'sha256:' + ('ab' * 32)
  $script:today = Get-Date -Format yyyyMMdd
  $script:resource = "arn:aws:ecr:us-east-2:577881328002:repository/$repo/$digest"

  function New-Finding([string] $Id, [string] $Severity = 'CRITICAL', [string] $Vulnerability = 'CVE-2026-0001') {
    [pscustomobject] @{
      Arn = "arn:aws:inspector2:us-east-2:577881328002:finding/$Id"; Severity = $Severity
      Title = "$Vulnerability - openssl"; Vulnerability = $Vulnerability
    }
  }

  # Runs promote.ps1 with $Parameters and a CHANGELOG.md holding $Changelog, and returns
  # its exit code and output.
  function Invoke-Promote([hashtable] $Parameters = @{}, [string[]] $Changelog = @('# Changelog')) {
    $changelogPath = Join-Path $TestDrive 'CHANGELOG.md'
    Set-Content $changelogPath $Changelog
    $all = @{ Repository = $repo; Digest = $digest; ChangelogPath = $changelogPath }
    foreach ($k in $Parameters.Keys) { $all[$k] = $Parameters[$k] }
    $output = & $promote @all *>&1 | Out-String
    [pscustomobject] @{ ExitCode = $LASTEXITCODE; Output = $output }
  }

  # The value after $Name in one recorded aws call.
  function Get-ArgValue([object] $Call, [string] $Name) {
    $a = @($Call.Args)
    $i = [array]::IndexOf($a, $Name)
    if ($i -ge 0) { $a[$i + 1] }
  }
  function Get-AwsCall([string] $Operation) { @($global:PromoteStub.Calls | Where-Object Operation -eq $Operation) }

  function Get-ExceptionLine([string] $Id, [int] $DaysLeft, [string] $Reason = 'No fix released; not reachable in this image.') {
    "- Finding exception: $Id, expires $((Get-Date).AddDays($DaysLeft).ToString('yyyy-MM-dd')): $Reason"
  }
}

Describe 'images/promote.ps1' {
  BeforeEach {
    $script:savedEnv = @{ PATH = $env:PATH; AWS_CONFIG_FILE = $env:AWS_CONFIG_FILE }
    $null = Set-TerraformOnlyPath (Join-Path $TestDrive 'bin')
    $env:AWS_CONFIG_FILE = Join-Path $TestDrive 'no-profiles'
    Set-Content $env:AWS_CONFIG_FILE ''

    # What ECR and Inspector hold. Each test changes what it needs.
    $global:PromoteStub = @{
      Digest    = $digest
      Tags      = [Collections.Generic.List[string]] @('2.41.1-20261127-1')
      OtherTags = @('2.41.1-20261126-1')
      Coverage  = @([pscustomobject] @{ statusCode = 'ACTIVE'; reason = 'SUCCESSFUL' })
      Findings  = @()
      Manifest  = "{`n  `"schemaVersion`": 2,`n  `"mediaType`": `"application/vnd.oci.image.manifest.v1+json`"`n}"
      MediaType = 'application/vnd.oci.image.manifest.v1+json'
      PutFails  = $false
      Calls     = [Collections.Generic.List[object]]::new()
      PutManifests = [Collections.Generic.List[string]]::new()
    }
    function global:aws {
      $s = $global:PromoteStub
      # An object per call, because a list of argument arrays flattens into its arguments.
      $s.Calls.Add([pscustomobject] @{ Operation = "$($args[1])"; Args = @($args) })
      $global:LASTEXITCODE = 0
      $call = @($args)
      $arg = { param($name) $i = [array]::IndexOf($call, $name); if ($i -ge 0) { $call[$i + 1] } }
      switch ("$($args[0]) $($args[1])") {
        'ecr describe-images' {
          if ((& $arg '--image-ids') -eq "imageDigest=$($s.Digest)") { ConvertTo-Json -InputObject @($s.Tags) }
          else {
            "aws: [ERROR]: An error occurred (ImageNotFoundException) when calling the DescribeImages operation: The image with imageId {imageDigest:'x'} does not exist"
            $global:LASTEXITCODE = 254
          }
        }
        'ecr list-images' { ConvertTo-Json -InputObject @(@($s.Tags) + @($s.OtherTags)) }
        'inspector2 list-coverage' { ConvertTo-Json -InputObject @($s.Coverage) }
        'inspector2 list-findings' { ConvertTo-Json -InputObject @($s.Findings) }
        'ecr batch-get-image' { [pscustomobject] @{ Manifest = $s.Manifest; MediaType = $s.MediaType } | ConvertTo-Json }
        'ecr put-image' {
          $file = (& $arg '--image-manifest') -replace '^file://', ''
          $s.PutManifests.Add([IO.File]::ReadAllText($file))
          if ($s.PutFails) { 'aws: [ERROR]: An error occurred (ImageTagAlreadyExistsException)'; $global:LASTEXITCODE = 254 }
          else { $s.Tags.Add((& $arg '--image-tag')); '{}' }
        }
        default { throw "promote.ps1 made an unexpected aws call: aws $args" }
      }
    }
  }

  AfterEach {
    foreach ($name in $savedEnv.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnv[$name]) }
    # Function:\ without global: is the form that removes it from inside a test.
    Remove-Item Function:\aws -ErrorAction SilentlyContinue
    Remove-Variable -Scope Global -Name PromoteStub -ErrorAction SilentlyContinue
  }

  Context 'before it calls AWS' {
    It 'refuses a repository that isn''t one of the project''s' {
      $r = Invoke-Promote @{ Repository = 'someone-elses-repo' }
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'claude-gateway-token-refresher'
      $global:PromoteStub.Calls.Count | Should -Be 0
    }

    It 'refuses a digest that isn''t sha256 and 64 hex characters' {
      $r = Invoke-Promote @{ Digest = 'sha256:abc' }
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'sha256'
      $global:PromoteStub.Calls.Count | Should -Be 0
    }
  }

  Context 'the scan' {
    It 'refuses a digest that isn''t in the repository' {
      $global:PromoteStub.Digest = 'sha256:' + ('cd' * 32)
      $r = Invoke-Promote
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match ([regex]::Escape($digest))
      Get-AwsCall 'put-image' | Should -BeNullOrEmpty
    }

    It 'asks Inspector about this digest in this repository, and for every active Critical, High, and untriaged finding' {
      # A filter that matched nothing would let any image through, so it's checked exactly.
      $null = Invoke-Promote
      $coverage = (Get-ArgValue (Get-AwsCall 'list-coverage')[0] '--filter-criteria') | ConvertFrom-Json
      $coverage.resourceId | Should -HaveCount 1
      $coverage.resourceId[0].comparison | Should -Be 'EQUALS'
      $coverage.resourceId[0].value | Should -Be $resource

      $f = (Get-ArgValue (Get-AwsCall 'list-findings')[0] '--filter-criteria') | ConvertFrom-Json
      ($f.ecrImageHash | ForEach-Object { "$($_.comparison) $($_.value)" }) | Should -Be "EQUALS $digest"
      ($f.ecrImageRepositoryName | ForEach-Object { "$($_.comparison) $($_.value)" }) | Should -Be "EQUALS $repo"
      ($f.findingStatus | ForEach-Object { "$($_.comparison) $($_.value)" }) | Should -Be 'EQUALS ACTIVE'
      @($f.severity | ForEach-Object { "$($_.comparison) $($_.value)" } | Sort-Object) | Should -Be 'EQUALS CRITICAL', 'EQUALS HIGH', 'EQUALS UNTRIAGED'
      @($f.PSObject.Properties.Name | Sort-Object) | Should -Be 'ecrImageHash', 'ecrImageRepositoryName', 'findingStatus', 'severity'
    }

    It 'refuses when Inspector has no scan record for the digest' {
      $global:PromoteStub.Coverage = @()
      $r = Invoke-Promote
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'scan'
      Get-AwsCall 'put-image' | Should -BeNullOrEmpty
    }

    It 'refuses while the scan is <Code> with reason <Reason>' -ForEach @(
      @{ Code = 'ACTIVE'; Reason = 'PENDING_INITIAL_SCAN' }
      @{ Code = 'ACTIVE'; Reason = 'SCAN_IN_PROGRESS' }
      @{ Code = 'INACTIVE'; Reason = 'SCAN_ELIGIBILITY_EXPIRED' }
      @{ Code = 'INACTIVE'; Reason = 'IMAGE_ARCHIVED' }
    ) {
      $global:PromoteStub.Coverage = @([pscustomobject] @{ statusCode = $Code; reason = $Reason })
      $r = Invoke-Promote
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match $Reason
      Get-AwsCall 'list-findings' | Should -BeNullOrEmpty -Because 'an inactive scan''s findings are closed, so they prove nothing'
      Get-AwsCall 'put-image' | Should -BeNullOrEmpty
    }

    It 'says to rebuild an image whose monitoring has expired' {
      $global:PromoteStub.Coverage = @([pscustomobject] @{ statusCode = 'INACTIVE'; reason = 'SCAN_ELIGIBILITY_EXPIRED' })
      (Invoke-Promote).Output | Should -Match 'rebuild'
    }
  }

  Context 'findings' {
    It 'refuses and lists each active Critical or High finding, with its ID, severity, and vulnerability' {
      $global:PromoteStub.Findings = @(
        New-Finding 'f00d0001' 'CRITICAL' 'CVE-2026-1111'
        New-Finding 'f00d0002' 'HIGH' 'CVE-2026-2222'
      )
      $r = Invoke-Promote
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'f00d0001.*CRITICAL.*CVE-2026-1111'
      $r.Output | Should -Match 'f00d0002.*HIGH.*CVE-2026-2222'
      Get-AwsCall 'put-image' | Should -BeNullOrEmpty
    }

    It 'continues when each finding is passed with -AcceptFinding and has an exception that expires <When>' -ForEach @(
      @{ When = 'today'; Days = 0 }
      @{ When = 'in 30 days'; Days = 30 }
    ) {
      $global:PromoteStub.Findings = @(New-Finding 'f00d0001' 'CRITICAL'; New-Finding 'f00d0002' 'HIGH')
      $r = Invoke-Promote @{ AcceptFinding = 'f00d0001', 'f00d0002' } -Changelog @(
        '# Changelog', (Get-ExceptionLine 'f00d0001' $Days), (Get-ExceptionLine 'f00d0002' $Days))
      $r.ExitCode | Should -Be 0 -Because $r.Output
      Get-AwsCall 'put-image' | Should -HaveCount 1
    }

    # Every reason a finding can be refused is tested in Findings.tests.ps1. These check
    # the script reads CHANGELOG.md and prints the reason.
    It 'refuses a finding passed with -AcceptFinding whose exception is <Case>' -ForEach @(
      @{ Case = 'missing'; DaysLeft = @(); Says = 'no exception' }
      @{ Case = 'expired'; DaysLeft = @(-1); Says = 'expired' }
    ) {
      $global:PromoteStub.Findings = @(New-Finding 'f00d0001')
      $lines = foreach ($d in $DaysLeft) { Get-ExceptionLine 'f00d0001' $d }
      $r = Invoke-Promote @{ AcceptFinding = 'f00d0001' } -Changelog (@('# Changelog') + $lines)
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match "f00d0001.*$Says"
      Get-AwsCall 'put-image' | Should -BeNullOrEmpty
    }

    It 'refuses a finding that has a current exception but isn''t passed with -AcceptFinding' {
      $global:PromoteStub.Findings = @(New-Finding 'f00d0001')
      $r = Invoke-Promote -Changelog @('# Changelog', (Get-ExceptionLine 'f00d0001' 30))
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'f00d0001.*AcceptFinding'
      Get-AwsCall 'put-image' | Should -BeNullOrEmpty
    }

    It 'refuses when only some findings are accepted, and names only the others' {
      $global:PromoteStub.Findings = @(New-Finding 'f00d0001'; New-Finding 'f00d0002' 'HIGH' 'CVE-2026-2222')
      $r = Invoke-Promote @{ AcceptFinding = 'f00d0001' } -Changelog @('# Changelog', (Get-ExceptionLine 'f00d0001' 30))
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'f00d0002'
      $r.Output | Should -Not -Match 'f00d0001.*(no exception|expired|AcceptFinding)'
    }

    It 'warns about untriaged findings without refusing' {
      $global:PromoteStub.Findings = @(New-Finding 'f00d0009' 'UNTRIAGED' 'CVE-2026-9999')
      $r = Invoke-Promote
      $r.ExitCode | Should -Be 0 -Because $r.Output
      $r.Output | Should -Match 'WARN.*f00d0009.*UNTRIAGED.*CVE-2026-9999'
      Get-AwsCall 'put-image' | Should -HaveCount 1
    }
  }

  Context 'tagging' {
    It 'adds prod-yyyymmdd-n, with today''s date and the next free n, to the same digest, and changes no other tag' {
      $global:PromoteStub.OtherTags = @("prod-$today-1", "prod-$today-3", 'prod-20261101-7', '2.41.1-20261126-1')
      $tagsBefore = @($global:PromoteStub.Tags)
      $r = Invoke-Promote
      $r.ExitCode | Should -Be 0 -Because $r.Output

      $put = Get-AwsCall 'put-image'
      $put | Should -HaveCount 1
      Get-ArgValue $put[0] '--repository-name' | Should -Be $repo
      Get-ArgValue $put[0] '--image-tag' | Should -Be "prod-$today-4"
      Get-ArgValue $put[0] '--image-digest' | Should -Be $digest -Because 'ECR then refuses the tag unless the manifest is this digest''s'
      Get-ArgValue $put[0] '--image-manifest-media-type' | Should -Be $global:PromoteStub.MediaType
      $global:PromoteStub.PutManifests[0] | Should -BeExactly $global:PromoteStub.Manifest -Because 'the manifest must be passed byte for byte'
      Test-Path ((Get-ArgValue $put[0] '--image-manifest') -replace '^file://', '') | Should -BeFalse -Because 'the manifest file is temporary'

      @($global:PromoteStub.Tags) | Should -Be (@($tagsBefore) + "prod-$today-4")
      $r.Output | Should -Match "prod-$today-4"
    }

    It 'adds no tag to a digest that already has a prod-* tag, after checking it again' {
      $global:PromoteStub.Tags.Add('prod-20261120-1')
      $r = Invoke-Promote
      $r.ExitCode | Should -Be 0 -Because $r.Output
      $r.Output | Should -Match 'prod-20261120-1'
      Get-AwsCall 'list-findings' | Should -HaveCount 1
      Get-AwsCall 'put-image' | Should -BeNullOrEmpty
    }

    It 'still refuses a digest that already has a prod-* tag when it has a blocking finding' {
      $global:PromoteStub.Tags.Add('prod-20261120-1')
      $global:PromoteStub.Findings = @(New-Finding 'f00d0001')
      (Invoke-Promote).ExitCode | Should -Be 1
    }

    It 'checks everything but adds no tag with -WhatIf' {
      $r = Invoke-Promote @{ WhatIf = $true }
      $r.ExitCode | Should -Be 0 -Because $r.Output
      Get-AwsCall 'list-findings' | Should -HaveCount 1
      Get-AwsCall 'put-image' | Should -BeNullOrEmpty
      $r.Output | Should -Match "prod-$today-1"
    }

    It 'fails when ECR refuses the tag' {
      $global:PromoteStub.PutFails = $true
      $r = Invoke-Promote
      $r.ExitCode | Should -Be 1 -Because $r.Output
      $r.Output | Should -Match 'ImageTagAlreadyExists'
    }
  }
}
