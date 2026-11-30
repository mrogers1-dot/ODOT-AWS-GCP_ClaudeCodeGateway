# The environment's KMS key. Task 10.2 adds its alias, rotation, and policy.

resource "aws_kms_key" "this" {
  description = "${local.name}: logs, database, secrets, and alert topics"
}
