# The finding check promote.ps1 runs before it tags a digest (Requirement 8.13). It makes
# no AWS call: promote.ps1 reads the findings from Inspector and passes them in.
#
# A finding exception is one line in CHANGELOG.md:
#   - Finding exception: <finding ID>, expires <yyyy-mm-dd>: <reason>
# The finding ID is the last part of the Inspector finding ARN. It belongs to one digest
# only, so a rebuilt image needs new exceptions. An exception counts through the end of its
# expiry date.

# Returns each exception line in $Changelog as Id, Date (as written), Expires (a date, or
# $null if Date isn't a real date), and Reason.
function Read-FindingException([string] $Changelog) {
  $pattern = '(?m)^[ \t]*- Finding exception: (?<id>[^\s,]+), expires (?<date>\d{4}-\d{2}-\d{2}):[ \t]*(?<reason>.*?)[ \t]*\r?$'
  foreach ($m in [regex]::Matches($Changelog, $pattern)) {
    $expires = [datetime]::MinValue
    $valid = [datetime]::TryParseExact($m.Groups['date'].Value, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, 'None', [ref] $expires)
    [pscustomobject] @{ Id = $m.Groups['id'].Value; Date = $m.Groups['date'].Value; Expires = if ($valid) { $expires }; Reason = $m.Groups['reason'].Value }
  }
}

# Decides each finding in $Finding, which promote.ps1 gives only the active Critical and
# High ones. A finding is accepted only when its Id is in $AcceptFinding and $Exception
# holds an exception for it that has a reason and expires on or after $Today. Returns,
# per finding: Finding, Accepted, Problems (why it isn't accepted, as text), and
# ExceptedUntil (the latest current exception's date, or $null).
function Resolve-Finding {
  param(
    [AllowEmptyCollection()] [object[]] $Finding = @(),
    [AllowEmptyCollection()] [object[]] $Exception = @(),
    [AllowEmptyCollection()] [string[]] $AcceptFinding = @(),
    [Parameter(Mandatory)] [datetime] $Today
  )
  foreach ($f in $Finding) {
    $mine = @($Exception | Where-Object Id -eq $f.Id)
    $dated = @($mine | Where-Object Expires | Sort-Object Expires)
    $unexpired = @($dated | Where-Object Expires -ge $Today.Date)
    $current = @($unexpired | Where-Object Reason)
    $problems = @(
      if ($current.Count -eq 0) {
        if ($mine.Count -eq 0) { 'no exception in CHANGELOG.md' }
        elseif ($unexpired.Count -gt 0) { 'its exception in CHANGELOG.md gives no reason' }
        elseif ($dated.Count -gt 0) { "its exception in CHANGELOG.md expired on $($dated[-1].Date)" }
        else { "its exception in CHANGELOG.md has a date that isn't valid" }
      }
      if ($AcceptFinding -notcontains $f.Id) { 'not passed with -AcceptFinding' }
    )
    [pscustomobject] @{
      Finding       = $f
      Accepted      = $problems.Count -eq 0
      Problems      = $problems
      ExceptedUntil = if ($current.Count -gt 0) { $current[-1].Date }
    }
  }
}

Export-ModuleMember -Function Read-FindingException, Resolve-Finding
