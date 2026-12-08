# Checks config/settings.yaml before anyone applies Terraform with it.
#
#   1. No key looks like a secret. Secrets live only in AWS Secrets Manager.
#   2. Format and consistency checks, run by Terraform (validate/main.tf) so the file is
#      read by the same YAML parser the stacks use. Terraform must be installed.
#   3. Values still set to null are listed as pending. They don't fail the check, but a
#      stack that needs one refuses to apply until it's set.
#
# The format checks also cover task 11's managed-settings.yaml, next to the settings file,
# once it exists: every model in its policies is Claude 4.7 or later (Requirement 5.8); its
# last policy, and only that one, is a match: {} catch-all that sets
# enforceAvailableModels: true (Requirements 5.10 and 5.12); and, when
# managed-settings.gcp-build.yaml, the GCP build's managed block copied unchanged, has no
# catch-all, the added one sets nothing more (Requirement 5.13). Until it exists, it's
# listed as pending.
#
# Usage:  .\config\validate.ps1              checks config/settings.yaml
#         .\config\validate.ps1 -Path <file> checks another copy, and the managed settings
#                                            next to it
# Exit code 0 means the file is valid; 1 means at least one check failed.
param(
  [string] $Path = (Join-Path $PSScriptRoot 'settings.yaml')
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path $Path)) {
  "FAIL settings file not found: $Path"
  exit 1
}
$full = (Resolve-Path $Path).Path
$failed = $false

# 1. Secrets never belong in this file.
$secretKeys = @(Select-String -Path $full -Pattern '^\s*[\w-]*(password|secret|token|private_key|api_key)[\w-]*\s*:')
if ($secretKeys.Count -gt 0) {
  foreach ($m in $secretKeys) {
    "FAIL line $($m.LineNumber): '$($m.Line.Trim())' looks like a secret. Secrets go in AWS Secrets Manager, never in this file."
  }
  $failed = $true
} else {
  'PASS no secret-like keys'
}

# 2. Format and consistency checks through Terraform.
$tfDir = Join-Path $PSScriptRoot 'validate'
$settingsVar = '-var=settings_path=' + ($full -replace '\\', '/')
# Task 11's managed settings, and the GCP build's managed block they came from, next to the
# settings file.
$managedPath = Join-Path (Split-Path $full) 'managed-settings.yaml'
$gcpBuildPath = Join-Path (Split-Path $full) 'managed-settings.gcp-build.yaml'
$managedVars = @(if (Test-Path $managedPath) {
    '-var=managed_settings_path=' + ($managedPath -replace '\\', '/')
    '-var=gcp_build_managed_settings_path=' + ($gcpBuildPath -replace '\\', '/')
  })
$init = terraform "-chdir=$tfDir" init -input=false -backend=false -no-color 2>&1
if ($LASTEXITCODE -ne 0) {
  'FAIL terraform init:'
  $init | ForEach-Object { "  $_" }
  exit 1
}
# JSON output gives each error's message whole; the text output wraps long ones.
$plan = terraform "-chdir=$tfDir" plan -json -input=false -lock=false -refresh=false $settingsVar @managedVars 2>&1
if ($LASTEXITCODE -ne 0) {
  'FAIL format checks:'
  $errors = @($plan | ForEach-Object { try { "$_" | ConvertFrom-Json -ErrorAction Stop } catch { } } |
      Where-Object { $_.type -eq 'diagnostic' -and $_.diagnostic.severity -eq 'error' } | ForEach-Object diagnostic)
  # A failed check's summary is only "...precondition failed"; its message is the detail.
  if ($errors.Count -gt 0) {
    $errors | ForEach-Object { '  ' + $(if ($_.summary -match 'precondition failed') { $_.detail } else { "$($_.summary): $($_.detail)" }) } | Select-Object -Unique
  } else {
    $plan | ForEach-Object { "  $_" }
  }
  $failed = $true
} else {
  'PASS format checks'
}

# 3. Pending values.
$pending = @(Select-String -Path $full -Pattern '^\s*[^#\s][^:]*:\s*null\b')
if ($pending.Count -gt 0) {
  "PENDING $($pending.Count) values are still null:"
  foreach ($m in $pending) { '  line {0,3}: {1}' -f $m.LineNumber, $m.Line.Trim() }
}
if (-not (Test-Path $managedPath)) {
  "PENDING managed-settings.yaml doesn't exist yet. Task 11 copies the GCP build's managed block into managed-settings.gcp-build.yaml, unchanged, and into managed-settings.yaml with its changes (G8)."
}

if ($failed) { exit 1 }
'settings.yaml is valid.'
exit 0
