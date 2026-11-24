# Every value this stack uses comes from config/settings.yaml.

locals {
  settings   = yamldecode(file("${path.module}/../../config/settings.yaml"))
  name       = local.settings.project.name
  account_id = local.settings.aws.account_id
  region     = local.settings.aws.region
  # DOT Netops' resources, referenced by ID and never changed (Requirement 10.3).
  netops  = local.settings.netops
  network = local.settings.network

  # Requirement 8.9: the shared tags, plus the two every stack sets itself.
  default_tags = merge(local.settings.project.tags, {
    Environment    = "shared"
    TerraformStack = "network"
  })

  # AZ1 and AZ2, in the settings file's order.
  azs = { for i, az in local.network.availability_zones : "az${i + 1}" => az }

  # One entry per subnet, keyed "<tier>-<az>", for example "app-az1".
  subnets = merge([
    for az_key, az in local.azs : {
      for tier, cidr in az.subnets : "${tier}-${az_key}" => { tier = tier, az_id = az.id, cidr = cidr }
    }
  ]...)
}
