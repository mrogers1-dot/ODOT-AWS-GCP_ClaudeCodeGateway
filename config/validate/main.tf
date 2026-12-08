# Checks config/settings.yaml with Terraform's own YAML parser, the same one every
# stack uses to read it. Run it through ..\validate.ps1, which also lists values that
# are still null. This configuration has no providers and creates nothing.

terraform {
  required_version = ">= 1.11"
}

variable "settings_path" {
  description = "Path to the settings file to check."
  type        = string
  default     = "../settings.yaml"
}

variable "managed_settings_path" {
  description = "Path to managed-settings.yaml (task 11), or \"\" while it doesn't exist."
  type        = string
  default     = ""
}

variable "gcp_build_managed_settings_path" {
  description = "Path to managed-settings.gcp-build.yaml, the GCP build's managed block copied unchanged."
  type        = string
  default     = ""
}

locals {
  # The managed settings policies: the GCP build's, with task 11's changes. Each policy's
  # Claude Code settings are under code, cli, or settings, as in the gateway module.
  managed          = var.managed_settings_path == "" ? null : yamldecode(file(var.managed_settings_path))
  gcp_build        = var.gcp_build_managed_settings_path != "" && fileexists(var.gcp_build_managed_settings_path) ? yamldecode(file(var.gcp_build_managed_settings_path)) : null
  managed_policies = try(local.managed.policies, [])
  managed_blocks   = [for p in local.managed_policies : try(p.code, p.cli, p.settings, {})]
  # Requirement 5.8: each policy's availableModels, model, and ANTHROPIC_DEFAULT_*_MODEL
  # values, as "managed policy <n>: <id>". The aliases opus, sonnet, and haiku resolve to
  # the policy's or the environment's default models, which are checked themselves, and
  # fable resolves to claude-fable-5, so they pass.
  managed_aliases = ["opus", "sonnet", "haiku", "fable"]
  managed_models = flatten([
    for i, b in local.managed_blocks : [
      for id in concat(
        try(b.availableModels, []),
        [try(b.model, null)],
        [for k in ["ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL", "ANTHROPIC_DEFAULT_HAIKU_MODEL"] : try(b.env[k], null)],
      ) : "managed policy ${i + 1}: ${id}" if id != null && !contains(local.managed_aliases, id)
    ]
  ])
  # Requirement 5.12: the match: {} catch-all, which every signed-in developer matches.
  managed_catch_alls = [for i, p in local.managed_policies : i if try(p.match == {}, false)]
  # try, not a conditional: a conditional needs both results to have one type.
  catch_all_policy = try(local.managed_policies[local.managed_catch_alls[0]], null)
  catch_all_block  = try(local.managed_blocks[local.managed_catch_alls[0]], null)
  catch_all_key    = try([for k in ["code", "cli", "settings"] : k if contains(keys(local.catch_all_policy), k)][0], null)

  # Requirement 5.13: a catch-all added because the GCP build has none sets only
  # enforceAvailableModels and the env values the module sets in every policy anyway, so it
  # grants no models or permissions. managed-settings.gcp-build.yaml shows whether it was
  # added. Each extra key is named by its path, such as cli.permissions.
  catch_all_added = local.gcp_build != null && !anytrue([for p in try(local.gcp_build.policies, []) : try(p.match == {}, false)])
  catch_all_env_keys = [
    "ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL", "ANTHROPIC_DEFAULT_HAIKU_MODEL",
    "OTEL_LOG_USER_PROMPTS", "OTEL_LOG_ASSISTANT_RESPONSES", "OTEL_LOG_TOOL_DETAILS", "OTEL_LOG_TOOL_CONTENT", "OTEL_LOG_RAW_API_BODIES",
  ]
  catch_all_extra_keys = sort(concat(
    [for k in try(keys(local.catch_all_policy), []) : k if k != "match" && k != local.catch_all_key],
    [for k in try(keys(local.catch_all_block), []) : "${local.catch_all_key}.${k}" if !contains(["enforceAvailableModels", "env"], k)],
    [for k in try(keys(local.catch_all_block.env), []) : "${local.catch_all_key}.env.${k}" if !contains(local.catch_all_env_keys, k)],
  ))
}

locals {
  s    = yamldecode(file(var.settings_path))
  envs = local.s.environments
  azs  = local.s.network.availability_zones

  # Retention periods CloudWatch Logs accepts.
  cloudwatch_retention_days = [1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653]

  # Every subnet, with the AZ block it must sit inside.
  subnets = flatten([
    for az in local.azs : [
      for tier, cidr in az.subnets : { name = "${az.id} ${tier}", cidr = cidr, block = az.cidr }
    ]
  ])

  all_cidrs     = concat([local.s.network.vpc_cidr], [for az in local.azs : az.cidr], [for sn in local.subnets : sn.cidr])
  invalid_cidrs = [for c in local.all_cidrs : tostring(c) if !can(cidrnetmask(c))]

  # Block "outer" contains block "inner" when inner's prefix is at least as long and
  # inner's address, cut to outer's prefix length, is outer's network address.
  az_outside_vpc = [
    for az in local.azs : "${az.id} ${az.cidr}" if !try(
      tonumber(split("/", az.cidr)[1]) >= tonumber(split("/", local.s.network.vpc_cidr)[1]) &&
      cidrhost("${split("/", az.cidr)[0]}/${split("/", local.s.network.vpc_cidr)[1]}", 0) == cidrhost(local.s.network.vpc_cidr, 0),
      false
    )
  ]

  subnet_outside_az = [
    for sn in local.subnets : "${sn.name} ${sn.cidr}" if !try(
      tonumber(split("/", sn.cidr)[1]) >= tonumber(split("/", sn.block)[1]) &&
      cidrhost("${split("/", sn.cidr)[0]}/${split("/", sn.block)[1]}", 0) == cidrhost(sn.block, 0),
      false
    )
  ]

  # Two CIDR blocks overlap exactly when one contains the other.
  overlapping_subnets = flatten([
    for i, a in local.subnets : [
      for j, b in local.subnets : "${a.name} ${a.cidr} and ${b.name} ${b.cidr}" if j > i && try(
        (
          tonumber(split("/", b.cidr)[1]) >= tonumber(split("/", a.cidr)[1]) &&
          cidrhost("${split("/", b.cidr)[0]}/${split("/", a.cidr)[1]}", 0) == cidrhost(a.cidr, 0)
          ) || (
          tonumber(split("/", a.cidr)[1]) >= tonumber(split("/", b.cidr)[1]) &&
          cidrhost("${split("/", a.cidr)[0]}/${split("/", b.cidr)[1]}", 0) == cidrhost(b.cidr, 0)
        ),
        false
      )
    ]
  ])

  az_ids = [for az in local.azs : az.id]

  hostnames     = { for env, e in local.envs : env => e.hostname }
  bad_hostnames = [for env, h in local.hostnames : "${env}: ${h}" if !can(regex("^[a-z0-9-]+\\.internal\\.dot\\.state\\.oh\\.us$", h))]

  alert_lists = flatten([
    for env, e in local.envs : [
      { name = "${env} critical", emails = try(e.alerts.critical_emails, null) },
      { name = "${env} warning", emails = try(e.alerts.warning_emails, null) },
    ]
  ])
  empty_alert_lists = [for l in local.alert_lists : l.name if try(length(l.emails), 0) == 0]
  bad_emails = flatten([
    for l in local.alert_lists : [
      for m in try(tolist(l.emails), []) : "${l.name}: ${m}" if !can(regex("^[^@\\s]+@[^@\\s]+\\.[A-Za-z]{2,}$", m))
    ]
  ])

  bad_task_counts = [for env, e in local.envs : env if !try(e.gateway.min_tasks >= 1 && e.gateway.min_tasks <= e.gateway.max_tasks, false)]
  bad_session_ttl = [for env, e in local.envs : env if !try(e.gateway.session_ttl_hours >= 1 && e.gateway.session_ttl_hours <= 24, false)]

  # The database password's rotation count, the version of its write-only value.
  bad_credential_generation = [
    for env, e in local.envs : env
    if !try(e.database.credential_generation >= 1 && floor(e.database.credential_generation) == e.database.credential_generation, false)
  ]

  # Requirement 8.12: whether Inspector's findings alert this environment's warning topic.
  bad_inspector_findings = [for env, e in local.envs : env if !try(e.alerts.inspector_findings == true || e.alerts.inspector_findings == false, false)]

  digests = flatten([
    for env, e in local.envs : [
      { name = "${env} gateway", value = try(e.gateway.gateway_image_digest, null) },
      { name = "${env} token refresher", value = try(e.gateway.refresher_image_digest, null) },
    ]
  ])
  bad_digests = [for d in local.digests : d.name if d.value != null && !can(regex("^sha256:[0-9a-f]{64}$", d.value))]

  retention_values = concat(
    [{ name = "network flow logs", days = try(local.s.network.flow_log_retention_days, null) }],
    [for env, e in local.envs : { name = "${env} logs", days = try(e.logs.retention_days, null) }],
  )
  bad_retention = [for r in local.retention_values : r.name if !try(contains(local.cloudwatch_retention_days, r.days), false)]

  # Requirement 5.14: the Bedrock fallback is on or off per environment, and when it's on
  # it runs in a US region, so the gateway can use only us.anthropic.* inference profiles.
  bad_bedrock = [
    for env, e in local.envs : "${env}: enabled ${try(e.bedrock.enabled, "missing")}, region ${try(e.bedrock.region, "missing")}"
    if !try(
      e.bedrock.enabled == false || (e.bedrock.enabled == true && can(regex("^us-(east|west)-[0-9]$", e.bedrock.region))),
      false
    )
  ]

  # Requirements 6.7 and 6.9: the OIDC settings copied from the GCP build. null is pending,
  # and "" means the GCP build doesn't set it, so the gateway's default applies.
  oidc_unset = { for k in ["scopes", "allowed_email_domains", "groups_claim", "userinfo_fallback"] : k => try(local.s.oidc[k] == null || local.s.oidc[k] == "", true) }
  # The gateway requires openid, and offline_access gives the refresh tokens that renew
  # sessions without a browser sign-in each hour.
  oidc_scopes_ok = local.oidc_unset.scopes || try(
    length(local.s.oidc.scopes) > 0 && alltrue([for s in local.s.oidc.scopes : can(regex("^\\S+$", s))]) &&
    contains(local.s.oidc.scopes, "openid") && contains(local.s.oidc.scopes, "offline_access"),
    false
  )
  # Bare domains: the gateway refuses to start on one with an @ or a space.
  oidc_domains_ok = local.oidc_unset.allowed_email_domains || try(
    length(local.s.oidc.allowed_email_domains) > 0 &&
    alltrue([for d in local.s.oidc.allowed_email_domains : can(regex("^(?i)[a-z0-9-]+(\\.[a-z0-9-]+)+$", d))]),
    false
  )
  # A flat claim name or a JSON pointer, such as /resource_access/gateway/roles.
  oidc_groups_claim_ok = local.oidc_unset.groups_claim || try(can(regex("^\\S+$", local.s.oidc.groups_claim)), false)
  oidc_userinfo_ok     = local.oidc_unset.userinfo_fallback || try(local.s.oidc.userinfo_fallback == true || local.s.oidc.userinfo_fallback == false, false)

  # Requirement 8.9: the shared tags in the settings file. Each stack adds Environment and
  # TerraformStack itself.
  tag_keys = join(",", sort(keys(try(local.s.project.tags, {}))))

  # Requirements 5.1 and 5.9: the Vertex AI US multi-region endpoint, never global.
  vertex_primary     = { for env, e in local.envs : env => try(e.gcp.vertex_region, null) }
  bad_vertex_primary = [for env, r in local.vertex_primary : "${env}: ${r}" if r != null && r != "us"]

  # Requirement 5.8: every model developers can use is Claude 4.7 or later, because the us
  # endpoint serves nothing older. Model IDs look like claude-opus-4-8, claude-fable-5, or
  # claude-sonnet-4-5@20250929; an ID in any other form is rejected too.
  model_id_pattern = "^claude-(opus|sonnet|haiku|fable)-([0-9]+)(?:-([0-9]{1,2}))?(?:[-@][0-9]{8})?$"
  allowed_models   = { for env, e in local.envs : env => try(coalescelist(tolist(e.models.allowed), []), []) }
  env_models = distinct(concat(flatten([
    for env, e in local.envs : [
      for id in concat(
        local.allowed_models[env],
        [for k in ["default_opus", "default_sonnet", "default_haiku"] : try(e.models[k], null)],
      ) : "${env}: ${id}" if id != null
    ]
  ]), local.managed_models))
  # For each "env: id", the regex captures [family, major, minor]; null if the ID doesn't match.
  model_parts = { for m in local.env_models : m => try(regex(local.model_id_pattern, split(": ", m)[1]), null) }
  old_models = [for m, v in local.model_parts : m if !try(
    tonumber(v[1]) > 4 || (tonumber(v[1]) == 4 && tonumber(coalesce(v[2], "0")) >= 7),
    false
  )]

  # Requirement 5.10: sessions start on, and background tasks use, the default models, so
  # each one must be in the allowed list or those requests get 400.
  defaults_not_allowed = flatten([
    for env, e in local.envs : [
      for k in ["default_opus", "default_sonnet", "default_haiku"] : "${env} ${k}: ${e.models[k]}"
      if try(e.models[k] != null && !contains(local.allowed_models[env], e.models[k]), false)
    ]
  ])
}

output "result" {
  value = "All format checks passed."

  precondition {
    condition     = can(regex("^[0-9]{12}$", local.s.aws.account_id))
    error_message = "aws.account_id must be a 12-digit string in quotes."
  }
  precondition {
    condition     = local.s.aws.region == "us-east-2"
    error_message = "aws.region must be us-east-2, where the DOT Netops Transit Gateway is."
  }
  precondition {
    condition     = join(",", sort(keys(local.envs))) == "dev,prod"
    error_message = "environments must have exactly two entries, prod and dev (Requirement 13.1)."
  }
  precondition {
    condition     = length(local.invalid_cidrs) == 0
    error_message = "Not valid CIDR blocks: ${join(", ", local.invalid_cidrs)}."
  }
  precondition {
    condition     = length(local.az_ids) == 2 && length(distinct(local.az_ids)) == 2 && alltrue([for id in local.az_ids : can(regex("^use2-az[0-9]+$", id))])
    error_message = "network.availability_zones must list exactly two different us-east-2 AZ IDs, such as use2-az1 (Requirement 14.2)."
  }
  precondition {
    condition     = length(local.az_outside_vpc) == 0
    error_message = "AZ blocks outside network.vpc_cidr: ${join("; ", local.az_outside_vpc)}."
  }
  precondition {
    condition     = length(local.subnet_outside_az) == 0
    error_message = "Subnets outside their AZ block: ${join("; ", local.subnet_outside_az)}."
  }
  precondition {
    condition     = length(local.overlapping_subnets) == 0
    error_message = "Overlapping subnets: ${join("; ", local.overlapping_subnets)}."
  }
  precondition {
    condition     = length(local.bad_hostnames) == 0
    error_message = "Hostnames must look like <name>.internal.dot.state.oh.us: ${join("; ", local.bad_hostnames)}."
  }
  precondition {
    condition     = length(distinct(values(local.hostnames))) == length(local.hostnames)
    error_message = "Each environment needs its own hostname."
  }
  precondition {
    condition     = length(local.empty_alert_lists) == 0
    error_message = "Alert lists with no addresses: ${join(", ", local.empty_alert_lists)}."
  }
  precondition {
    condition     = length(local.bad_emails) == 0
    error_message = "Not valid email addresses: ${join("; ", local.bad_emails)}."
  }
  precondition {
    condition     = length(local.bad_task_counts) == 0
    error_message = "gateway.min_tasks must be at least 1 and no more than max_tasks in: ${join(", ", local.bad_task_counts)}."
  }
  precondition {
    condition     = try(local.envs.prod.gateway.min_tasks >= 2, false)
    error_message = "environments.prod.gateway.min_tasks must be at least 2 (Requirement 3.3)."
  }
  precondition {
    condition     = try(local.envs.prod.database.multi_az == true, false)
    error_message = "environments.prod.database.multi_az must be true (Requirement 4.1)."
  }
  precondition {
    condition     = length(local.bad_inspector_findings) == 0
    error_message = "alerts.inspector_findings must be true or false in: ${join(", ", local.bad_inspector_findings)}."
  }
  precondition {
    condition     = length(local.bad_session_ttl) == 0
    error_message = "gateway.session_ttl_hours must be 1 to 24 in: ${join(", ", local.bad_session_ttl)}."
  }
  precondition {
    condition     = length(local.bad_credential_generation) == 0
    error_message = "database.credential_generation must be a whole number of at least 1 in: ${join(", ", local.bad_credential_generation)}."
  }
  precondition {
    condition     = length(local.bad_retention) == 0
    error_message = "Log retention must be a value CloudWatch Logs accepts (for example 30) for: ${join(", ", local.bad_retention)}."
  }
  precondition {
    condition     = length(local.bad_vertex_primary) == 0
    error_message = "Not valid gcp.vertex_region: ${join("; ", local.bad_vertex_primary)}. It must be null or us, the Vertex AI US multi-region endpoint, never global (Requirements 5.1 and 5.9)."
  }
  precondition {
    condition     = length(local.old_models) == 0
    error_message = "Not valid models: ${join("; ", local.old_models)}. Every model must be a Claude model at version 4.7 or later, such as claude-opus-4-8 or claude-haiku-5-5, because the us endpoint serves nothing older (Requirement 5.8)."
  }
  precondition {
    condition     = local.managed == null || local.gcp_build != null
    error_message = "managed-settings.yaml needs managed-settings.gcp-build.yaml next to it: the GCP build's managed block, copied unchanged. It shows whether the catch-all was added (Requirement 5.13)."
  }
  precondition {
    condition     = local.managed == null || length(local.managed_catch_alls) > 0
    error_message = "managed-settings.yaml has no match: {} catch-all policy. Add one last, so every signed-in developer gets the default models, enforceAvailableModels: true, and the content-logging settings (Requirement 5.12)."
  }
  precondition {
    condition     = length(local.managed_catch_alls) <= 1 && alltrue([for i in local.managed_catch_alls : i == length(local.managed_policies) - 1])
    error_message = "managed-settings.yaml's match: {} catch-all must be the last policy, and the only one, because the gateway uses the first policy a developer matches. It's policy ${join(" and ", [for i in local.managed_catch_alls : i + 1])} of ${length(local.managed_policies)}."
  }
  precondition {
    condition     = length(local.managed_catch_alls) == 0 || try(local.catch_all_block.enforceAvailableModels == true, false)
    error_message = "managed-settings.yaml's match: {} catch-all must set enforceAvailableModels: true (Requirement 5.10)."
  }
  precondition {
    condition     = !local.catch_all_added || length(local.catch_all_extra_keys) == 0
    error_message = "managed-settings.yaml's match: {} catch-all was added, because the GCP build has none, so it must set only enforceAvailableModels, and in env only the ANTHROPIC_DEFAULT_*_MODEL and OTEL_LOG_* values (Requirement 5.13). It also sets: ${join(", ", local.catch_all_extra_keys)}."
  }
  precondition {
    condition     = length(local.defaults_not_allowed) == 0
    error_message = "Not valid default models: ${join("; ", local.defaults_not_allowed)}. Each default model must also be in models.allowed (Requirement 5.10)."
  }
  precondition {
    condition     = local.tag_keys == "ManagedBy,Owner,Project"
    error_message = "Not valid project.tags keys: ${local.tag_keys}. They must be exactly Project, Owner, and ManagedBy (Requirement 8.9). Each stack adds Environment and TerraformStack."
  }
  precondition {
    condition     = length(local.bad_bedrock) == 0
    error_message = "Not valid bedrock settings: ${join("; ", local.bad_bedrock)}. Each environment's bedrock.enabled must be true or false, and when it's true, bedrock.region must be a US region such as us-east-2 (Requirement 5.14)."
  }
  precondition {
    condition     = local.oidc_scopes_ok
    error_message = "oidc.scopes must include openid and offline_access, or be \"\" for the gateway's default, which does (Requirement 6.7)."
  }
  precondition {
    condition     = local.oidc_domains_ok
    error_message = "oidc.allowed_email_domains must be bare domains, such as dot.ohio.gov, or \"\" for none."
  }
  precondition {
    condition     = local.oidc_groups_claim_ok
    error_message = "oidc.groups_claim must be a claim name or a JSON pointer, with no spaces, or \"\" for the default, groups."
  }
  precondition {
    condition     = local.oidc_userinfo_ok
    error_message = "oidc.userinfo_fallback must be true or false, or \"\" for the default, false."
  }
  precondition {
    condition     = length(local.bad_digests) == 0
    error_message = "Image digests must be null or sha256:<64 hex characters> for: ${join(", ", local.bad_digests)}."
  }
}
