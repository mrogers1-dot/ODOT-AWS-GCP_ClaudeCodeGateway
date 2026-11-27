# Runs every test in the repository:
#   1. terraform test, with mock providers, in every folder that has a tests/ folder of
#      *.tftest.hcl files. No AWS calls and no credentials.
#   2. Every *.tests.ps1 file, with Pester.
#   3. The spec checks in .kiro/specs/claude-gateway-aws.
#
# Pester is loaded from .tools/Modules, which .gitignore excludes, so it doesn't depend on
# whatever Pester is installed for the user or the machine (Windows ships 3.4.0). Save it
# once per clone:
#   Save-Module Pester -RequiredVersion 6.2.0 -Path .tools\Modules -Repository PSGallery
#
# Usage: .\test.ps1
# Exit code 0 when every test passes, otherwise 1.

$ErrorActionPreference = 'Stop'
# Hides progress bars, such as pwsh's "Searching for available modules" while it scans a
# network module path. They aren't test output.
$ProgressPreference = 'SilentlyContinue'
$pesterVersion = '6.2.0'
$root = $PSScriptRoot
# Folders never searched for tests: Git data, Terraform's downloaded providers and modules,
# saved tools, and worktrees (which hold their own copy of every test).
$skip = '(^|[\\/])(\.git|\.terraform|\.tools|\.worktrees)([\\/]|$)'
$failures = [System.Collections.Generic.List[string]]::new()

function Get-RelativePath([string] $Path) { [IO.Path]::GetRelativePath($root, $Path) }

# terraform test in every folder whose tests/ folder holds *.tftest.hcl files. A tests/
# folder with only Pester files, such as infra/tests, isn't a Terraform root.
# Terraform's working files for the tests go in .tools\terraform-test, shared by every
# stack so the AWS provider is downloaded once per clone. The stacks' own .terraform
# folders, which record their S3 backends once applied, aren't read, so the tests need no
# AWS profile or sign-in (see infra/tests/TerraformTest.psm1).
Import-Module (Join-Path $root 'infra\tests\TerraformTest.psm1') -Force
$tfDataDir = Join-Path $root '.tools\terraform-test'
$tfRoots = @(Get-ChildItem $root -Recurse -Directory -Filter tests |
  Where-Object { (Get-RelativePath $_.FullName) -notmatch $skip -and (Get-ChildItem $_.FullName -File -Filter *.tftest.hcl) } |
  ForEach-Object { $_.Parent.FullName } | Sort-Object -Unique)
foreach ($dir in $tfRoots) {
  $name = Get-RelativePath $dir
  "== terraform test: $name"
  $result = Invoke-TerraformTest -Root $dir -DataDir $tfDataDir
  if ($result.Failed -eq 'init') {
    $result.Output | ForEach-Object { "  $_" }
    $failures.Add("terraform init: $name")
    continue
  }
  $result.Output | ForEach-Object { "$_" }
  if ($result.Failed) { $failures.Add("terraform test: $name") }
}

# Every *.tests.ps1 file, with Pester.
$testFiles = @(Get-ChildItem $root -Recurse -File -Filter *.tests.ps1 | Where-Object { (Get-RelativePath $_.FullName) -notmatch $skip })
if ($testFiles.Count -eq 0) {
  '== Pester: no *.tests.ps1 files'
} else {
  "== Pester: $($testFiles.Count) files"
  $pester = Join-Path $root ".tools\Modules\Pester\$pesterVersion\Pester.psd1"
  if (-not (Test-Path $pester)) {
    "  Pester $pesterVersion isn't in .tools\Modules. Save it with:"
    "  Save-Module Pester -RequiredVersion $pesterVersion -Path .tools\Modules -Repository PSGallery"
    $failures.Add("Pester $pesterVersion not found")
  } else {
    Import-Module $pester -Force
    $config = New-PesterConfiguration
    $config.Run.Path = [string[]] $testFiles.FullName
    $config.Run.PassThru = $true
    $result = Invoke-Pester -Configuration $config
    # Skipped tests don't fail the run, but they're listed so they can't go unnoticed. The
    # image tests skip themselves when no Docker engine is running.
    if ($result.SkippedCount -gt 0) {
      "SKIPPED $($result.SkippedCount) tests, which didn't run:"
      $result.Skipped | Group-Object { $_.Block.Name } | ForEach-Object { "  $($_.Count) in '$($_.Name)'" }
    }
    # A file that fails to load counts as a failed file with no failed tests.
    if ($result.Result -ne 'Passed') {
      $failures.Add("Pester: $($result.FailedCount) tests and $($result.FailedContainersCount) files failed")
    }
  }
}

# The spec checks.
$specDir = Join-Path $root '.kiro\specs\claude-gateway-aws'
foreach ($check in 'check-ears.ps1', 'check-question-refs.ps1', 'check-task-coverage.ps1') {
  "== $check"
  try {
    & (Join-Path $specDir $check)
    if ($LASTEXITCODE -ne 0) { $failures.Add($check) }
  } catch {
    "  $_"
    $failures.Add($check)
  }
}

if ($failures.Count -gt 0) {
  "FAIL $($failures.Count) test groups failed:"
  $failures | ForEach-Object { "  $_" }
  exit 1
}
'PASS every test passed'
exit 0
