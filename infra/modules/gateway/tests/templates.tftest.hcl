# Tests for gateway.yaml and the Google credential file (task 10.9, design: gateway.yaml).
# Mock AWS and random providers, no AWS calls. Each run renders the templates and reads
# the result back with yamldecode or jsondecode.

mock_provider "aws" {
  override_during = plan

  mock_resource "aws_db_instance" {
    defaults = { address = "claude-gateway.abc123.us-east-2.rds.amazonaws.com" }
  }
}

mock_provider "random" {}

# The state network prefix list's entries, as DOT Netops has them.
override_data {
  target = data.aws_ec2_managed_prefix_list.state_network
  values = {
    entries = [
      { cidr = "10.0.0.0/8", description = "" },
      { cidr = "192.168.0.0/16", description = "" },
    ]
  }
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

run "listener_and_access" {
  command = plan

  assert {
    # Requirements 2.5 and 3.8.
    condition = yamldecode(local.gateway_yaml).listen == {
      host            = "0.0.0.0"
      port            = 8080
      public_url      = "https://claude-gateway.internal.dot.state.oh.us"
      trusted_proxies = ["10.231.230.128/26", "10.231.231.128/26"]
    }
    error_message = "listen must bind 0.0.0.0:8080, with Production's https:// public URL and the load balancer subnets as trusted proxies."
  }
  assert {
    # Requirement 1.5: the same state network ranges the load balancer admits.
    condition     = yamldecode(local.gateway_yaml).access_control == { allow_cidrs = ["10.0.0.0/8", "192.168.0.0/16"] }
    error_message = "access_control.allow_cidrs must be the state network prefix list's entries."
  }
}

run "sign_in" {
  command = plan

  assert {
    # Requirements 6.7 and 6.9: the GCP build's settings, carried over.
    condition = yamldecode(local.gateway_yaml).oidc == {
      issuer                = "https://idp.example.test/oidc"
      client_id             = "prod-client-id"
      client_secret         = "$${OIDC_CLIENT_SECRET}"
      scopes                = ["openid", "profile", "email", "offline_access", "groups"]
      allowed_email_domains = ["example.test"]
      groups_claim          = "roles"
      userinfo_fallback     = true
    }
    error_message = "oidc must have the issuer, Production's client ID, the client secret as a reference, and the GCP build's scopes, domains, groups claim, and userinfo setting."
  }
  assert {
    # Requirement 6.6. Requirement 7.5: two keys, because the gateway signs with the first
    # and verifies with both, so the runbook can rotate the key without signing anyone out.
    condition = yamldecode(local.gateway_yaml).session == {
      jwt_secret = ["$${GATEWAY_JWT_SECRET}", "$${GATEWAY_JWT_SECRET_PREVIOUS}"]
      ttl_hours  = 1
    }
    error_message = "session must take the current and previous JWT secrets as references, in that order, and last 1 hour."
  }
}

# "" in the settings: the GCP build doesn't set it, so the gateway's default applies. The
# default scopes are openid, profile, email, and offline_access (Requirement 6.7).
run "sign_in_with_gateway_defaults" {
  command = plan

  variables {
    oidc = merge(yamldecode(file("tests/fixture-settings.yaml")).oidc, { scopes = "", allowed_email_domains = "", groups_claim = "", userinfo_fallback = "" })
  }

  assert {
    condition     = keys(yamldecode(local.gateway_yaml).oidc) == ["client_id", "client_secret", "issuer"]
    error_message = "With each OIDC option \"\", oidc must have only the issuer, client ID, and client secret."
  }
}

run "store" {
  command = plan

  assert {
    # Requirements 4.4 and 4.7. The RDS CA comes from NODE_EXTRA_CA_CERTS, so no sslrootcert.
    condition = yamldecode(local.gateway_yaml).store == {
      postgres_url            = "postgres://gateway@claude-gateway.abc123.us-east-2.rds.amazonaws.com:5432/claude_gateway?sslmode=verify-full"
      password                = "$${GATEWAY_DB_PASSWORD}"
      readiness_grace_seconds = 300
    }
    error_message = "store must reach the database as gateway with sslmode=verify-full and no sslrootcert, take the password as a reference, and keep reporting ready for 300 s."
  }
}

run "upstreams_with_the_bedrock_fallback" {
  command = plan

  assert {
    # Requirements 5.1, 5.9, and 5.14: Vertex AI's us endpoint, then Bedrock.
    condition = yamldecode(local.gateway_yaml).upstreams == [
      { name = "vertex-us", provider = "vertex", region = "us", project_id = "fixture-vertex-project", auth = {} },
      { name = "bedrock-fallback", provider = "bedrock", region = "us-east-2", auth = {} },
    ]
    error_message = "With bedrock.enabled: true, the upstreams must be vertex-us (region us) and then bedrock-fallback in bedrock.region."
  }
}

run "upstreams_without_the_bedrock_fallback" {
  command = plan

  variables {
    environment = "dev"
    settings    = yamldecode(file("tests/fixture-settings.yaml")).environments.dev
  }

  assert {
    # Requirement 5.15.
    condition = yamldecode(local.gateway_yaml).upstreams == [
      { name = "vertex-us", provider = "vertex", region = "us", project_id = "fixture-vertex-project", auth = {} },
    ]
    error_message = "With bedrock.enabled: false, the only upstream must be vertex-us."
  }
  assert {
    condition     = yamldecode(local.gateway_yaml).listen.public_url == "https://claude-gateway-dev.internal.dot.state.oh.us" && yamldecode(local.gateway_yaml).oidc.client_id == "dev-client-id"
    error_message = "Development's gateway.yaml must have its own public URL and client ID."
  }
}

run "models" {
  command = plan

  assert {
    # Requirement 5.10: only the allowed models, by their built-in IDs.
    condition = (
      yamldecode(local.gateway_yaml).auto_include_builtin_models == false &&
      yamldecode(local.gateway_yaml).models == [{ id = "claude-opus-4-8" }, { id = "claude-sonnet-4-8" }, { id = "claude-haiku-5-5" }]
    )
    error_message = "auto_include_builtin_models must be false, and models exactly models.allowed."
  }
  assert {
    # Requirements 9.5 and 12.4: no telemetry forwarding and no spend limits.
    condition = toset(keys(yamldecode(local.gateway_yaml))) == toset([
      "listen", "access_control", "oidc", "session", "store", "upstreams", "auto_include_builtin_models", "models", "managed",
    ])
    error_message = "gateway.yaml must have only listen, access_control, oidc, session, store, upstreams, the model list, and managed: no admin and no telemetry."
  }
}

# Design, gateway.yaml: the managed policies, each with the default models and with content
# logging off.
run "managed_policies" {
  command = plan

  assert {
    condition     = length(yamldecode(local.gateway_yaml).managed.policies) == 3
    error_message = "managed.policies must be the managed settings' three policies."
  }
  assert {
    # Requirement 9.8, in every policy, even one that turned a variable on.
    condition = alltrue([
      for p in yamldecode(local.gateway_yaml).managed.policies : alltrue([
        for k in ["OTEL_LOG_USER_PROMPTS", "OTEL_LOG_ASSISTANT_RESPONSES", "OTEL_LOG_TOOL_DETAILS", "OTEL_LOG_TOOL_CONTENT", "OTEL_LOG_RAW_API_BODIES"] :
        p.cli.env[k] == "0"
      ])
    ])
    error_message = "Every policy must set the five OTEL_LOG_* variables to \"0\"."
  }
  assert {
    # A policy's own default model stays; the others come from models.default_*.
    condition = [for p in yamldecode(local.gateway_yaml).managed.policies : {
      opus   = p.cli.env.ANTHROPIC_DEFAULT_OPUS_MODEL
      sonnet = p.cli.env.ANTHROPIC_DEFAULT_SONNET_MODEL
      haiku  = p.cli.env.ANTHROPIC_DEFAULT_HAIKU_MODEL
      }] == [
      { opus = "claude-opus-4-8", sonnet = "claude-sonnet-4-8", haiku = "claude-sonnet-4-8" },
      { opus = "claude-opus-4-8", sonnet = "claude-sonnet-4-8", haiku = "claude-haiku-5-5" },
      { opus = "claude-opus-4-8", sonnet = "claude-sonnet-4-8", haiku = "claude-haiku-5-5" },
    ]
    error_message = "Every policy must carry the three ANTHROPIC_DEFAULT_*_MODEL values, its own where it sets one and models.default_* otherwise."
  }
  assert {
    # Requirement 5.10, and the policies' own settings unchanged.
    condition = (
      yamldecode(local.gateway_yaml).managed.policies[2].match == {} &&
      yamldecode(local.gateway_yaml).managed.policies[2].cli.enforceAvailableModels == true &&
      yamldecode(local.gateway_yaml).managed.policies[0].match == { groups = ["contractors"] } &&
      yamldecode(local.gateway_yaml).managed.policies[0].cli.availableModels == ["claude-sonnet-4-8"] &&
      yamldecode(local.gateway_yaml).managed.policies[0].cli.permissions == { deny = ["WebFetch", "WebSearch"] }
    )
    error_message = "The policies must keep their own matches and settings, and the match: {} policy must set enforceAvailableModels: true."
  }
}

# A file that puts its settings under code, the recommended key, gets the variables there.
# A cli key beside it would stop the gateway at boot.
run "managed_policies_under_code" {
  command = plan

  variables {
    managed_settings = {
      policies = [
        { match = { groups = ["a"] }, desktop = {} },
        { match = {}, code = { enforceAvailableModels = true }, desktop = {} },
      ]
    }
  }

  assert {
    condition = alltrue([
      for p in yamldecode(local.gateway_yaml).managed.policies :
      !contains(keys(p), "cli") && p.code.env.OTEL_LOG_RAW_API_BODIES == "0" && p.code.env.ANTHROPIC_DEFAULT_OPUS_MODEL == "claude-opus-4-8"
    ])
    error_message = "Policies under code must get the variables under code, with no cli key added, including a policy that had no code block."
  }
}

run "managed_policies_mixing_cli_and_code" {
  command = plan

  variables {
    managed_settings = {
      policies = [
        { match = { groups = ["a"] }, cli = {} },
        { match = {}, code = { enforceAvailableModels = true } },
      ]
    }
  }

  # The gateway refuses to start on a file with both.
  expect_failures = [aws_ecs_task_definition.this]
}

run "google_credentials" {
  command = plan

  assert {
    # Requirement 5.3 and design, gateway.yaml: Workload Identity Federation, no key.
    condition = jsondecode(local.gcp_credentials_json) == {
      universe_domain                   = "googleapis.com"
      type                              = "external_account"
      audience                          = "//iam.googleapis.com/projects/100000000001/locations/global/workloadIdentityPools/aws-dot-web-internal/providers/claude-gateway-prod"
      subject_token_type                = "urn:ietf:params:oauth:token-type:jwt"
      token_url                         = "https://sts.googleapis.com/v1/token"
      service_account_impersonation_url = "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/vertex-prod@fixture-vertex-project.iam.gserviceaccount.com:generateAccessToken"
      credential_source                 = { file = "/run/gcp/token", format = { type = "text" } }
    }
    error_message = "The credential file must exchange /run/gcp/token at Production's provider and impersonate Production's service account."
  }
}
