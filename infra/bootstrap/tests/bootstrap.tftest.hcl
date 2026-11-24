# Tests for the bootstrap stack. The mock AWS provider makes no AWS calls and needs no
# credentials, so these run anywhere: terraform -chdir=infra/bootstrap test, or test.ps1.
# The import block, prevent_destroy, and provider settings are checked by
# bootstrap.tests.ps1, because terraform test can't see them.

mock_provider "aws" {
  # Mock providers can't import, so the imported federation setting is overridden with
  # the account's real issuer.
  override_resource {
    target          = aws_iam_outbound_web_identity_federation.this
    override_during = plan
    values = {
      issuer_identifier = "https://a13f4a62-0824-49a9-9611-a9e1aeefcd79.tokens.sts.global.api.aws"
    }
  }
}

run "federation_and_account" {
  command = plan

  assert {
    condition     = local.account_id == "577881328002"
    error_message = "The stack must target account 577881328002, which the federation import uses as its ID."
  }
  assert {
    condition     = output.outbound_issuer_url == "https://a13f4a62-0824-49a9-9611-a9e1aeefcd79.tokens.sts.global.api.aws"
    error_message = "outbound_issuer_url must be the federation setting's issuer_identifier."
  }
  assert {
    condition     = output.state_bucket == "claude-gateway-tfstate-577881328002"
    error_message = "state_bucket must name the state bucket."
  }
  assert {
    condition     = keys(output.repository_urls) == ["claude-gateway", "claude-gateway-token-refresher"]
    error_message = "repository_urls must have one entry per repository."
  }
}

run "default_tags" {
  command = plan

  # bootstrap.tests.ps1 checks that the provider's default_tags use local.default_tags.
  assert {
    condition = (
      # sort() on both sides: == also compares types, and keys() of an object is a tuple.
      sort(keys(local.default_tags)) == sort(concat(keys(local.settings.project.tags), ["Environment", "TerraformStack"])) &&
      alltrue([for k, v in local.settings.project.tags : local.default_tags[k] == v]) &&
      local.default_tags.Environment == "shared" &&
      local.default_tags.TerraformStack == "bootstrap"
    )
    error_message = "Default tags must be project.tags plus Environment = shared and TerraformStack = bootstrap (Requirement 8.9)."
  }
}

run "state_bucket" {
  command = plan

  assert {
    condition     = aws_s3_bucket.state.bucket == "claude-gateway-tfstate-577881328002"
    error_message = "The state bucket must be claude-gateway-tfstate-577881328002."
  }
  assert {
    # The mock provider leaves unset arguments null instead of applying the provider's
    # default (false), so this checks that force_destroy is never true.
    condition     = coalesce(aws_s3_bucket.state.force_destroy, false) == false
    error_message = "The state bucket must not set force_destroy, so an apply can't delete it with its objects."
  }
  assert {
    condition     = aws_s3_bucket_versioning.state.versioning_configuration[0].status == "Enabled"
    error_message = "The state bucket must have versioning on, so an earlier state can be recovered."
  }
  assert {
    condition = anytrue([
      for r in aws_s3_bucket_lifecycle_configuration.state.rule :
      r.status == "Enabled" && r.noncurrent_version_expiration[0].noncurrent_days == 90
    ])
    error_message = "The state bucket must expire noncurrent versions after 90 days."
  }
  assert {
    condition = alltrue([
      for r in aws_s3_bucket_server_side_encryption_configuration.state.rule :
      r.apply_server_side_encryption_by_default[0].sse_algorithm == "AES256"
    ])
    error_message = "The state bucket must use SSE-S3 (AES256) default encryption."
  }
  assert {
    condition = alltrue([
      aws_s3_bucket_public_access_block.state.block_public_acls,
      aws_s3_bucket_public_access_block.state.block_public_policy,
      aws_s3_bucket_public_access_block.state.ignore_public_acls,
      aws_s3_bucket_public_access_block.state.restrict_public_buckets,
    ])
    error_message = "The state bucket must have all four Block Public Access settings on."
  }
  assert {
    condition     = aws_s3_bucket_ownership_controls.state.rule[0].object_ownership == "BucketOwnerEnforced"
    error_message = "The state bucket's object ownership must be BucketOwnerEnforced."
  }
  assert {
    condition = anytrue([
      for st in jsondecode(aws_s3_bucket_policy.state.policy).Statement :
      st.Effect == "Deny" && st.Principal == "*" && st.Action == "s3:*" &&
      try(st.Condition.Bool["aws:SecureTransport"], null) == "false" &&
      toset(st.Resource) == toset([
        "arn:aws:s3:::claude-gateway-tfstate-577881328002",
        "arn:aws:s3:::claude-gateway-tfstate-577881328002/*",
      ])
    ])
    error_message = "The state bucket policy must deny every request made without TLS (aws:SecureTransport = false), on the bucket and its objects."
  }
}

run "ecr_repositories" {
  command = plan

  assert {
    condition     = toset([for r in aws_ecr_repository.this : r.name]) == toset(["claude-gateway", "claude-gateway-token-refresher"])
    error_message = "The ECR repositories must be exactly claude-gateway and claude-gateway-token-refresher."
  }
  assert {
    condition     = alltrue([for r in aws_ecr_repository.this : r.image_tag_mutability == "IMMUTABLE"])
    error_message = "Every ECR repository must have immutable tags."
  }
  assert {
    condition     = alltrue([for r in aws_ecr_repository.this : r.encryption_configuration[0].encryption_type == "AES256"])
    error_message = "Every ECR repository must use AES256 encryption (Requirement 8.7)."
  }
  assert {
    condition     = toset([for p in aws_ecr_lifecycle_policy.this : p.repository]) == toset(["claude-gateway", "claude-gateway-token-refresher"])
    error_message = "Every ECR repository must have a lifecycle policy."
  }
  assert {
    condition = alltrue([
      for p in aws_ecr_lifecycle_policy.this : jsondecode(p.policy).rules == [
        {
          rulePriority = 1
          description  = "Keep the 10 most recent prod-* images"
          selection    = { tagStatus = "tagged", tagPrefixList = ["prod-"], countType = "imageCountMoreThan", countNumber = 10 }
          action       = { type = "expire" }
        },
        {
          rulePriority = 2
          description  = "Keep the 20 most recent other images"
          selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 20 }
          action       = { type = "expire" }
        },
      ]
    ])
    error_message = "Each lifecycle policy must keep 10 prod-* images at priority 1 and 20 other images at priority 2."
  }
}

run "image_scanning" {
  command = plan

  assert {
    condition = (
      aws_inspector2_enabler.ecr.account_ids == toset(["577881328002"]) &&
      aws_inspector2_enabler.ecr.resource_types == toset(["ECR"])
    )
    error_message = "Inspector must be turned on for ECR only, in this account only (Requirement 8.11)."
  }
  assert {
    condition     = aws_ecr_registry_scanning_configuration.this.scan_type == "ENHANCED"
    error_message = "The registry must use ENHANCED scanning (Requirement 8.11)."
  }
  assert {
    condition = length(aws_ecr_registry_scanning_configuration.this.rule) == 1 && alltrue([
      for r in aws_ecr_registry_scanning_configuration.this.rule :
      r.scan_frequency == "CONTINUOUS_SCAN" &&
      [for f in r.repository_filter : { filter = f.filter, filter_type = f.filter_type }] == [{ filter = "claude-gateway*", filter_type = "WILDCARD" }]
    ])
    error_message = "The registry must have exactly one scanning rule: CONTINUOUS_SCAN for repositories matching claude-gateway*."
  }
}
