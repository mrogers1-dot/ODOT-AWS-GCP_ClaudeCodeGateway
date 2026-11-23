# Renders a Mermaid (.mmd) file to PDF and PNG with headless Microsoft Edge.
# Mermaid is loaded from the jsDelivr CDN at render time; nothing is installed.
#
# Usage: .\export-pdf.ps1 -Source .\network-topology-option1.mmd -Title "..." -Subtitle "..." [-Orientation portrait|landscape]
param(
  [Parameter(Mandatory)] [string] $Source,
  [Parameter(Mandatory)] [string] $Title,
  [string] $Subtitle = '',
  [ValidateSet('portrait', 'landscape')] [string] $Orientation = 'portrait'
)

# The PNG window is the letter page at 96 px/in, captured at 2x, so the PNG matches the PDF layout.
if ($Orientation -eq 'portrait') {
  $pageSize = '8.5in 11in'; $maxHeight = '9.1in'; $window = '816,1056'
} else {
  $pageSize = '11in 8.5in'; $maxHeight = '6.6in'; $window = '1056,816'
}

$ErrorActionPreference = 'Stop'

$edge = @(
  "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe",
  "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe"
) | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $edge) { throw 'Microsoft Edge was not found.' }

$sourcePath = (Resolve-Path $Source).Path
$base = [IO.Path]::ChangeExtension($sourcePath, $null).TrimEnd('.')
$html = "$base.html"
$pdf = "$base.pdf"
$png = "$base.png"

$diagram = Get-Content -Raw -Path $sourcePath
if ($diagram -match '</script') { throw 'The diagram source must not contain "</script".' }

$encode = { param($s) [System.Net.WebUtility]::HtmlEncode($s) }

@"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>$(& $encode $Title)</title>
<style>
  @page { size: $pageSize; margin: 0.4in; }
  html, body { margin: 0; font-family: "Segoe UI", Arial, sans-serif; color: #1a1a1a; }
  @media screen { body { padding: 0.4in; } }
  h1 { font-size: 16pt; margin: 0 0 4pt 0; }
  p.sub { font-size: 9pt; margin: 0 0 10pt 0; color: #444; }
  #diagram svg { width: 100%; height: auto; max-width: none !important; max-height: $maxHeight; }
</style>
<script src="https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.min.js"></script>
</head>
<body>
<h1>$(& $encode $Title)</h1>
<p class="sub">$(& $encode $Subtitle)</p>
<div id="diagram"></div>
<script id="src" type="text/plain">
$diagram
</script>
<script>
  mermaid.initialize({ startOnLoad: false, theme: 'default', securityLevel: 'strict' });
  mermaid.render('topology', document.getElementById('src').textContent)
    .then(function (r) { document.getElementById('diagram').innerHTML = r.svg; })
    .catch(function (e) { document.getElementById('diagram').textContent = 'Render failed: ' + e; });
</script>
</body>
</html>
"@ | Set-Content -Path $html -Encoding utf8

$url = ([Uri]$html).AbsoluteUri
$started = Get-Date

# Each Edge run gets its own profile folder and is waited on. Reusing one folder made
# the second run hand off to the still-closing first one and exit without writing.
function Invoke-HeadlessEdge([string[]] $EdgeArgs, [string] $Output) {
  $profileDir = Join-Path $env:TEMP ("edge-mermaid-export-{0}-{1}" -f $PID, [guid]::NewGuid().ToString('N'))
  $all = @('--headless=new', '--disable-gpu', "--user-data-dir=$profileDir", '--virtual-time-budget=20000') + $EdgeArgs + @($url)
  $quoted = $all | ForEach-Object { if ($_ -match '\s') { '"{0}"' -f $_ } else { $_ } }
  $null = Start-Process -FilePath $edge -ArgumentList $quoted -PassThru -WindowStyle Hidden

  # Edge's launcher process exits before its child process finishes writing, so wait for
  # the output file itself: newer than this run and the same size on two checks in a row.
  $deadline = (Get-Date).AddSeconds(120)
  $lastSize = -1
  while ($true) {
    Start-Sleep -Milliseconds 750
    $item = Get-Item $Output -ErrorAction SilentlyContinue
    if ($item -and $item.LastWriteTime -ge $started -and $item.Length -gt 0) {
      if ($item.Length -eq $lastSize) { break }
      $lastSize = $item.Length
    }
    if ((Get-Date) -gt $deadline) { throw "Edge did not write a new $Output within 120 seconds" }
  }

  # The child process may still hold the profile folder briefly.
  for ($i = 0; $i -lt 20 -and (Test-Path $profileDir); $i++) {
    Remove-Item -Recurse -Force $profileDir -ErrorAction SilentlyContinue
    if (Test-Path $profileDir) { Start-Sleep -Milliseconds 500 }
  }
}

Invoke-HeadlessEdge @('--no-pdf-header-footer', '--print-to-pdf-no-header', "--print-to-pdf=$pdf") $pdf
Invoke-HeadlessEdge @("--window-size=$window", '--force-device-scale-factor=2', '--hide-scrollbars', "--screenshot=$png") $png

foreach ($f in $pdf, $png) {
  '{0}  {1:N0} bytes  {2:HH:mm:ss}' -f $f, (Get-Item $f).Length, (Get-Item $f).LastWriteTime
}
if (Test-Path $pdf) {
  $raw = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($pdf))
  'PDF pages: {0}' -f ([regex]::Matches($raw, '/Type\s*/Page(?!s)')).Count
}
