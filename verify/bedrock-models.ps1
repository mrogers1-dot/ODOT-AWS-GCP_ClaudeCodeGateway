# The Bedrock model check (tasks 14, 18, and 20, Requirements 5.14 and 9.12). While the
# Bedrock fallback is on, every model the gateway offers must be one Bedrock serves in this
# account, or requests on it fail whenever Vertex AI does. This sends each model one short
# request from the admin workstation, which also completes any one-time Marketplace
# subscription before the gateway needs it:
#   1. It stops before any AWS call while there's nothing to try: the environment's
#      models.allowed is null (G4, G8) and -Model isn't given. With the fallback off
#      (bedrock.enabled: false), it says so and exits 0, because no model needs Bedrock.
#   2. It checks that Bedrock model invocation logging is off in bedrock.region
#      (Requirement 9.12), as verify/verify-env.ps1 does, before sending anything.
#   3. For each model, it finds its US cross-region inference profile (us.anthropic.*) and
#      sends it "Reply with the single word OK." with at most 64 output tokens, about
#      20 input and 5 output tokens each. A model that answers proves the account may
#      invoke it, even with no text, when it spends its tokens on reasoning. A model the
#      organization's service control policy denies, such as Fable today, fails as U4, and
#      one its Private Marketplace doesn't allow fails naming that.
# It changes nothing in AWS.
#
# Run it from the admin workstation after signing in from the repository root:
#   $env:AWS_CONFIG_FILE = "$PWD\.aws\config"
#   aws sso login --profile dot-web-internal
#
# Usage:  .\verify\bedrock-models.ps1 -Environment dev [-Model claude-opus-5-5, claude-sonnet-5-5]
# Exit code 0 when every model answers (or the fallback is off), otherwise 1.
[CmdletBinding()]
param(
  [Parameter(Mandatory)] [ValidateSet('dev', 'prod')] [string] $Environment,
  # The models to try, in place of the environment's models.allowed, by Claude model ID.
  [string[]] $Model,
  # For tests: a copy of the settings file to read instead.
  [string] $SettingsPath = (Join-Path $PSScriptRoot '..\config\settings.yaml')
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Verify.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'VerifyEnv.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'BedrockModels.psm1') -Force
Reset-CheckResult

# Every check that needs no AWS call comes first.
$s = Read-Settings -Path $SettingsPath
$e = $s.environments.$Environment
$label = @{ dev = 'Development'; prod = 'Production' }[$Environment]
if (-not $e.bedrock.enabled) {
  Write-Host ("The Bedrock fallback is off in $label (environments.$Environment.bedrock.enabled), so no model needs to answer on " +
    'Bedrock (Requirement 5.14). Nothing was checked.')
  exit 0
}
$models = @($(if ($Model) { $Model } else { $e.models.allowed }) | Where-Object { $_ })
if ($models.Count -eq 0) {
  Stop-Check ("environments.$Environment.models.allowed is still null (G4, G8). Pass the models to try with -Model, by Claude " +
    'model ID, such as -Model claude-opus-5-5, claude-sonnet-5-5.')
}
foreach ($m in $models) {
  if ($m -notmatch '^claude-[a-z]+(-\d+)+$') { Stop-Check "$m isn't a Claude model ID, such as claude-opus-5-5. Give the model, not its Bedrock profile." }
}
$region = $e.bedrock.region

try {
  $null = Connect-Aws -Settings $s
} catch {
  Stop-Check $_.Exception.Message
}

# 1. Logging, so nothing sent here or later is stored.
$loggingArgs = @{ Region = $region }
try { $loggingArgs.Configuration = Invoke-Aws @('bedrock', 'get-model-invocation-logging-configuration') -Region $region }
catch { $loggingArgs.Problem = "couldn't read the logging configuration. $($_.Exception.Message)" }
Add-Check (Get-InvocationLoggingCheck @loggingArgs)

# 2. Each model's profile, then one short request to it.
try {
  $profiles = @((Invoke-Aws @('bedrock', 'list-inference-profiles', '--type-equals', 'SYSTEM_DEFINED') -Region $region).inferenceProfileSummaries)
} catch {
  Stop-Check "couldn't list Bedrock's inference profiles in $region. $($_.Exception.Message)"
}
$messages = ConvertTo-Json -Depth 5 -Compress @(@{ role = 'user'; content = @(@{ text = 'Reply with the single word OK.' }) })
# Opus 5 spent 10 output tokens on reasoning and answered no text on December 9, 2026.
$inference = ConvertTo-Json -Compress @{ maxTokens = 64 }
foreach ($m in $models) {
  $found = Find-InferenceProfile -Model $m -Profiles $profiles
  $modelArgs = @{ Model = $m; Profile = $found; Region = $region }
  if ($found -and $found.status -eq 'ACTIVE') {
    try {
      $modelArgs.Response = Invoke-Aws @('bedrock-runtime', 'converse', '--model-id', $found.inferenceProfileId, '--messages', $messages,
        '--inference-config', $inference) -Region $region
    } catch {
      $modelArgs.Problem = $_.Exception.Message
    }
  }
  Add-Check (Get-BedrockModelCheck @modelArgs)
}

Write-Host ''
Complete-Check -PassMessage ("Every model tried answers on Bedrock in $region, so $label's fallback can serve each one, and invocation " +
  'logging is off.')
