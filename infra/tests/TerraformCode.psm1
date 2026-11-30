# Helpers for Pester tests that read Terraform code and the settings file directly. They
# check what terraform test can't see: import blocks, lifecycle settings, backend and
# provider blocks, arguments left unset, and which resource types a stack declares.

# Returns the code of the .tf files at $Path (a folder or one file), joined, with comment
# lines and trailing # comments removed, so commented-out code doesn't count. Files under
# .terraform (downloaded modules) aren't read.
function Get-TerraformCode([Parameter(Mandatory)] [string] $Path, [switch] $Recurse) {
  $files = Get-ChildItem $Path -Filter *.tf -File -Recurse:$Recurse |
    Where-Object { $_.FullName -notmatch '[\\/]\.terraform[\\/]' }
  $code = ($files | ForEach-Object { Get-Content -Raw $_.FullName }) -join "`n"
  # Block comments aren't removed, because /* also appears inside ARNs such as
  # "arn:aws:s3:::bucket/*". This repository doesn't use them.
  $code -replace '(?m)^\s*(#|//).*$', '' -replace '(?m)\s+#.*$', ''
}

# Returns the body of every block in $Code whose header matches the regex $Header,
# braces included.
function Get-TerraformBlock([Parameter(Mandatory)] [AllowEmptyString()] [string] $Code, [Parameter(Mandatory)] [string] $Header) {
  foreach ($m in [regex]::Matches($Code, $Header + '\s*\{')) {
    $start = $m.Index + $m.Length - 1
    $depth = 0
    for ($i = $start; $i -lt $Code.Length; $i++) {
      if ($Code[$i] -eq '{') { $depth++ }
      elseif ($Code[$i] -eq '}' -and --$depth -eq 0) { $Code.Substring($start, $i - $start + 1); break }
    }
  }
}

# Reads config/settings.yaml, or the copy at $Path, with Terraform's YAML parser, the same
# one the stacks use.
function Read-Settings([string] $Path = (Join-Path $PSScriptRoot '..\..\config\settings.yaml')) {
  $path = (Resolve-Path $Path).Path -replace '\\', '/'
  $console = Join-Path ([IO.Path]::GetTempPath()) "read-settings-$PID-$([guid]::NewGuid().ToString('N'))"
  New-Item -ItemType Directory -Force $console | Out-Null
  try {
    $raw = "jsonencode(yamldecode(file(`"$path`")))" | terraform "-chdir=$console" console 2>&1
    if ($LASTEXITCODE -ne 0) { throw "terraform console couldn't read settings.yaml: $raw" }
  } finally {
    Remove-Item -Recurse -Force $console
  }
  # The console prints the JSON as a quoted string, so it's decoded twice.
  (($raw | Out-String).Trim() | ConvertFrom-Json) | ConvertFrom-Json
}

# For tests of scripts that read the settings with Terraform but must reach no other tool,
# such as the real docker or aws: points PATH at System32 and $Folder, which gets a
# terraform.cmd that calls the real Terraform. Terraform's own folder isn't used, because
# it can hold other tools, such as Chocolatey's docker shim. Returns the PATH it replaced.
function Set-TerraformOnlyPath([Parameter(Mandatory)] [string] $Folder) {
  $terraform = (Get-Command terraform.exe -CommandType Application | Select-Object -First 1).Source
  New-Item -ItemType Directory -Force $Folder | Out-Null
  Set-Content (Join-Path $Folder 'terraform.cmd') "@`"$terraform`" %*"
  $previous = $env:PATH
  $env:PATH = "$Folder;$(Join-Path $env:SystemRoot 'System32')"
  $previous
}

Export-ModuleMember -Function Get-TerraformCode, Get-TerraformBlock, Read-Settings, Set-TerraformOnlyPath
