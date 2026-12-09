# The federation spike's logic that needs no AWS call (tasks 13 and 17, verification step
# 3). verify/federation-spike.ps1 makes the AWS calls and passes the results in.

# The network check's targets and task definition, which the spike reuses.
Import-Module (Join-Path $PSScriptRoot 'NetworkCheck.psm1')

# The resources the spike applies with -target, as addresses in the environment root: the
# network check's, plus the task role and its Google token policy, which need the Google
# audience (G1).
function Get-FederationSpikeTarget {
  @(Get-NetworkCheckTarget) + @('aws_iam_role.task', 'aws_iam_role_policy.task' | ForEach-Object { "module.gateway.$_" })
}

# What the spike's task needs from the settings, for $Environment. Missing lists, by
# settings path, each value that's still null; the others are then $null too. Provider is
# the environment's Workload Identity provider by its full resource name, and Audience the
# form AWS tokens ask for, as infra/modules/gateway/settings.tf builds them; OtherAudience
# is the other environment's, which the task role must refuse (Requirement 8.3). $Model,
# when given, stands in for models.default_sonnet. The image is Development's token
# refresher, the same image in both environments, because Production's digest is set only
# when it's promoted, after its spike.
function Get-FederationSpikeInput {
  param(
    [Parameter(Mandatory)] [object] $Settings,
    [Parameter(Mandatory)] [ValidateSet('dev', 'prod')] [string] $Environment,
    [string] $Model
  )
  $e = $Settings.environments.$Environment
  $other = if ($Environment -eq 'dev') { 'prod' } else { 'dev' }
  $values = [ordered] @{
    'gcp.pool_project_number'                                    = $Settings.gcp.pool_project_number
    'gcp.workload_identity_pool_id'                              = $Settings.gcp.workload_identity_pool_id
    "environments.$Environment.gcp.workload_identity_provider_id" = $e.gcp.workload_identity_provider_id
    "environments.$other.gcp.workload_identity_provider_id"       = $Settings.environments.$other.gcp.workload_identity_provider_id
    "environments.$Environment.gcp.vertex_project_id"            = $e.gcp.vertex_project_id
    "environments.$Environment.gcp.service_account_email"        = $e.gcp.service_account_email
    "environments.$Environment.models.default_sonnet"            = $(if ($Model) { $Model } else { $e.models.default_sonnet })
    'environments.dev.gateway.refresher_image_digest'            = $Settings.environments.dev.gateway.refresher_image_digest
  }
  $missing = @($values.Keys | Where-Object { $null -eq $values[$_] -or "$($values[$_])" -eq '' })
  $provider = { param($id) "//iam.googleapis.com/projects/$($Settings.gcp.pool_project_number)/locations/global/workloadIdentityPools/$($Settings.gcp.workload_identity_pool_id)/providers/$id" }
  $ready = $missing.Count -eq 0
  [pscustomobject] @{
    Missing        = $missing
    Provider       = $(if ($ready) { & $provider $e.gcp.workload_identity_provider_id })
    Audience       = $(if ($ready) { 'https:' + (& $provider $e.gcp.workload_identity_provider_id) })
    OtherAudience  = $(if ($ready) { 'https:' + (& $provider $Settings.environments.$other.gcp.workload_identity_provider_id) })
    ServiceAccount = $(if ($ready) { $e.gcp.service_account_email })
    VertexProject  = $(if ($ready) { $e.gcp.vertex_project_id })
    Model          = $(if ($ready) { $values["environments.$Environment.models.default_sonnet"] })
    ImageDigest    = $(if ($ready) { $Settings.environments.dev.gateway.refresher_image_digest })
  }
}

# The spike task's definition: the network check's one-off task, run with the
# environment's task role, with no listener, logging under federation-spike.
function New-FederationSpikeTaskDefinition {
  param(
    [Parameter(Mandatory)] [string] $Family,
    [Parameter(Mandatory)] [string] $Image,
    [Parameter(Mandatory)] [string] $ExecutionRoleArn,
    [Parameter(Mandatory)] [string] $TaskRoleArn,
    [Parameter(Mandatory)] [string] $LogGroup,
    [Parameter(Mandatory)] [string] $Region,
    [Parameter(Mandatory)] [string] $Script,
    [hashtable] $Environment = @{},
    [hashtable] $Tags = @{}
  )
  New-NetworkCheckTaskDefinition -Family $Family -Image $Image -ExecutionRoleArn $ExecutionRoleArn -TaskRoleArn $TaskRoleArn `
    -LogGroup $LogGroup -Region $Region -Script $Script -Environment $Environment -Tags $Tags -ContainerName 'federation-spike' -ListenPort 0
}

# The requirement each of federation-spike.sh's steps proves.
function Get-FederationSpikeItem([string] $Check) {
  switch ($Check) {
    'aws-token' { 'Req 5.3' }
    'other-audience' { 'Req 8.3' }
    'google-sts' { 'Req 5.5' }
    'impersonation' { 'Req 5.3' }
    'vertex-count-tokens' { 'Req 5.1' }
    default { 'Step 3' }
  }
}

Export-ModuleMember -Function Get-FederationSpikeTarget, Get-FederationSpikeInput, New-FederationSpikeTaskDefinition, Get-FederationSpikeItem
