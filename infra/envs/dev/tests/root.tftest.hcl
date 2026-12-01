# Tests for an environment root (task 10.13). This file is the same in infra/envs/dev and
# infra/envs/prod: each root's environment is the name of its folder, so a root that
# names the other environment fails here. infra/envs/roots.tests.ps1 checks what a plan
# can't show: the backend, the provider block, and what the module block passes.
#
# The gateway module and the network stack's state are replaced with fixed values. The
# module has its own tests, and config/settings.yaml still has values that stop its plan
# until the open questions are answered. Mock AWS provider, no AWS calls.

mock_provider "aws" {}

override_data {
  target = data.terraform_remote_state.network
  values = {
    outputs = {
      vpc_id            = "vpc-mock"
      vpc_cidr          = "10.231.230.0/23"
      app_subnet_ids    = ["subnet-app-az1", "subnet-app-az2"]
      alb_subnet_ids    = ["subnet-alb-az1", "subnet-alb-az2"]
      alb_subnet_cidrs  = ["10.231.230.128/26", "10.231.231.128/26"]
      data_subnet_ids   = ["subnet-data-az1", "subnet-data-az2"]
      tgw_attachment_id = "tgw-attach-mock"
    }
  }
}

override_module {
  target = module.gateway
  outputs = {
    alb_dns_name           = "internal-mock-alb.us-east-2.elb.amazonaws.com"
    task_role_arn          = "arn:aws:iam::577881328002:role/mock-task"
    oidc_secret_arn        = "arn:aws:secretsmanager:us-east-2:577881328002:secret:mock/oidc-client-secret-BBBBBB"
    acm_validation_records = [{ name = "_abc.mock.", type = "CNAME", value = "_def.mock.acm-validations.aws." }]
  }
}

run "environment" {
  command = plan

  assert {
    condition     = local.environment == basename(abspath("."))
    error_message = "The root in infra/envs/${basename(abspath("."))} must be that environment, not ${local.environment}."
  }
}

# Requirement 8.9.
run "default_tags" {
  command = plan

  assert {
    condition = local.default_tags == merge(yamldecode(file("../../../config/settings.yaml")).project.tags, {
      Environment    = basename(abspath("."))
      TerraformStack = "envs/${basename(abspath("."))}"
    })
    error_message = "Default tags must be project.tags plus Environment = ${basename(abspath("."))} and TerraformStack = envs/${basename(abspath("."))}."
  }
}

# Requirement 10.2: the module gets only this environment's section of the settings file.
run "environment_settings" {
  command = plan

  assert {
    condition     = local.environment_settings == yamldecode(file("../../../config/settings.yaml")).environments[basename(abspath("."))]
    error_message = "The module must get environments.${basename(abspath("."))} from config/settings.yaml, and nothing else."
  }
}

# Task 11 creates config/managed-settings.yaml. Until then the module gets null.
run "managed_settings" {
  command = plan

  assert {
    condition     = abspath(local.managed_settings_file) == abspath("../../../config/managed-settings.yaml")
    error_message = "The managed settings must come from config/managed-settings.yaml, next to the settings file."
  }
  assert {
    condition     = fileexists("../../../config/managed-settings.yaml") ? local.managed_settings == yamldecode(file("../../../config/managed-settings.yaml")) : local.managed_settings == null
    error_message = "The module must get config/managed-settings.yaml decoded, or null while it doesn't exist."
  }
}

# The network stack's state, where the network stack's backend keeps it.
run "network_state" {
  command = plan

  assert {
    condition = data.terraform_remote_state.network.config == {
      bucket  = yamldecode(file("../../../config/settings.yaml")).aws.state_bucket
      key     = "claude-gateway/network.tfstate"
      region  = yamldecode(file("../../../config/settings.yaml")).aws.region
      profile = yamldecode(file("../../../config/settings.yaml")).aws.sso_profile
    }
    error_message = "The network stack's state must be read from aws.state_bucket, under claude-gateway/network.tfstate, in aws.region, with aws.sso_profile."
  }
}

# The module's outputs, passed on for the operator: task 14 publishes the DNS records and
# sets the OIDC client secret, and the federation spikes run as the task role.
run "outputs" {
  command = plan

  assert {
    condition = (
      output.alb_dns_name == "internal-mock-alb.us-east-2.elb.amazonaws.com" &&
      output.task_role_arn == "arn:aws:iam::577881328002:role/mock-task" &&
      output.oidc_secret_arn == "arn:aws:secretsmanager:us-east-2:577881328002:secret:mock/oidc-client-secret-BBBBBB" &&
      output.acm_validation_records == [{ name = "_abc.mock.", type = "CNAME", value = "_def.mock.acm-validations.aws." }]
    )
    error_message = "The root must pass on each of the module's outputs under the same name."
  }
}
