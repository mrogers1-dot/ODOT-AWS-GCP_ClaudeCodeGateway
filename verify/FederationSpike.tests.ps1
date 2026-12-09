# Tests for verify/FederationSpike.psm1 (tasks 13 and 17): the federation spike's logic
# that needs no AWS call.
#
# Run with .\test.ps1 at the repository root.
BeforeAll {
  Import-Module (Join-Path $PSScriptRoot 'FederationSpike.psm1') -Force
  Import-Module (Join-Path $PSScriptRoot 'NetworkCheck.psm1') -Force
}

Describe 'Get-FederationSpikeInput' {
  BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\infra\tests\TerraformCode.psm1') -Force
    # The settings file as it is today, with the Google values still null.
    $script:pending = Read-Settings
    # The same with every value the spike needs filled in.
    function Get-ReadySettings {
      $s = Read-Settings
      $s.gcp.pool_project_number = '123456789012'
      foreach ($env in 'dev', 'prod') {
        $s.environments.$env.gcp.vertex_project_id = 'odot-claude'
        $s.environments.$env.gcp.service_account_email = "claude-gateway-$env@odot-claude.iam.gserviceaccount.com"
        $s.environments.$env.models.default_sonnet = 'claude-sonnet-5-5'
      }
      $s
    }
  }

  It 'lists every value the spike needs that''s still null, by its settings path' {
    $i = Get-FederationSpikeInput -Settings $pending -Environment 'dev'
    $i.Missing | Should -Be @(
      'gcp.pool_project_number'
      'environments.dev.gcp.vertex_project_id'
      'environments.dev.gcp.service_account_email'
      'environments.dev.models.default_sonnet'
    )
  }

  It 'builds the provider and audiences the way the module''s token policy does, for <Env>' -ForEach @(
    @{ Env = 'dev'; Own = 'claude-gateway-dev'; Other = 'claude-gateway-prod' }
    @{ Env = 'prod'; Own = 'claude-gateway-prod'; Other = 'claude-gateway-dev' }
  ) {
    $i = Get-FederationSpikeInput -Settings (Get-ReadySettings) -Environment $Env
    $i.Missing | Should -BeNullOrEmpty
    $pool = '//iam.googleapis.com/projects/123456789012/locations/global/workloadIdentityPools/aws-dot-web-internal/providers'
    $i.Provider | Should -Be "$pool/$Own"
    $i.Audience | Should -Be "https:$pool/$Own"
    $i.OtherAudience | Should -Be "https:$pool/$Other"
    $i.ServiceAccount | Should -Be "claude-gateway-$Env@odot-claude.iam.gserviceaccount.com"
    $i.Model | Should -Be 'claude-sonnet-5-5'
    $i.ImageDigest | Should -Be (Read-Settings).environments.dev.gateway.refresher_image_digest -Because 'both environments run the same token-refresher image'
  }

  It 'takes -Model in place of a default model that''s still null' {
    $s = Get-ReadySettings
    $s.environments.dev.models.default_sonnet = $null
    (Get-FederationSpikeInput -Settings $s -Environment 'dev').Missing | Should -Be 'environments.dev.models.default_sonnet'
    $i = Get-FederationSpikeInput -Settings $s -Environment 'dev' -Model 'claude-opus-5-5'
    $i.Missing | Should -BeNullOrEmpty
    $i.Model | Should -Be 'claude-opus-5-5'
  }
}

Describe 'New-FederationSpikeTaskDefinition' {
  BeforeAll {
    $script:td = New-FederationSpikeTaskDefinition -Family 'claude-gateway-dev-federation-spike' `
      -Image '577881328002.dkr.ecr.us-east-2.amazonaws.com/claude-gateway-token-refresher@sha256:abc' `
      -ExecutionRoleArn 'arn:aws:iam::577881328002:role/claude-gateway-dev-exec' -TaskRoleArn 'arn:aws:iam::577881328002:role/claude-gateway-dev-task' `
      -LogGroup '/ecs/claude-gateway-dev' -Region 'us-east-2' -Script 'echo spike' -Environment @{ GCP_TOKEN_AUDIENCE = 'https://iam.googleapis.com/x' } -Tags @{ Name = 'x' }
    $script:container = $td.containerDefinitions[0]
  }

  It 'runs with the environment''s task role, whose token policy is what the spike tests' {
    $td.taskRoleArn | Should -Be 'arn:aws:iam::577881328002:role/claude-gateway-dev-task'
    $td.executionRoleArn | Should -Be 'arn:aws:iam::577881328002:role/claude-gateway-dev-exec'
  }

  It 'runs the script as user 65532 on a read-only root filesystem, with no listener, logging under federation-spike' {
    $container.name | Should -Be 'federation-spike'
    $container.user | Should -Be '65532:65532'
    $container.readonlyRootFilesystem | Should -BeTrue
    $container.entryPoint | Should -Be '/bin/sh', '-c'
    $container.command | Should -Be 'echo spike'
    $container.Contains('portMappings') | Should -BeFalse
    $container.Contains('systemControls') | Should -BeFalse
    $container.logConfiguration.options.'awslogs-stream-prefix' | Should -Be 'federation-spike'
    $container.environment | Should -HaveCount 1
    $container.environment[0].name | Should -Be 'GCP_TOKEN_AUDIENCE'
  }
}

Describe 'Get-FederationSpikeTarget' {
  It 'is the network check''s targets plus the task role and its token policy' {
    $targets = @(Get-FederationSpikeTarget)
    $targets | Should -Be (@(Get-NetworkCheckTarget) + @('module.gateway.aws_iam_role.task', 'module.gateway.aws_iam_role_policy.task'))
  }
}
