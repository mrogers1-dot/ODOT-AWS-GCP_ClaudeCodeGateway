# Checks that tasks.md covers requirements.md:
#   - every acceptance criterion (for example 3.11) is named on at least one task's
#     "_Requirements: ..._" line
#   - every criterion a task names exists in requirements.md
#   - each "_Requirements:" line is a plain comma-separated list (no ranges such as
#     5.10-5.13, which would hide the criteria in between)
#
# Usage: .\check-task-coverage.ps1
# Exit code 0 when every check passes, otherwise 1.
param(
  [string] $RequirementsPath = (Join-Path $PSScriptRoot 'requirements.md'),
  [string] $TasksPath = (Join-Path $PSScriptRoot 'tasks.md')
)
if (-not (Test-Path $TasksPath)) { "FAIL tasks file not found: $TasksPath"; exit 1 }

# Criteria IDs from requirements.md, the same way check-ears.ps1 finds them.
$criteria = [System.Collections.Generic.List[string]]::new()
$req = ''
$inCriteria = $false
foreach ($line in Get-Content -Encoding utf8 $RequirementsPath) {
  if ($line -match '^### Requirement (\d+)') { $req = $Matches[1]; $inCriteria = $false; continue }
  if ($line -match '^#### Acceptance Criteria') { $inCriteria = $true; continue }
  if ($line -match '^## ') { $inCriteria = $false; continue }
  if ($inCriteria -and $line -match '^(\d+)\. ') { $criteria.Add("$req.$($Matches[1])") }
}

# Criteria IDs named by tasks.md.
$named = @{}
$failed = $false
$lineNo = 0
foreach ($line in Get-Content -Encoding utf8 $TasksPath) {
  $lineNo++
  if ($line -notmatch '_Requirements:\s*(.*?)_\s*$') { continue }
  $list = $Matches[1].Trim()
  if ($list -notmatch '^\d+\.\d+(\s*,\s*\d+\.\d+)*$') {
    "FAIL tasks.md:${lineNo}: not a comma-separated list of criteria: $list"
    $failed = $true
    continue
  }
  foreach ($id in ($list -split '\s*,\s*')) {
    if (-not $named.ContainsKey($id)) { $named[$id] = @() }
    $named[$id] += $lineNo
  }
}

$missing = @($criteria | Where-Object { -not $named.ContainsKey($_) })
$unknown = @($named.Keys | Where-Object { $criteria -notcontains $_ } | Sort-Object { [version]$_ })
"criteria: $($criteria.Count), covered by tasks: $($criteria.Count - $missing.Count)"
if ($missing) { "FAIL $($missing.Count) criteria have no task: $($missing -join ', ')"; $failed = $true }
if ($unknown) {
  foreach ($id in $unknown) { "FAIL tasks.md:$($named[$id] -join ','): $id is not a criterion in requirements.md" }
  $failed = $true
}
if ($failed) { exit 1 }
'PASS every criterion has a task, and every task names real criteria'
exit 0
