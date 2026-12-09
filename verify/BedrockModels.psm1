# The Bedrock model check's logic that needs no AWS call (tasks 14, 18, and 20,
# Requirement 5.14). verify/bedrock-models.ps1 makes the AWS calls and passes the results in.

# New-Check, shared with the other verify/ scripts.
Import-Module (Join-Path $PSScriptRoot 'Verify.psm1')

# The US cross-region inference profile the gateway's Bedrock upstream uses for $Model, from
# aws bedrock list-inference-profiles: us.anthropic.<model>, as Claude 4.7 and later are
# named, or with the dated or versioned suffix older models have, such as
# us.anthropic.claude-haiku-4-5-20251001-v1:0. Nothing else matches, so a model never
# borrows another's profile (claude-opus-5-1 isn't claude-opus-5) or a global or EU one.
function Find-InferenceProfile([Parameter(Mandatory)] [string] $Model, [AllowEmptyCollection()] [object[]] $Profiles) {
  $id = "us.anthropic.$Model"
  $exact = @($Profiles | Where-Object { $_.inferenceProfileId -eq $id })
  if ($exact.Count -gt 0) { return $exact[0] }
  $suffixed = '^' + [regex]::Escape($id) + '(-\d{8})?-v\d+(:\d+)?$'
  @($Profiles | Where-Object { $_.inferenceProfileId -match $suffixed } | Sort-Object inferenceProfileId)[0]
}

# Why a Converse call failed, in words, ahead of AWS's own message in $Problem, on one line.
function Get-BedrockProblem([Parameter(Mandatory)] [string] $Problem) {
  $Problem = ($Problem -replace '\s+', ' ').Trim()
  if ($Problem -match 'explicit deny in a service control policy') {
    return ("the AWS organization's service control policy denies it, so the fallback can't serve it until the organization's " +
      "administrators lift the deny (U4). $Problem")
  }
  # A Private Marketplace allows only the products its administrators approved, and a
  # Bedrock model's first use subscribes to it there.
  if ($Problem -match '(?i)private marketplace eligibility') {
    return ("the AWS organization's Private Marketplace doesn't allow the model's Marketplace subscription, so the fallback can't serve " +
      "it until the organization's administrators approve the model there. $Problem")
  }
  if ($Problem -match '(?i)marketplace') {
    return "Bedrock may still be completing the model's one-time AWS Marketplace subscription; try again in a few minutes. $Problem"
  }
  if ($Problem -match 'ThrottlingException|ServiceUnavailableException|ModelNotReadyException') {
    return "Bedrock is busy; try again in a minute. $Problem"
  }
  $Problem
}

# Whether $Model answered on Bedrock in $Region (Requirement 5.14): its US profile from
# Find-InferenceProfile, and the Converse response or $Problem, why the call failed. With
# no profile, or one that isn't ACTIVE, the script sends no request.
function Get-BedrockModelCheck {
  param(
    [Parameter(Mandatory)] [string] $Model,
    [object] $Profile,
    [object] $Response,
    [string] $Problem,
    [Parameter(Mandatory)] [string] $Region
  )
  $check = "$Model answers on Bedrock in $Region"
  if (-not $Profile) {
    return New-Check 'Req 5.14' $check $false "no us.anthropic.* inference profile for it in $Region, so the fallback can't serve it"
  }
  $id = $Profile.inferenceProfileId
  if ($Profile.status -ne 'ACTIVE') { return New-Check 'Req 5.14' $check $false "its profile $id is $($Profile.status)" }
  if ($Problem) { return New-Check 'Req 5.14' $check $false "${id}: $(Get-BedrockProblem $Problem)" }
  # Any answer proves the account may invoke the model, which is what the fallback needs. A
  # model can spend its few tokens on reasoning, which Converse returns as reasoningContent,
  # and answer with no text.
  $tokens = "$($Response.usage.inputTokens) input and $($Response.usage.outputTokens) output tokens"
  $text = ((@($Response.output.message.content | ForEach-Object text) -join ' ') -replace '\s+', ' ').Trim()
  if (-not $text) { return New-Check 'Req 5.14' $check $true "$id served the request with no text (stop reason $($Response.stopReason), $tokens)" }
  if ($text.Length -gt 40) { $text = $text.Substring(0, 40) + '...' }
  New-Check 'Req 5.14' $check $true "$id answered `"$text`" ($tokens)"
}

Export-ModuleMember -Function Find-InferenceProfile, Get-BedrockProblem, Get-BedrockModelCheck
