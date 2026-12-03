# The environment's secrets (design: Secrets), which the task definition injects into the
# gateway (Requirement 7.1). Each environment has its own, so no value is shared
# (Requirement 7.2). State holds only their ARNs (Requirement 7.3).

resource "aws_secretsmanager_secret" "this" {
  for_each = toset(["jwt-secret", "oidc-client-secret", "db-password"])

  name                    = "${local.name}/${each.key}"
  kms_key_id              = local.kms_key_arn
  recovery_window_in_days = 7

  tags = { Name = "${local.name}/${each.key}" }
}

# The keys that sign and verify the gateway's sessions: current signs, and either one
# verifies (gateway.yaml lists both). Ephemeral, so they never enter Terraform state, and
# written with secret_string_wo. 48 letters and digits is about 285 bits, more than the 32
# bytes Requirement 7.1 asks for. No punctuation, for the same reason as the database
# password (rds.tf). Two different values, so the gateway never gets the same key twice;
# until the first rotation, previous signs nothing.
ephemeral "random_password" "jwt" {
  for_each = toset(["current", "previous"])

  length  = 48
  special = false
}

# The secret holds {"current": ..., "previous": ...}, and the task definition injects each
# key on its own (ecs.tf). Terraform writes the first value only, so the version stays 1.
# The runbook rotates the key by hand (Requirement 7.5): it adds the new key as previous,
# swaps the two, waits session.ttl_hours, and replaces the old key in previous.
resource "aws_secretsmanager_secret_version" "jwt" {
  secret_id                = aws_secretsmanager_secret.this["jwt-secret"].id
  secret_string_wo         = jsonencode({ for name, key in ephemeral.random_password.jwt : name => key.result })
  secret_string_wo_version = 1
}

# The database's master password: the same ephemeral value and version as the instance's
# password_wo (rds.tf). An ephemeral value is generated once per apply, so both get the
# same one, and incrementing database.credential_generation rotates both. Written after
# the instance, so a failed database apply can't leave the secret with a password the
# database never had, and no targeted apply writes one without the other. If this write
# fails after the instance's succeeds, increment credential_generation again.
resource "aws_secretsmanager_secret_version" "db_password" {
  secret_id                = aws_secretsmanager_secret.this["db-password"].id
  secret_string_wo         = ephemeral.random_password.db.result
  secret_string_wo_version = local.database.credential_generation

  depends_on = [aws_db_instance.this]
}

# The OIDC client secret has no value here. After the environment's first apply, the
# operator enters it at the IdP handover (design: IdP owners). No secret rotates
# automatically (Requirement 4.8).
