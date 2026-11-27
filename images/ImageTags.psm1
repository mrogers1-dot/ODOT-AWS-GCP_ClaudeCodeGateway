# Numbers image tags for the build scripts and, later, promote.ps1. A build tag is
# <version>-<yyyymmdd>-<n> and a promotion tag is prod-<yyyymmdd>-<n> (design: Container
# images). n starts at 1 and goes up by one for each image with the same prefix. ECR tags
# are immutable, so a tag can't be reused.

# Returns <Prefix>-<n>, where n is one more than the highest number already used after
# "<Prefix>-" in $ExistingTags, or 1 if none is.
function Get-NextImageTag {
  param(
    [Parameter(Mandatory)] [string] $Prefix,
    [AllowNull()] [AllowEmptyCollection()] [string[]] $ExistingTags
  )
  $pattern = '^' + [regex]::Escape($Prefix) + '-(\d+)$'
  $used = @($ExistingTags | Where-Object { $_ -match $pattern } | ForEach-Object { [long] ($_ -replace $pattern, '$1') })
  $next = if ($used.Count -gt 0) { ($used | Measure-Object -Maximum).Maximum + 1 } else { 1 }
  "$Prefix-$next"
}

Export-ModuleMember -Function Get-NextImageTag
