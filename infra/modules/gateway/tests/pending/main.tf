# Test helper, run by the gateway module's tests. Takes the fixture's inputs and returns
# them with every GCP, IdP, model, and image digest value null, the state
# config/settings.yaml is in before the open questions are answered. Creates nothing.

variable "gcp" {
  type = any
}

variable "oidc" {
  type = any
}

variable "settings" {
  type = any
}

output "gcp" {
  value = merge(var.gcp, { workload_identity_pool_id = null, pool_project_number = null })
}

output "oidc" {
  value = merge(var.oidc, { issuer = null, scopes = null, allowed_email_domains = null, groups_claim = null, userinfo_fallback = null })
}

output "settings" {
  value = merge(var.settings, {
    gateway = merge(var.settings.gateway, { gateway_image_digest = null, refresher_image_digest = null })
    oidc    = { client_id = null }
    gcp = {
      vertex_project_id             = null
      workload_identity_provider_id = null
      service_account_email         = null
      vertex_region                 = null
    }
    models = { allowed = null, default_opus = null, default_sonnet = null, default_haiku = null }
  })
}
