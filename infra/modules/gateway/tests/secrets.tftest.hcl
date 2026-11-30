# Tests for the environment's secrets (task 10.7, design: Secrets). Mock AWS and random
# providers, no AWS calls. secrets.tests.ps1 checks what a plan can't show: where each
# write-only value comes from, that the OIDC client secret has none, and that the database
# password is written after the database.

mock_provider "aws" {
  override_during = plan

  mock_resource "aws_kms_key" {
    defaults = { key_id = "key-mock", arn = "arn:aws:kms:us-east-2:577881328002:key/key-mock" }
  }
}

mock_provider "random" {}

# AWS computes these, and the mock leaves a secret's ID unknown in a plan. A fixed value
# for each, so the tests can check which secret each value goes to.
override_resource {
  target          = aws_secretsmanager_secret.this["jwt-secret"]
  override_during = plan
  values          = { id = "arn:aws:secretsmanager:us-east-2:577881328002:secret:jwt-mock", arn = "arn:aws:secretsmanager:us-east-2:577881328002:secret:jwt-mock" }
}
override_resource {
  target          = aws_secretsmanager_secret.this["oidc-client-secret"]
  override_during = plan
  values          = { id = "arn:aws:secretsmanager:us-east-2:577881328002:secret:oidc-mock", arn = "arn:aws:secretsmanager:us-east-2:577881328002:secret:oidc-mock" }
}
override_resource {
  target          = aws_secretsmanager_secret.this["db-password"]
  override_during = plan
  values          = { id = "arn:aws:secretsmanager:us-east-2:577881328002:secret:db-mock", arn = "arn:aws:secretsmanager:us-east-2:577881328002:secret:db-mock" }
}

variables {
  environment      = "prod"
  project          = yamldecode(file("tests/fixture-settings.yaml")).project
  aws              = yamldecode(file("tests/fixture-settings.yaml")).aws
  netops           = yamldecode(file("tests/fixture-settings.yaml")).netops
  gcp              = yamldecode(file("tests/fixture-settings.yaml")).gcp
  oidc             = yamldecode(file("tests/fixture-settings.yaml")).oidc
  settings         = yamldecode(file("tests/fixture-settings.yaml")).environments.prod
  managed_settings = yamldecode(file("tests/fixture-managed-settings.yaml"))
  network = {
    vpc_id           = "vpc-mock"
    app_subnet_ids   = ["subnet-app-az1", "subnet-app-az2"]
    alb_subnet_ids   = ["subnet-alb-az1", "subnet-alb-az2"]
    alb_subnet_cidrs = ["10.231.230.128/26", "10.231.231.128/26"]
    data_subnet_ids  = ["subnet-data-az1", "subnet-data-az2"]
  }
}

run "secrets" {
  command = plan

  assert {
    # Requirement 7.1: the JWT signing secret, the OIDC client secret, and the database password.
    condition = toset([for s in aws_secretsmanager_secret.this : s.name]) == toset([
      "claude-gateway-prod/jwt-secret",
      "claude-gateway-prod/oidc-client-secret",
      "claude-gateway-prod/db-password",
    ])
    error_message = "The environment must have exactly three secrets: claude-gateway-prod/jwt-secret, /oidc-client-secret, and /db-password."
  }
  assert {
    condition = alltrue([
      for s in aws_secretsmanager_secret.this :
      s.kms_key_id == "arn:aws:kms:us-east-2:577881328002:key/key-mock" && s.recovery_window_in_days == 7
    ])
    error_message = "Each secret must be encrypted with the environment's key and have a 7-day recovery window."
  }
  assert {
    condition     = alltrue([for s in aws_secretsmanager_secret.this : s.tags.Name == s.name])
    error_message = "Each secret's Name tag must be its name (design: Tags)."
  }
}

# Design, Secrets: Terraform writes the first JWT secret and never rewrites it. The runbook
# rotates it by hand.
run "jwt_secret_value" {
  command = plan

  # A database password rotation mustn't rewrite the JWT secret.
  variables {
    settings = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.prod, {
      database = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.prod.database, { credential_generation = 2 })
    })
  }

  assert {
    condition = (
      aws_secretsmanager_secret_version.jwt.secret_id == "arn:aws:secretsmanager:us-east-2:577881328002:secret:jwt-mock" &&
      aws_secretsmanager_secret_version.jwt.secret_string == null &&
      aws_secretsmanager_secret_version.jwt.secret_binary == null &&
      aws_secretsmanager_secret_version.jwt.secret_string_wo_version == 1
    )
    error_message = "The JWT secret's value must be write-only, at version 1, in claude-gateway-prod/jwt-secret."
  }
}

# Design, Secrets: the same value and version as the database's password_wo, so
# incrementing database.credential_generation rotates both.
run "database_password_value" {
  command = plan

  variables {
    settings = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.prod, {
      database = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.prod.database, { credential_generation = 2 })
    })
  }

  assert {
    condition = (
      aws_secretsmanager_secret_version.db_password.secret_id == "arn:aws:secretsmanager:us-east-2:577881328002:secret:db-mock" &&
      aws_secretsmanager_secret_version.db_password.secret_string == null &&
      aws_secretsmanager_secret_version.db_password.secret_binary == null
    )
    error_message = "The database password's value must be write-only, in claude-gateway-prod/db-password."
  }
  assert {
    condition     = aws_secretsmanager_secret_version.db_password.secret_string_wo_version == 2 && aws_db_instance.this.password_wo_version == 2
    error_message = "The database password secret and the database must both take their version from database.credential_generation."
  }
}

# Requirement 7.2: Development's secrets are its own.
run "development_secrets" {
  command = plan

  variables {
    environment = "dev"
    settings    = yamldecode(file("tests/fixture-settings.yaml")).environments.dev
  }

  assert {
    condition = toset([for s in aws_secretsmanager_secret.this : s.name]) == toset([
      "claude-gateway-dev/jwt-secret",
      "claude-gateway-dev/oidc-client-secret",
      "claude-gateway-dev/db-password",
    ])
    error_message = "Development's secrets must be claude-gateway-dev/jwt-secret, /oidc-client-secret, and /db-password."
  }
}

# Design, D7: without the environment's key, Secrets Manager uses its AWS-managed key.
run "secrets_with_aws_managed_keys" {
  command = plan

  variables {
    settings = merge(yamldecode(file("tests/fixture-settings.yaml")).environments.prod, { use_customer_managed_key = false })
  }

  assert {
    condition     = length(aws_secretsmanager_secret.this) == 3 && alltrue([for s in aws_secretsmanager_secret.this : s.kms_key_id == null])
    error_message = "With use_customer_managed_key: false, the three secrets must name no KMS key."
  }
}
