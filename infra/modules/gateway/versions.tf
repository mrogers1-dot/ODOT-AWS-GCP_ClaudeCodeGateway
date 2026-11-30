terraform {
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.74"
    }
    # Ephemeral random_password, for passwords that never enter Terraform state.
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
  }
}
