# Checks a Claude Code release before images/gateway/build.ps1 puts it in the gateway
# image (design: Container images). Each release publishes manifest.json, with every
# platform binary's SHA-256 checksum, and a detached GPG signature, manifest.json.sig.
# Verifying the signature with Anthropic's release key verifies every checksum the
# manifest lists (Claude Code docs, Setup: Binary integrity and code signing).

# Anthropic's release signing key, "Anthropic Claude Code Release Signing
# <security@anthropic.com>", as Claude Code's setup docs publish its fingerprint. The key
# itself is images/gateway/claude-code.asc, committed, so a build never trusts a key it
# downloaded.
$script:ReleaseKeyFingerprint = '31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE'

# gpg on PATH, or Git for Windows' copy.
function Get-GpgPath {
  $onPath = Get-Command gpg -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($onPath) { return $onPath.Source }
  $git = Join-Path $env:ProgramFiles 'Git\usr\bin\gpg.exe'
  if (Test-Path $git) { return $git }
  throw 'gpg wasn''t found. Install Git for Windows, which includes it, or put gpg on PATH.'
}

# A path in the form $Gpg reads. Git for Windows' gpg is an MSYS program, which reads
# C:\x\y as a relative path, so it gets /c/x/y.
function ConvertTo-GpgPath([string] $Path, [string] $Gpg) {
  $full = [IO.Path]::GetFullPath($Path)
  if ($Gpg -notmatch '[\\/]usr[\\/]bin[\\/]gpg(\.exe)?$' -or $full -notmatch '^[A-Za-z]:') { return $full }
  '/' + $full.Substring(0, 1).ToLowerInvariant() + ($full.Substring(2) -replace '\\', '/')
}

# Whether $SignaturePath is a good signature over $ManifestPath by the key in $KeyPath
# whose primary fingerprint is $Fingerprint. gpg runs with a throwaway keyring holding
# only that key. Returns Valid and Detail, which says why when it's not valid.
function Test-ManifestSignature {
  param(
    [Parameter(Mandatory)] [string] $ManifestPath,
    [Parameter(Mandatory)] [string] $SignaturePath,
    [Parameter(Mandatory)] [string] $KeyPath,
    [string] $Fingerprint = $script:ReleaseKeyFingerprint
  )
  $gpg = Get-GpgPath
  # Checking a signature needs no gpg-agent, so gpg starts none (--no-autostart).
  $keyring = Join-Path ([IO.Path]::GetTempPath()) "crg-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
  $common = @('--batch', '--no-autostart', '--status-fd', '1')
  try {
    New-Item -ItemType Directory $keyring | Out-Null
    $homedir = ConvertTo-GpgPath $keyring $gpg
    $import = @(& $gpg @common --homedir $homedir --import (ConvertTo-GpgPath $KeyPath $gpg) 2>&1)
    if (-not ($import -match '^\[GNUPG:\] IMPORT_OK ')) { return [pscustomobject] @{ Valid = $false; Detail = "gpg couldn't import $KeyPath`: $($import -join ' ')" } }
    $status = @(& $gpg @common --homedir $homedir --verify (ConvertTo-GpgPath $SignaturePath $gpg) (ConvertTo-GpgPath $ManifestPath $gpg) 2>$null)
    $verified = $LASTEXITCODE -eq 0
    # VALIDSIG's last field is the signing key's primary fingerprint.
    $valid = @($status | Where-Object { $_ -match '^\[GNUPG:\] VALIDSIG ' } | ForEach-Object { (-split $_)[-1] })
    if ($verified -and @($status -match '^\[GNUPG:\] GOODSIG ').Count -gt 0 -and $valid -contains $Fingerprint) {
      return [pscustomobject] @{ Valid = $true; Detail = "good signature by $Fingerprint" }
    }
    $why = @($status | Where-Object { $_ -match '^\[GNUPG:\] (BADSIG|ERRSIG|NO_PUBKEY|EXPKEYSIG|REVKEYSIG|VALIDSIG) ' } | ForEach-Object { $_ -replace '^\[GNUPG:\] ', '' })
    [pscustomobject] @{ Valid = $false; Detail = "not a good signature by $Fingerprint$(if ($why) { ": $($why -join '; ')" })" }
  } finally {
    Remove-Item -Recurse -Force $keyring -ErrorAction SilentlyContinue
  }
}

# Saves $BaseUrl/$RelativePath to $Destination. A file: base URL, which the tests use,
# copies from a local folder laid out like the release bucket.
function Save-ReleaseFile([Parameter(Mandatory)] [string] $BaseUrl, [Parameter(Mandatory)] [string] $RelativePath, [Parameter(Mandatory)] [string] $Destination) {
  $base = [uri] ($BaseUrl.TrimEnd('/') + '/')
  $source = [uri]::new($base, $RelativePath)
  if ($source.IsFile) { Copy-Item -LiteralPath $source.LocalPath -Destination $Destination; return }
  Invoke-WebRequest -Uri $source -OutFile $Destination -UseBasicParsing
}

# The release's version and one platform's checksum and size, from manifest.json. Throws
# when the manifest doesn't list the platform with a SHA-256 checksum.
function Get-ReleasePlatform([Parameter(Mandatory)] [string] $ManifestPath, [Parameter(Mandatory)] [string] $Platform) {
  $m = Get-Content -Raw $ManifestPath | ConvertFrom-Json
  $p = $m.platforms.$Platform
  if (-not $p -or "$($p.checksum)" -notmatch '^[0-9a-f]{64}$') { throw "manifest.json for $($m.version) lists no $Platform binary with a SHA-256 checksum." }
  [pscustomobject] @{ Version = "$($m.version)"; Checksum = "$($p.checksum)"; Size = [long] $p.size }
}

Export-ModuleMember -Function Get-GpgPath, Test-ManifestSignature, Save-ReleaseFile, Get-ReleasePlatform
