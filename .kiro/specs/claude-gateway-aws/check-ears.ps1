# Checks that every acceptance criterion in requirements.md uses an EARS pattern:
#   THE <system> SHALL ...                 (ubiquitous)
#   WHEN <trigger> THEN THE ... SHALL ...  (event-driven)
#   WHILE <state>, THE ... SHALL ...       (state-driven)
#   IF <condition> THEN THE ... SHALL ...  (unwanted behavior)
#   WHERE <feature or scope>, THE ... SHALL ...
# Also prints the criterion count per requirement, so a rewrite can be checked for
# dropped or renumbered criteria.
#
# Usage: .\check-ears.ps1 [-Path requirements.md] [-ExpectCounts "1=6,2=7,..."]
# Exit code 0 when every criterion passes (and counts match, if given), otherwise 1.
param(
  [string] $Path = (Join-Path $PSScriptRoot 'requirements.md'),
  [string] $ExpectCounts = ''
)

$lines = Get-Content -Encoding utf8 $Path
$req = ''
$inCriteria = $false
$counts = [ordered]@{}
$failures = @()

foreach ($line in $lines) {
  if ($line -match '^### Requirement (\d+)') { $req = $Matches[1]; $inCriteria = $false; $counts[$req] = 0; continue }
  if ($line -match '^#### Acceptance Criteria') { $inCriteria = $true; continue }
  if ($line -match '^## ') { $inCriteria = $false; continue }
  if (-not $inCriteria -or $line -notmatch '^(\d+)\. (.*)$') { continue }

  $id = "$req.$($Matches[1])"
  $text = $Matches[2]
  $counts[$req]++
  $problems = @()
  if ($text -notmatch '^(THE |WHEN |WHILE |IF |WHERE )') { $problems += 'does not start with THE, WHEN, WHILE, IF, or WHERE' }
  if ($text -notmatch '\bSHALL\b') { $problems += 'has no SHALL' }
  if ($text -match '^(WHEN|IF) ' -and $text -notmatch '\bTHEN\b') { $problems += 'WHEN or IF without THEN' }
  if ($text -match '^(WHILE|WHERE) ' -and $text -notmatch '^(WHILE|WHERE) [^,]+, ') { $problems += 'WHILE or WHERE clause not followed by a comma' }
  if ($problems) { $failures += '{0,6}  {1}: {2}' -f $id, ($problems -join '; '), $text.Substring(0, [Math]::Min(80, $text.Length)) }
}

$total = ($counts.Values | Measure-Object -Sum).Sum
"criteria: $total"
"per requirement: " + (($counts.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ',')

$countMismatch = $false
if ($ExpectCounts) {
  $actual = ($counts.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ','
  if ($actual -ne $ExpectCounts) { "FAIL counts changed. Expected $ExpectCounts"; $countMismatch = $true } else { 'PASS counts unchanged' }
}

if ($failures) {
  "FAIL $($failures.Count) criteria not in EARS form:"
  $failures
  exit 1
}
if ($countMismatch) { exit 1 }
'PASS every criterion is in EARS form'
exit 0
