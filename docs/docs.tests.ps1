# Checks that the developer setup guide and the runbook cover every item task 16 lists, and
# that what they tell people to type matches the settings file and the code. Developers
# and operators follow these documents as written, so a stale URL, resource address, or
# line format would be acted on.
#
# References to closed questions are checked separately, by check-question-refs.ps1.
# Run with .\test.ps1 at the repository root.

BeforeDiscovery {
  $root = Split-Path $PSScriptRoot -Parent
  Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
  $s = Read-Settings
  $envs = 'prod', 'dev'
  $urls = @{}
  foreach ($e in $envs) { $urls[$e] = "https://$($s.environments.$e.hostname)" }

  # One section per item in task 16. Heading is a regex that must match exactly one heading
  # in the document; Says lists text the section must contain.
  function New-Section([string] $Doc, [string] $Item, [string] $Heading, [string[]] $Says) {
    @{ Doc = $Doc; Item = $Item; Heading = $Heading; Says = $Says }
  }
  $dev = 'developer-setup.md'
  $run = 'runbook.md'
  $sections = @(
    New-Section $dev 'the minimum Claude Code version' '^Claude Code version$' '2.1.195', '2.1.295'
    New-Section $dev 'the managed settings file for Production' '^Production:' 'C:\Program Files\ClaudeCode\managed-settings.json', $urls.prod
    New-Section $dev 'the testers'' own managed settings file' '^Testers:' $urls.dev
    New-Section $dev 'each environment''s certificate fingerprint' '^Certificate fingerprints$' $s.environments.prod.hostname, $s.environments.dev.hostname
    New-Section $dev 'NO_PROXY guidance' '^Proxies' 'NO_PROXY', 'no_proxy', $s.environments.prod.hostname, $s.environments.dev.hostname
    New-Section $dev 'the Netskope note' '^Netskope$' 'ca.stateofohio.goskope.com'
    New-Section $run 'releases' '^Releases$' 'config\validate.ps1', 'terraform -chdir=infra\envs\dev plan', 'images\promote.ps1', 'Finding exception:', 'verify\verify-env.ps1'
    New-Section $run 'Production change control' '^Production change control$' 'AdministratorAccess', 'CloudTrail'
    New-Section $run 'gateway upgrades' '^Gateway upgrades$' 'images.claude_code_version', 'images\gateway\build.ps1'
    New-Section $run 'rotating the JWT secret' '^JWT secret$' 'current', 'previous', 'session_ttl_hours', '--force-new-deployment'
    New-Section $run 'rotating the OIDC client secret' '^OIDC client secret$' 'oidc-client-secret', '--force-new-deployment'
    New-Section $run 'rotating the database password' '^Database password$' 'credential_generation', '--force-new-deployment'
    New-Section $run 'certificate renewal and republishing the fingerprint' '^Certificate renewal$' 'verify\verify-env.ps1', 'developer-setup.md'
    New-Section $run 'scaling' '^Scaling$' 'gateway.min_tasks', 'gateway.max_tasks'
    New-Section $run 'database replacement with a new empty instance' '^New empty database$' '-replace=module.gateway.aws_db_instance.this', 'credential_generation', '--no-deletion-protection'
    New-Section $run 'database replacement from a backup' '^From a backup$' 'restore-db-instance-to-point-in-time', 'credential_generation'
    New-Section $run 'full environment rebuild' '^Full environment rebuild$' 'restore-secret', 'alb_dns_name'
    New-Section $run 'teardown, with the override for the database and load balancer' '^Teardown$' '--no-deletion-protection', 'deletion_protection.enabled', 'destroy'
    New-Section $run 'recovery' '^Recovery$' '1 hour', 'us-east-2'
    New-Section $run 'spend limits' '^Spend limits$' 'Recovery'
    New-Section $run 'telemetry' '^Telemetry$' 'metadata', 'verify\find-marker.ps1'
  )

  # The JSON each managed settings file holds (design: Developers).
  $settingsFiles = @(
    @{ Heading = '^Production:'; Url = $urls.prod }
    @{ Heading = '^Testers:'; Url = $urls.dev }
  )
  $fingerprints = $envs | ForEach-Object { @{ Hostname = $s.environments.$_.hostname } }
  $bothDocs = @($dev, $run) | ForEach-Object { @{ Doc = $_ } }
}

BeforeAll {
  $root = Split-Path $PSScriptRoot -Parent
  Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
  Import-Module (Join-Path $root 'images\Findings.psm1') -Force
  $script:settings = Read-Settings
  $script:module = Get-TerraformCode (Join-Path $root 'infra\modules\gateway')

  function Get-Doc([string] $Name) {
    $path = Join-Path $PSScriptRoot $Name
    if (Test-Path $path) { [string] (Get-Content -Raw $path) } else { '' }
  }

  # The headings in $Text, outside fenced code, so a PowerShell comment isn't one.
  function Get-Heading([string] $Text) {
    $fence = $false
    $n = 0
    foreach ($line in $Text -split '\r?\n') {
      if ($line -match '^\s*```') { $fence = -not $fence }
      elseif (-not $fence -and $line -match '^(#{1,6}) +(.+?)\s*$') { [pscustomobject] @{ Line = $n; Level = $Matches[1].Length; Text = $Matches[2] } }
      $n++
    }
  }

  # The text under the one heading matching $Heading, up to the next heading at its level
  # or above. $null when no heading matches.
  function Get-Section([string] $Text, [string] $Heading) {
    $headings = @(Get-Heading $Text)
    $match = @($headings | Where-Object Text -Match $Heading)
    if ($match.Count -ne 1) { return $null }
    $next = @($headings | Where-Object { $_.Line -gt $match[0].Line -and $_.Level -le $match[0].Level } | Select-Object -First 1)
    $lines = $Text -split '\r?\n'
    $end = if ($next.Count) { $next[0].Line - 1 } else { $lines.Count - 1 }
    ($lines[($match[0].Line + 1)..$end]) -join "`n"
  }

  function Get-CodeBlock([string] $Text, [string] $Language) {
    [regex]::Matches($Text, '(?ms)^\s*```' + $Language + '\s*\r?\n(.*?)^\s*```') | ForEach-Object { $_.Groups[1].Value }
  }
}

Describe 'developer setup and runbook' {
  It '<Doc> has one section on <Item>, which says what it needs' -ForEach $sections {
    $section = Get-Section (Get-Doc $Doc) $Heading
    $section | Should -Not -BeNullOrEmpty -Because "$Doc needs exactly one heading matching $Heading, for $Item"
    foreach ($text in $Says) {
      $section | Should -Match ([regex]::Escape($text)) -Because "the section on $Item must say $text"
    }
  }

  It 'gives the managed settings file for <Url> as the three keys the gateway needs' -ForEach $settingsFiles {
    $section = Get-Section (Get-Doc 'developer-setup.md') $Heading
    $json = @(Get-CodeBlock $section 'json')
    $json.Count | Should -Be 1 -Because 'the section must give the file''s contents as one JSON block'
    $file = $json[0] | ConvertFrom-Json -AsHashtable
    $file | Should -BeOfType [hashtable]
    ($file.Keys | Sort-Object) -join ', ' | Should -Be 'forceLoginGatewayUrl, forceLoginMethod, parentSettingsBehavior'
    $file.forceLoginMethod | Should -Be 'gateway'
    $file.forceLoginGatewayUrl | Should -Be $Url
    $file.parentSettingsBehavior | Should -Be 'merge'
  }

  It 'gives <Hostname> one SHA-256 fingerprint, in the form Claude Code''s prompt shows' -ForEach $fingerprints {
    $section = Get-Section (Get-Doc 'developer-setup.md') '^Certificate fingerprints$'
    $rows = @($section -split '\r?\n' | Where-Object { $_ -match '^\|' -and $_ -match [regex]::Escape($Hostname) })
    $rows.Count | Should -Be 1 -Because "the fingerprint table needs one row for $Hostname"
    # The prompt shows the first 16 characters, lowercase, with no colons.
    $full = @([regex]::Matches($rows[0], '(?<![0-9a-fA-F])[0-9a-fA-F]{64}(?![0-9a-fA-F])') | ForEach-Object Value)
    $full.Count | Should -Be 1 -Because "the row must give $Hostname's full fingerprint"
    $full[0] | Should -MatchExactly '^[0-9a-f]{64}$' -Because 'the prompt shows the fingerprint in lowercase'
    $rows[0] | Should -Match ('`' + $full[0].Substring(0, 16) + '`') -Because 'the row must give the first 16 characters, which the prompt shows'
  }

  It 'gives each environment a different fingerprint' {
    $section = Get-Section (Get-Doc 'developer-setup.md') '^Certificate fingerprints$'
    $all = @([regex]::Matches([string] $section, '(?<![0-9a-f])[0-9a-f]{64}(?![0-9a-f])') | ForEach-Object Value | Sort-Object -Unique)
    $all.Count | Should -Be 2
  }

  It 'writes the finding exception line in the form promote.ps1 reads' {
    $section = Get-Section (Get-Doc 'runbook.md') '^Releases$'
    $examples = @(Get-CodeBlock $section 'text' | Where-Object { $_ -match 'Finding exception:' })
    $examples.Count | Should -Be 1 -Because 'the release section must show one exception line as a text block'
    $read = @(Read-FindingException $examples[0])
    $read.Count | Should -Be 1 -Because 'Findings.psm1 must read the example as one exception'
    $read[0].Expires | Should -Not -BeNullOrEmpty -Because 'its expiry must be a real date'
    $read[0].Reason | Should -Not -BeNullOrEmpty
  }
}

Describe '<Doc> names only what exists' -ForEach $bothDocs {
  BeforeAll { $script:text = Get-Doc $Doc }

  It 'is written' {
    $text.Trim() | Should -Not -BeNullOrEmpty
  }

  It 'names only resources the gateway module declares' {
    $wrong = @([regex]::Matches($text, 'module\.gateway\.(\w+)\.(\w+)') | Where-Object {
        $module -notmatch ('(?m)^\s*resource\s+"' + $_.Groups[1].Value + '"\s+"' + $_.Groups[2].Value + '"')
      } | ForEach-Object Value | Sort-Object -Unique)
    $wrong -join ', ' | Should -Be '' -Because 'a command with a wrong resource address fails or, with -target, does nothing useful'
  }

  It 'names only the environments'' own secrets' {
    $allowed = foreach ($e in 'prod', 'dev') { foreach ($n in 'jwt-secret', 'oidc-client-secret', 'db-password') { "claude-gateway-$e/$n" } }
    # Not after a slash, so a log group such as /aws/rds/instance/claude-gateway-dev/upgrade
    # isn't read as a secret.
    $wrong = @([regex]::Matches($text, '(?<![\w/-])claude-gateway-(?:prod|dev|<env>)/[\w-]+') | ForEach-Object Value | Sort-Object -Unique |
      Where-Object { $_ -notin $allowed -and $_ -notmatch '^claude-gateway-<env>/(jwt-secret|oidc-client-secret|db-password)$' })
    $wrong -join ', ' | Should -Be ''
  }

  It 'names only scripts and folders that exist' {
    $root = Split-Path $PSScriptRoot -Parent
    # Repository paths, with or without a leading .\
    $paths = @([regex]::Matches($text, '(?<![\w\\/.-])(?:\.\\)?(?<path>(?:config|infra|images|verify|docs)\\[\w\\.-]+)') | ForEach-Object { $_.Groups['path'].Value.TrimEnd('.') } | Sort-Object -Unique)
    $wrong = @($paths | Where-Object { -not (Test-Path (Join-Path $root $_)) })
    $wrong -join ', ' | Should -Be ''
  }

  It 'names only settings that config/settings.yaml has' {
    $names = @([regex]::Matches($text, '`((?:environments\.(?:prod|dev|<env>)|images|gcp|oidc)\.[\w.]+)`') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    $wrong = @(foreach ($name in $names) {
        foreach ($path in @($name -replace '<env>', 'prod'; $name -replace '<env>', 'dev') | Sort-Object -Unique) {
          $node = $settings
          foreach ($part in $path -split '\.') {
            if ($node -is [System.Collections.IDictionary] -and $node.Contains($part)) { $node = $node[$part] }
            elseif ($null -ne $node -and $node.PSObject.Properties[$part]) { $node = $node.$part }
            else { $name; break }
          }
        }
      })
    ($wrong | Sort-Object -Unique) -join ', ' | Should -Be ''
  }

  It 'gives only the two Public URLs' {
    $hosts = @([regex]::Matches($text, 'https://([\w.-]+\.dot\.state\.oh\.us)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    $wrong = @($hosts | Where-Object { $_ -notin @($settings.environments.prod.hostname, $settings.environments.dev.hostname) })
    $wrong -join ', ' | Should -Be ''
  }
}
