# Checks config/settings.yaml before anyone applies Terraform with it.
#
#   1. No key looks like a secret. Secrets live only in AWS Secrets Manager.
#   2. Format and consistency checks, run by Terraform (validate/main.tf) so the file is
#      read by the same YAML parser the stacks use. Terraform must be installed.
#   3. Values still set to null are listed as pending. They don't fail the check, but a
#      stack that needs one refuses to apply until it's set.
#
# Usage:  .\config\validate.ps1              checks config/settings.yaml
#         .\config\validate.ps1 -Path <file> checks another copy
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
$init = terraform "-chdir=$tfDir" init -input=false -backend=false -no-color 2>&1
if ($LASTEXITCODE -ne 0) {
  'FAIL terraform init:'
  $init | ForEach-Object { "  $_" }
  exit 1
}
$plan = terraform "-chdir=$tfDir" plan -input=false -lock=false -refresh=false -no-color $settingsVar 2>&1
if ($LASTEXITCODE -ne 0) {
  'FAIL format checks:'
  $plan | ForEach-Object { "$_" } |
    Where-Object { $_ -match 'Error:|must|Not valid|outside|Overlapping|needs|Unsupported|Invalid' } |
    ForEach-Object { '  ' + ($_ -replace '^[\s\u2502\u2577\u2575]+', '').Trim() } |
    Select-Object -Unique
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

if ($failed) { exit 1 }
'settings.yaml is valid.'
exit 0
