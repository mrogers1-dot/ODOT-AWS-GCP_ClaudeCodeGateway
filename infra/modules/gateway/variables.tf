# The module's inputs: the environment's name, its section of config/settings.yaml, the
# shared sections it uses, and the network stack's outputs. The environment roots pass
# them; there are no .tfvars files.
#
# Types are checked here, but a null value passes: null means "not decided yet"
# (Requirement 10.6). Each resource that uses a setting refuses a null value itself, with a
# precondition (see settings.tf), so the resources that need no undecided value can still
# be planned and applied. Attributes the module doesn't use are dropped by the type
# conversion.

variable "environment" {
  description = "The environment's name, prod or dev, and its key under environments in config/settings.yaml."
  type        = string
  nullable    = false

  validation {
    condition     = contains(["prod", "dev"], var.environment)
    error_message = "environment must be prod or dev, the two environments in config/settings.yaml (Requirement 13.1)."
  }
}

variable "project" {
  description = "The settings file's project section. The name prefixes every resource name."
  type = object({
    name = string
  })
  nullable = false
}

variable "aws" {
  description = "The settings file's aws section."
  type = object({
    account_id = string
    region     = string
  })
  nullable = false
}

variable "netops" {
  description = "The settings file's netops section: DOT Netops' resources, referenced by ID and never changed."
  type = object({
    state_network_prefix_list_id = string
  })
  nullable = false
}

variable "gcp" {
  description = "The settings file's gcp section, shared by both environments' Google federation."
  type = object({
    workload_identity_pool_id = string
    pool_project_number       = string
  })
  nullable = false
}

variable "oidc" {
  description = "The settings file's oidc section: the identity provider developers sign in with, and the sign-in settings copied from the GCP build."
  type = object({
    issuer = string
    # A list, or "" when the GCP build doesn't set it.
    scopes                = any
    allowed_email_domains = any
    # A string, or "".
    groups_claim = any
    # true, false, or "".
    userinfo_fallback = any
  })
  nullable = false
}

variable "managed_settings" {
  description = "config/managed-settings.yaml, decoded: the GCP build's managed settings policies, with task 11's model and catch-all changes. null until that file exists."
  type        = any
}

variable "settings" {
  description = "This environment's section of the settings file, environments.<environment>."
  type = object({
    hostname = string
    gateway = object({
      min_tasks              = number
      max_tasks              = number
      cpu                    = number
      memory_mib             = number
      session_ttl_hours      = number
      gateway_image_digest   = string
      refresher_image_digest = string
    })
    database = object({
      instance_class              = string
      multi_az                    = bool
      engine_major_version        = string
      allocated_storage_gib       = number
      max_allocated_storage_gib   = number
      backup_retention_days       = number
      maintenance_window          = string
      enhanced_monitoring_seconds = number
      credential_generation       = number
    })
    logs = object({
      retention_days = number
    })
    alerts = object({
      critical_emails    = list(string)
      warning_emails     = list(string)
      inspector_findings = bool
    })
    oidc = object({
      client_id = string
    })
    gcp = object({
      vertex_project_id             = string
      workload_identity_provider_id = string
      service_account_email         = string
      vertex_region                 = string
    })
    models = object({
      allowed        = list(string)
      default_opus   = string
      default_sonnet = string
      default_haiku  = string
    })
    bedrock = object({
      enabled = bool
      region  = string
    })
    use_customer_managed_key = bool
  })
  nullable = false
}

variable "network" {
  description = "The network stack's outputs. Subnet lists are in AZ order, AZ1 first."
  type = object({
    vpc_id           = string
    app_subnet_ids   = list(string)
    alb_subnet_ids   = list(string)
    alb_subnet_cidrs = list(string)
    data_subnet_ids  = list(string)
  })
  nullable = false
}
