# Every value this module uses comes from its inputs, which come from config/settings.yaml.
# Resources read settings only through these locals, never var.settings directly, so this
# file shows everything the module takes from the settings file.

locals {
  # claude-gateway-prod or claude-gateway-dev: the name of nearly every resource.
  name = "${var.project.name}-${var.environment}"
  # Names that policies refer to before the resources exist: the key policy names the log
  # groups, RDS creates its log groups under its instance identifier, and the access log
  # bucket's policy names the bucket. Bucket names are global, so it carries the account.
  log_group_name  = "/ecs/${local.name}"
  db_identifier   = local.name
  alb_logs_bucket = "${local.name}-alb-logs-${local.account_id}"
  # The image repositories both environments pull from, which the bootstrap stack creates
  # with these names: the gateway's and the token refresher's.
  repositories = {
    gateway   = var.project.name
    refresher = "${var.project.name}-token-refresher"
  }
  # Where this environment's settings are in config/settings.yaml, for error messages.
  env_path = "environments.${var.environment}"

  # The gateway's hostname (Requirement 13.2), which the certificate names.
  hostname = var.settings.hostname

  # How long the environment keeps its logs: CloudWatch log groups and ALB access logs.
  log_retention_days = var.settings.logs.retention_days

  # The database's class, availability, storage, backups, and maintenance (Requirement
  # 13.6), and credential_generation, the password's rotation count.
  database = var.settings.database

  # The most gateway tasks autoscaling may run (Requirement 3.3).
  max_tasks = var.settings.gateway.max_tasks

  # The Bedrock fallback (Requirements 5.14 and 5.15): whether it's on, and the US region
  # the gateway calls it in.
  bedrock = var.settings.bedrock

  account_id = var.aws.account_id
  region     = var.aws.region

  # Design, D7: false switches the environment back to AWS-managed keys.
  use_customer_managed_key = var.settings.use_customer_managed_key

  # DOT Netops' prefix list for the state network, the only source the load balancer
  # admits (Requirement 1.4). Referenced, never changed (Requirement 10.3).
  state_network_prefix_list_id = var.netops.state_network_prefix_list_id

  # The task's size (Requirement 13.6).
  task_cpu        = var.settings.gateway.cpu
  task_memory_mib = var.settings.gateway.memory_mib

  # Settings that are null until an open question is answered, keyed by their path in the
  # settings file. A resource that needs one refuses to plan while it's null (Requirement
  # 10.6), and names it. The resources the network check applies need none of them.

  # The Google audience: the task role's token policy and the refresher name it.
  google_audience_settings = {
    "gcp.pool_project_number"                             = var.gcp.pool_project_number
    "gcp.workload_identity_pool_id"                       = var.gcp.workload_identity_pool_id
    "${local.env_path}.gcp.workload_identity_provider_id" = var.settings.gcp.workload_identity_provider_id
  }
  # The task definition carries gateway.yaml, the Google credential file, and the images.
  task_definition_settings = merge(local.google_audience_settings, {
    "oidc.issuer"                                      = var.oidc.issuer
    "${local.env_path}.oidc.client_id"                 = var.settings.oidc.client_id
    "${local.env_path}.gcp.vertex_project_id"          = var.settings.gcp.vertex_project_id
    "${local.env_path}.gcp.service_account_email"      = var.settings.gcp.service_account_email
    "${local.env_path}.gcp.vertex_region"              = var.settings.gcp.vertex_region
    "${local.env_path}.models.allowed"                 = var.settings.models.allowed
    "${local.env_path}.models.default_opus"            = var.settings.models.default_opus
    "${local.env_path}.models.default_sonnet"          = var.settings.models.default_sonnet
    "${local.env_path}.models.default_haiku"           = var.settings.models.default_haiku
    "${local.env_path}.gateway.gateway_image_digest"   = var.settings.gateway.gateway_image_digest
    "${local.env_path}.gateway.refresher_image_digest" = var.settings.gateway.refresher_image_digest
  })

  task_role_missing       = [for path, value in local.google_audience_settings : path if value == null]
  task_definition_missing = [for path, value in local.task_definition_settings : path if value == null]

  # GCP_TOKEN_AUDIENCE: the audience the refresher asks AWS tokens for, and the only one
  # the task role allows. It's this environment's Workload Identity provider, in the form
  # Google's docs give for the aud claim. Null while a value it's built from is, so the
  # plan still works for the resources that don't use it.
  google_audience = length(local.task_role_missing) > 0 ? null : join("/", [
    "https://iam.googleapis.com/projects/${var.gcp.pool_project_number}",
    "locations/global/workloadIdentityPools/${var.gcp.workload_identity_pool_id}",
    "providers/${var.settings.gcp.workload_identity_provider_id}",
  ])
}
