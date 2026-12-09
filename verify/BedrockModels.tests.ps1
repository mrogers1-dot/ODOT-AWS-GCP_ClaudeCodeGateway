# Tests for verify/BedrockModels.psm1, the Bedrock model check's logic (tasks 14, 18, and
# 20, Requirement 5.14). No AWS calls; verify/bedrock-models.tests.ps1 tests the script.
#
# Run with .\test.ps1 at the repository root.
BeforeAll {
  Import-Module (Join-Path $PSScriptRoot 'BedrockModels.psm1') -Force
  # Profile IDs as Bedrock listed them in us-east-2 on December 9, 2026: Claude 4.7 and
  # later have none of the older models' dated or versioned suffixes.
  $script:profiles = @(
    'us.anthropic.claude-opus-5', 'us.anthropic.claude-opus-5-5', 'us.anthropic.claude-haiku-4-5-20251001-v1:0',
    'us.anthropic.claude-opus-4-6-v1', 'global.anthropic.claude-sonnet-5-5', 'eu.anthropic.claude-sonnet-5-5'
  ) | ForEach-Object { [pscustomobject] @{ inferenceProfileId = $_; status = 'ACTIVE' } }
  function New-Answer([string] $Text) {
    [pscustomobject] @{
      output     = [pscustomobject] @{ message = [pscustomobject] @{ role = 'assistant'; content = @([pscustomobject] @{ text = $Text }) } }
      stopReason = 'end_turn'
      usage      = [pscustomobject] @{ inputTokens = 15; outputTokens = 2 }
    }
  }
  $script:awsSaid = 'aws bedrock-runtime converse failed. AWS said: An error occurred'
}

Describe 'Find-InferenceProfile' {
  It 'finds <Model> as <Id>' -ForEach @(
    @{ Model = 'claude-opus-5'; Id = 'us.anthropic.claude-opus-5' }
    @{ Model = 'claude-opus-5-5'; Id = 'us.anthropic.claude-opus-5-5' }
    @{ Model = 'claude-haiku-4-5'; Id = 'us.anthropic.claude-haiku-4-5-20251001-v1:0' }
    @{ Model = 'claude-opus-4-6'; Id = 'us.anthropic.claude-opus-4-6-v1' }
  ) {
    (Find-InferenceProfile -Model $Model -Profiles $profiles).inferenceProfileId | Should -Be $Id
  }

  It 'finds nothing for <Model>, so no model borrows another''s profile or a non-US one' -ForEach @(
    @{ Model = 'claude-opus-5-1'; Why = 'Opus 5 has a profile, but 5.1 is another model' }
    @{ Model = 'claude-opus'; Why = 'a family is not a model' }
    @{ Model = 'claude-sonnet-5-5'; Why = 'only global and EU profiles exist for it here' }
  ) {
    Find-InferenceProfile -Model $Model -Profiles $profiles | Should -BeNullOrEmpty -Because $Why
  }
}

Describe 'Get-BedrockModelCheck' {
  It 'passes a model that answered, naming its profile, the answer, and the tokens' {
    $c = Get-BedrockModelCheck -Model 'claude-opus-5' -Profile $profiles[0] -Response (New-Answer 'OK') -Region 'us-east-2'
    $c.Item | Should -Be 'Req 5.14'
    $c.Passed | Should -BeTrue
    $c.Check | Should -Be 'claude-opus-5 answers on Bedrock in us-east-2'
    $c.Detail | Should -Be 'us.anthropic.claude-opus-5 answered "OK" (15 input and 2 output tokens)'
  }

  It 'keeps a long or multi-line answer to one short line' {
    $c = Get-BedrockModelCheck -Model 'claude-opus-5' -Profile $profiles[0] -Response (New-Answer ("OK.`nHere is more text than anyone asked for, " * 3)) -Region 'us-east-2'
    $c.Passed | Should -BeTrue
    $c.Detail | Should -Not -Match "`n"
    $c.Detail | Should -Match '^us\.anthropic\.claude-opus-5 answered "OK\. Here is more text than an[^"]{0,20}\.\.\."'
  }

  It 'fails a model with no profile' {
    $c = Get-BedrockModelCheck -Model 'claude-opus-5-1' -Region 'us-east-2'
    $c.Passed | Should -BeFalse
    $c.Detail | Should -Match 'no us\.anthropic\.\* inference profile for it in us-east-2, so the fallback can''t serve it'
  }

  It 'fails a profile that isn''t ACTIVE' {
    $p = [pscustomobject] @{ inferenceProfileId = 'us.anthropic.claude-opus-5'; status = 'INACTIVE' }
    $c = Get-BedrockModelCheck -Model 'claude-opus-5' -Profile $p -Region 'us-east-2'
    $c.Passed | Should -BeFalse
    $c.Detail | Should -Match 'us\.anthropic\.claude-opus-5 is INACTIVE'
  }

  It 'passes a request Bedrock served with no text, saying so, because the account may invoke the model' {
    # Opus 5 did this on December 9, 2026 with 10 output tokens: it spent them all on
    # reasoning, which Converse returns as reasoningContent, not text.
    $answer = New-Answer ''
    $answer.output.message.content = @([pscustomobject] @{ reasoningContent = [pscustomobject] @{ reasoningText = [pscustomobject] @{ text = '' } } })
    $answer.stopReason = 'max_tokens'
    $c = Get-BedrockModelCheck -Model 'claude-opus-5' -Profile $profiles[0] -Response $answer -Region 'us-east-2'
    $c.Passed | Should -BeTrue
    $c.Detail | Should -Be 'us.anthropic.claude-opus-5 served the request with no text (stop reason max_tokens, 15 input and 2 output tokens)'
  }

  It 'names the organization''s policy and U4 when a service control policy denies the model' {
    $problem = "$awsSaid (AccessDeniedException) when calling the Converse operation: User: arn:aws:sts::577881328002:assumed-role/x/tester " +
      'is not authorized to perform: bedrock:InvokeModel on resource: arn:aws:bedrock:us-east-2:577881328002:inference-profile/us.anthropic.claude-fable-5 ' +
      'with an explicit deny in a service control policy'
    $p = [pscustomobject] @{ inferenceProfileId = 'us.anthropic.claude-fable-5'; status = 'ACTIVE' }
    $c = Get-BedrockModelCheck -Model 'claude-fable-5' -Profile $p -Problem $problem -Region 'us-east-2'
    $c.Passed | Should -BeFalse
    $c.Detail | Should -Match 'the AWS organization''s service control policy denies it.*U4'
    $c.Detail | Should -Match 'explicit deny in a service control policy' -Because 'AWS''s own words follow'
  }

  It 'names the organization''s Private Marketplace, on one line, when it blocks the model''s subscription' {
    # Haiku 5.5's refusal on December 9, 2026, as the AWS CLI printed it.
    $problem = "aws bedrock-runtime converse failed. AWS said: `naws: [ERROR]: An error occurred (AccessDeniedException) when calling the Converse " +
      'operation: Model access is denied due to Not authorized to perform action due to private marketplace eligibility. Your AWS Marketplace ' +
      "subscription for this model cannot be completed at this time. If you recently fixed this issue, try again after 5 minutes.`n"
    $c = Get-BedrockModelCheck -Model 'claude-haiku-5-5' -Profile $profiles[0] -Problem $problem -Region 'us-east-2'
    $c.Passed | Should -BeFalse
    $c.Detail | Should -Match 'Private Marketplace doesn''t allow .* administrators'
    $c.Detail | Should -Not -Match 'try again in a few minutes'
    $c.Detail | Should -Not -Match "`n"
    $c.Detail | Should -Match 'AWS said: aws: \[ERROR\]: An error occurred'
  }

  It 'says to try again while a Marketplace subscription completes' {
    $problem = "$awsSaid (AccessDeniedException) when calling the Converse operation: Model access is denied due to IAM user or service role is not authorized to perform the required AWS Marketplace actions"
    $c = Get-BedrockModelCheck -Model 'claude-opus-5' -Profile $profiles[0] -Problem $problem -Region 'us-east-2'
    $c.Passed | Should -BeFalse
    $c.Detail | Should -Match 'Marketplace subscription.*try again in a few minutes'
  }

  It 'says to try again when Bedrock is throttling' {
    $c = Get-BedrockModelCheck -Model 'claude-opus-5' -Profile $profiles[0] -Problem "$awsSaid (ThrottlingException) when calling the Converse operation: Too many requests" -Region 'us-east-2'
    $c.Passed | Should -BeFalse
    $c.Detail | Should -Match 'try again in a minute'
  }

  It 'passes AWS''s own words through for any other failure' {
    $problem = "$awsSaid (ValidationException) when calling the Converse operation: The provided model identifier is invalid."
    $c = Get-BedrockModelCheck -Model 'claude-opus-5' -Profile $profiles[0] -Problem $problem -Region 'us-east-2'
    $c.Passed | Should -BeFalse
    $c.Detail | Should -Be "us.anthropic.claude-opus-5: $problem"
  }
}
