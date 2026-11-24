provider "aws" {
  region              = local.settings.aws.region
  profile             = local.settings.aws.sso_profile
  allowed_account_ids = [local.account_id]

  default_tags {
    tags = local.default_tags
  }
}
