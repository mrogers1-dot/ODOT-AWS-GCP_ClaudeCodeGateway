terraform {
  required_version = ">= 1.11"
  required_providers {
    aws = {
      source = "hashicorp/aws"
      # The release the bootstrap stack was tested against (6.74.0).
      version = "~> 6.74"
    }
  }
}
