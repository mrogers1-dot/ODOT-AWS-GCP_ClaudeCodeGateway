terraform {
  # 1.11 for write-only arguments, which the environment stacks use.
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      # 6.74 is the release this stack was written and tested against. It has
      # aws_iam_outbound_web_identity_federation.
      version = "~> 6.74"
    }
  }
}
