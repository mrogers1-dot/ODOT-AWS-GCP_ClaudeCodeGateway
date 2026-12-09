# Tests for images/gateway/Release.psm1 (task 8.1): checking a Claude Code release's
# GPG-signed manifest and the files it lists. They run offline, on a real release's
# manifest and signature in tests/fixture-release, and need gpg: on PATH, or Git for
# Windows' copy.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot 'Release.psm1') -Force
  $script:key = Join-Path $PSScriptRoot 'claude-code.asc'
  $script:release = Join-Path $PSScriptRoot 'tests\fixture-release\2.1.332'
  $script:manifest = Join-Path $release 'manifest.json'
  $script:signature = Join-Path $release 'manifest.json.sig'
}

Describe 'Test-ManifestSignature' {
  It 'accepts a release manifest signed by Anthropic''s release key' {
    $r = Test-ManifestSignature -ManifestPath $manifest -SignaturePath $signature -KeyPath $key
    $r.Valid | Should -BeTrue -Because $r.Detail
    $r.Detail | Should -Match '31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE'
  }

  It 'rejects a manifest with one byte changed, and says why' {
    $bytes = [IO.File]::ReadAllBytes($manifest)
    $bytes[100] = $bytes[100] -bxor 1
    $tampered = Join-Path $TestDrive 'manifest.json'
    [IO.File]::WriteAllBytes($tampered, $bytes)
    $r = Test-ManifestSignature -ManifestPath $tampered -SignaturePath $signature -KeyPath $key
    $r.Valid | Should -BeFalse
    $r.Detail | Should -Match 'BADSIG'
  }

  It 'rejects a good signature by a key other than the pinned one' {
    $r = Test-ManifestSignature -ManifestPath $manifest -SignaturePath $signature -KeyPath $key -Fingerprint ('0' * 40)
    $r.Valid | Should -BeFalse
    $r.Detail | Should -Match 'VALIDSIG 31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE'
  }
}

Describe 'Get-ReleasePlatform' {
  It 'reads a platform''s checksum and size from the manifest' {
    $p = Get-ReleasePlatform -ManifestPath $manifest -Platform 'linux-x64'
    $p.Version | Should -Be '2.1.332'
    $p.Checksum | Should -Be 'a2df1f41bb00250992926420d0063f89b127cb81abdd284dbefb80c50ff1d026'
    $p.Size | Should -BeGreaterThan 100MB
  }
}
