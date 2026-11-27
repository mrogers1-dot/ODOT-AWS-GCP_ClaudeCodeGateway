# Tests for images/ImageTags.psm1, which the build and promotion scripts use to number
# image tags. Run with .\test.ps1 at the repository root.

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot 'ImageTags.psm1') -Force
}

Describe 'Get-NextImageTag' {
  It 'starts at 1 when no tag has the prefix' {
    Get-NextImageTag -Prefix '2.41.1-20261127' -ExistingTags @() | Should -Be '2.41.1-20261127-1'
    Get-NextImageTag -Prefix '2.41.1-20261127' -ExistingTags $null | Should -Be '2.41.1-20261127-1'
  }

  It 'takes the number after the highest one, compared as numbers' {
    Get-NextImageTag -Prefix 'prod-20261127' -ExistingTags 'prod-20261127-1', 'prod-20261127-10', 'prod-20261127-9' |
      Should -Be 'prod-20261127-11'
  }

  It 'ignores tags that only look like the prefix' {
    $tags = @(
      'prod-20261127-4'        # another prefix
      '2.41.1-20261126-5'      # another day
      '2.41.1-20261127-2b'     # not a number
      'a2.41.1-20261127-7'     # text before the prefix
      '2x41x1-20261127-8'      # dots are literal, not wildcards
      '2.41.1-20261127-'       # no number
    )
    Get-NextImageTag -Prefix '2.41.1-20261127' -ExistingTags $tags | Should -Be '2.41.1-20261127-1'
  }
}
