# One environment's stack: the gateway module, with this environment's settings and the
# network stack's outputs. infra/envs/dev and infra/envs/prod differ only in the
# environment's name and the state key (Requirement 10.2), which infra/envs/roots.tests.ps1
# checks.

locals {
  environment = "prod"

  # Every setting comes from config/settings.yaml, decoded once (design: Settings file).
  config_dir = "${path.module}/../../../config"
  settings   = yamldecode(file("${local.config_dir}/settings.yaml"))

  # Requirement 10.2: the module gets only this environment's section.
  environment_settings = local.settings.environments[local.environment]

  # The GCP build's managed settings policies, which task 11 copies next to the settings
  # file. null until then, which the module's task definition reports.
  managed_settings_file = "${local.config_dir}/managed-settings.yaml"
  managed_settings      = fileexists(local.managed_settings_file) ? yamldecode(file(local.managed_settings_file)) : null

  # Requirement 8.9: the shared tags, plus the two every stack sets itself.
  default_tags = merge(local.settings.project.tags, {
    Environment    = local.environment
    TerraformStack = "envs/${local.environment}"
  })
}

# The shared VPC and subnets, where the network stack's backend keeps them.
data "terraform_remote_state" "network" {
  backend = "s3"
  config = {
    bucket  = local.settings.aws.state_bucket
    key     = "claude-gateway/network.tfstate"
    region  = local.settings.aws.region
    profile = local.settings.aws.sso_profile
  }
}

# By relative path, so both environments run the same code (design: Terraform layout).
# The module's types drop what it doesn't use, such as project.tags, which the provider's
# default tags apply.
module "gateway" {
  source = "../../modules/gateway"

  environment      = local.environment
  settings         = local.environment_settings
  managed_settings = local.managed_settings
  network          = data.terraform_remote_state.network.outputs
  project          = local.settings.project
  aws              = local.settings.aws
  netops           = local.settings.netops
  gcp              = local.settings.gcp
  oidc             = local.settings.oidc
}
