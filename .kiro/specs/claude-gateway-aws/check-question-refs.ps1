# Checks that open-question references (G1, N3, U2, ...) across the project point at
# questions that are still open in requirements.md.
#
# Checked files: requirements.md, design.md, tasks.md, README.md, config/settings.yaml,
# diagrams/*.mmd, and docs/*.md once that folder exists.
#
# Open questions are the rows of the tables under "## Open questions" in requirements.md.
# Lines that say a question was answered ("answer", "answers", "answered") are allowed to
# name it. CHANGELOG.md is history and isn't checked.
#
# Usage: .\check-question-refs.ps1 [-ExpectOpen "G1,...,N3,U2,U3"]
# Exit code 0 when every reference is to an open question (and the open set matches
# -ExpectOpen, if given), otherwise 1.
param(
  [string] $ExpectOpen = ''
)

$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$reqPath = Join-Path $PSScriptRoot 'requirements.md'
$req = Get-Content -Encoding utf8 $reqPath

$openStart = [Array]::FindIndex($req, [Predicate[string]] { param($l) $l -eq '## Open questions' })
if ($openStart -lt 0) { 'FAIL requirements.md has no "## Open questions" section'; exit 1 }
$open = @($req[$openStart..($req.Count - 1)] | Where-Object { $_ -match '^\| ([GNU]\d+) \|' } | ForEach-Object { $Matches[1] })
"open questions: $($open -join ',')"

$failed = $false
if ($ExpectOpen) {
  $expected = ($ExpectOpen -split ',' | ForEach-Object { $_.Trim() } | Sort-Object) -join ','
  $actual = ($open | Sort-Object) -join ','
  if ($expected -ne $actual) { "FAIL open questions are $actual, expected $expected"; $failed = $true } else { 'PASS open questions match' }
}

$files = @(
  $reqPath,
  (Join-Path $PSScriptRoot 'design.md'),
  (Join-Path $PSScriptRoot 'tasks.md'),
  (Join-Path $root 'README.md'),
  (Join-Path $root 'config\settings.yaml')
) + @(Get-ChildItem (Join-Path $root 'diagrams') -Filter *.mmd | ForEach-Object { $_.FullName }) +
  @(Get-ChildItem (Join-Path $root 'docs') -Filter *.md -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
$files = @($files | Where-Object { Test-Path $_ })

$stale = @()
foreach ($file in $files) {
  # @() keeps a one-line file an array, so $lines[$i] is a line and not a character.
  $lines = @(Get-Content -Encoding utf8 $file)
  for ($i = 0; $i -lt $lines.Count; $i++) {
    $line = $lines[$i]
    if ($file -eq $reqPath -and $i -ge $openStart -and $line -match '^\| [GNU]\d+ \|') { continue }
    if ($line -match '(?i)\banswer') { continue }
    foreach ($m in [regex]::Matches($line, '(?<![\w-])([GNU]\d+)(?![\w.])')) {
      if ($open -notcontains $m.Value) {
        $stale += '{0}:{1}: {2} is not an open question' -f (Split-Path $file -Leaf), ($i + 1), $m.Value
      }
    }
  }
}

if ($stale) {
  "FAIL $($stale.Count) references to questions that aren't open:"
  $stale
  $failed = $true
} else {
  'PASS every question reference is to an open question'
}

if ($failed) { exit 1 }
exit 0
