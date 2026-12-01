# Backend blocks can't read config/settings.yaml, so these values repeat aws.state_bucket,
# aws.region, and aws.sso_profile from it. infra/envs/roots.tests.ps1 checks that they
# match.
terraform {
  backend "s3" {
    bucket       = "claude-gateway-tfstate-577881328002"
    key          = "claude-gateway/prod.tfstate"
    region       = "us-east-2"
    profile      = "dot-web-internal"
    use_lockfile = true # S3-native lock file; no DynamoDB table
  }
}
