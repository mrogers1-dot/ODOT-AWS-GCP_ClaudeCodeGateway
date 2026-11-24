# Bootstrap stack: what both environments share. Applied once, before every other stack.
# Its first apply uses local state, which is then moved into the bucket it creates
# (see the README and the design's Terraform state section).

locals {
  settings   = yamldecode(file("${path.module}/../../config/settings.yaml"))
  name       = local.settings.project.name
  account_id = local.settings.aws.account_id

  state_bucket = local.settings.aws.state_bucket
  # The gateway image and the token-refresher sidecar image.
  repositories = toset([local.name, "${local.name}-token-refresher"])

  # Requirement 8.9: the shared tags, plus the two every stack sets itself.
  default_tags = merge(local.settings.project.tags, {
    Environment    = "shared"
    TerraformStack = "bootstrap"
  })
}

provider "aws" {
  region              = local.settings.aws.region
  profile             = local.settings.aws.sso_profile
  allowed_account_ids = [local.account_id]

  default_tags {
    tags = local.default_tags
  }
}

# Outbound identity federation, which issues the AWS-signed tokens Google accepts. It was
# turned on with the AWS CLI on November 23, 2026, so this stack adopts it. The first
# plan must show an import and no changes.
import {
  to = aws_iam_outbound_web_identity_federation.this
  id = local.account_id
}

resource "aws_iam_outbound_web_identity_federation" "this" {
  lifecycle {
    # Destroying this resource turns federation off for the whole account, and turning
    # it on again gives the account new signing keys.
    prevent_destroy = true
  }
}

# Terraform state for every stack. State holds no secrets, because passwords use
# write-only arguments, so S3-managed encryption is enough.
resource "aws_s3_bucket" "state" {
  bucket = local.state_bucket

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration {
    status = "Enabled"
  }
}

# Earlier state versions stay recoverable for 90 days after a bad apply.
resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    id     = "expire-noncurrent-state"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 90
    }
  }

  depends_on = [aws_s3_bucket_versioning.state]
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

# Built from the bucket name rather than its ARN attribute, so the policy is known at
# plan time and the tests can read it.
resource "aws_s3_bucket_policy" "state" {
  bucket = aws_s3_bucket.state.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyRequestsWithoutTls"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = ["arn:aws:s3:::${local.state_bucket}", "arn:aws:s3:::${local.state_bucket}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })

  depends_on = [aws_s3_bucket_public_access_block.state]
}

# Image repositories, shared by both environments. AES256, because the images hold no
# secrets (Requirement 8.7).
resource "aws_ecr_repository" "this" {
  for_each = local.repositories

  name                 = each.key
  image_tag_mutability = "IMMUTABLE"

  encryption_configuration {
    encryption_type = "AES256"
  }
}

# ECR never lets a lower-priority rule expire an image a higher-priority rule matched,
# so Development builds can't push out the images Production needs for rollback.
resource "aws_ecr_lifecycle_policy" "this" {
  for_each = aws_ecr_repository.this

  repository = each.value.name
  policy = jsonencode({
    rules = [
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
  })
}

# Requirement 8.11: Inspector scans each image on push and again whenever new
# vulnerability data affects it. Both settings are account-wide: a repository that
# matches no rule below isn't scanned at all. The account has no other repositories.
resource "aws_inspector2_enabler" "ecr" {
  account_ids    = [local.account_id]
  resource_types = ["ECR"]
}

resource "aws_ecr_registry_scanning_configuration" "this" {
  scan_type = "ENHANCED"

  rule {
    scan_frequency = "CONTINUOUS_SCAN"
    repository_filter {
      filter      = "${local.name}*"
      filter_type = "WILDCARD"
    }
  }

  depends_on = [aws_inspector2_enabler.ecr]
}
