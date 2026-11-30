# Tests for images/Findings.psm1, the finding check promote.ps1 runs. It makes no AWS call,
# so these tests need no stub. promote.tests.ps1 checks the script uses it.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot 'Findings.psm1') -Force
}

Describe 'Read-FindingException' {
  It 'reads each exception line''s finding ID, expiry date, and reason, indented or not' {
    $changelog = @(
      '# Changelog'
      '- Finding exception: f00d0001, expires 2026-12-31: No fix released; not reachable in this image.'
      '  - Finding exception: f00d0002, expires 2027-01-15: Fixed upstream next month.  '
    ) -join "`r`n"
    $e = @(Read-FindingException $changelog)
    $e | Should -HaveCount 2
    $e[0].Id | Should -Be 'f00d0001'
    $e[0].Date | Should -Be '2026-12-31'
    $e[0].Expires | Should -Be ([datetime] '2026-12-31')
    $e[0].Reason | Should -BeExactly 'No fix released; not reachable in this image.'
    $e[1].Id | Should -Be 'f00d0002'
    $e[1].Reason | Should -BeExactly 'Fixed upstream next month.'
  }
}

Describe 'Resolve-Finding' {
  BeforeAll {
    $script:today = [datetime] '2026-11-30'
    function New-Finding([string] $Id) { [pscustomobject] @{ Id = $Id; Severity = 'CRITICAL'; Vulnerability = 'CVE-2026-0001' } }
    function New-Exception([string] $Id, [string] $Date, [string] $Reason = 'No fix released.') {
      Read-FindingException "- Finding exception: ${Id}, expires ${Date}: $Reason"
    }
  }

  It 'accepts a finding passed with -AcceptFinding whose exception expires <When>' -ForEach @(
    @{ When = 'today'; Date = '2026-11-30' }
    @{ When = 'later'; Date = '2026-12-30' }
  ) {
    $r = @(Resolve-Finding -Finding (New-Finding 'f00d0001') -Exception (New-Exception 'f00d0001' $Date) -AcceptFinding 'f00d0001' -Today $today)
    $r | Should -HaveCount 1
    $r[0].Finding.Id | Should -Be 'f00d0001'
    $r[0].Accepted | Should -BeTrue
    $r[0].Problems | Should -BeNullOrEmpty
    $r[0].ExceptedUntil | Should -Be $Date
  }

  It 'refuses a finding <Case>' -ForEach @(
    @{ Case = 'passed with -AcceptFinding that has no exception'; Accept = @('f00d0001'); Lines = @(); Says = '^no exception in CHANGELOG.md$' }
    @{ Case = 'passed with -AcceptFinding whose only exception is for another finding, whose ID starts its own'; Accept = @('f00d0001'); Lines = @(, @('f00d000', '2026-12-30')); Says = '^no exception in CHANGELOG.md$' }
    @{ Case = 'passed with -AcceptFinding whose exception expired yesterday'; Accept = @('f00d0001'); Lines = @(, @('f00d0001', '2026-11-29')); Says = '^its exception in CHANGELOG.md expired on 2026-11-29$' }
    @{ Case = 'passed with -AcceptFinding whose exception gives no reason'; Accept = @('f00d0001'); Lines = @(, @('f00d0001', '2026-12-30', '')); Says = 'gives no reason$' }
    @{ Case = 'passed with -AcceptFinding whose exception''s date isn''t a real date'; Accept = @('f00d0001'); Lines = @(, @('f00d0001', '2026-02-30')); Says = 'date that isn''t valid$' }
    @{ Case = 'that is excepted but not passed with -AcceptFinding'; Accept = @(); Lines = @(, @('f00d0001', '2026-12-30')); Says = '^not passed with -AcceptFinding$' }
    @{ Case = 'passed with -AcceptFinding for another finding only'; Accept = @('f00d0002'); Lines = @(, @('f00d0001', '2026-12-30')); Says = '^not passed with -AcceptFinding$' }
  ) {
    $exceptions = foreach ($l in $Lines) { New-Exception @l }
    $r = @(Resolve-Finding -Finding (New-Finding 'f00d0001') -Exception $exceptions -AcceptFinding $Accept -Today $today)
    $r | Should -HaveCount 1
    $r[0].Accepted | Should -BeFalse
    @($r[0].Problems) | Should -HaveCount 1
    $r[0].Problems[0] | Should -Match $Says
  }

  It 'gives both problems for a finding that is neither excepted nor passed with -AcceptFinding' {
    $r = @(Resolve-Finding -Finding (New-Finding 'f00d0001') -Today $today)
    $r[0].Accepted | Should -BeFalse
    $r[0].Problems | Should -Be 'no exception in CHANGELOG.md', 'not passed with -AcceptFinding'
  }

  It 'names the latest expiry when every exception for the finding has expired' {
    $exceptions = @((New-Exception 'f00d0001' '2026-11-20'), (New-Exception 'f00d0001' '2026-11-25'), (New-Exception 'f00d0001' '2026-10-01'))
    $r = @(Resolve-Finding -Finding (New-Finding 'f00d0001') -Exception $exceptions -AcceptFinding 'f00d0001' -Today $today)
    $r[0].Problems | Should -Be 'its exception in CHANGELOG.md expired on 2026-11-25'
  }

  It 'accepts a finding with an expired and a current exception, until the current one''s date' {
    $exceptions = @((New-Exception 'f00d0001' '2027-01-31'), (New-Exception 'f00d0001' '2026-11-01'), (New-Exception 'f00d0001' '2026-12-15'))
    $r = @(Resolve-Finding -Finding (New-Finding 'f00d0001') -Exception $exceptions -AcceptFinding 'f00d0001' -Today $today)
    $r[0].Accepted | Should -BeTrue
    $r[0].ExceptedUntil | Should -Be '2027-01-31'
  }

  It 'ignores the time of day in -Today' {
    $r = @(Resolve-Finding -Finding (New-Finding 'f00d0001') -Exception (New-Exception 'f00d0001' '2026-11-30') -AcceptFinding 'f00d0001' -Today $today.AddHours(23.5))
    $r[0].Accepted | Should -BeTrue
  }

  It 'decides each finding on its own, in the order given' {
    $r = @(Resolve-Finding -Finding (New-Finding 'f00d0002'), (New-Finding 'f00d0001') -Exception (New-Exception 'f00d0001' '2026-12-30') -AcceptFinding 'f00d0001' -Today $today)
    $r.Finding.Id | Should -Be 'f00d0002', 'f00d0001'
    $r.Accepted | Should -Be $false, $true
  }

  It 'returns nothing when there are no findings' {
    Resolve-Finding -Finding @() -Today $today | Should -BeNullOrEmpty
  }
}
