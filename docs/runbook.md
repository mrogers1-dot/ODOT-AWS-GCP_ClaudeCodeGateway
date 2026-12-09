# Claude Code gateway on AWS: operations runbook

**For:** the platform team operators who change and run the gateway
**Owner:** Matthew Rogers, ODOT (matthew.rogers@dot.ohio.gov)
**Date:** December 3, 2026

This runbook covers both environments, Production (`prod`) and Development (`dev`). Each procedure shows Development; for Production, put `prod` where the commands say `dev`. Every Production change follows [Production change control](#production-change-control).

Neither environment is fully deployed yet, so most procedures here haven't been run. [Record of runs](#record-of-runs) lists which have.

## Before you start

Work from the repository root on the admin workstation, on the state network, in PowerShell 7.3 or later. Sign in, in the same terminal:

```powershell
$env:AWS_CONFIG_FILE = "$PWD\.aws\config"
aws sso login --profile dot-web-internal
```

- Every setting is in `config\settings.yaml`. Run `.\config\validate.ps1` after every edit and before every `terraform plan`.
- Change AWS resources only through Terraform. Resources tagged `ManagedBy: terraform` are overwritten by the next apply. The exceptions are the steps below that name an AWS CLI command.
- Record every change in `CHANGELOG.md`, with the date, what changed, and why.
- Each environment's critical and warning alerts email matthew.rogers@dot.ohio.gov.

## Releases

Every change reaches Development first (Requirements 13.4 and 13.5). This covers new images, settings changes, and module code changes. A settings-only or code-only change skips steps 1 and 4.

1. **Build.** For a changed image, run its build script, `.\images\token-refresher\build.ps1` or `.\images\gateway\build.ps1`. It pushes the image and prints its digest. The gateway's build verifies the Claude Code binary against Anthropic's signed release manifest first, and stops if the signature or checksum doesn't match. It refuses to run until `images.claude_code_version` is set (G8). `.\images\gateway\build.ps1 -NoPush` builds the image locally without pushing.
2. **Apply to Development.** Set the digest in `environments.dev.gateway.gateway_image_digest` or `environments.dev.gateway.refresher_image_digest`, or make the settings change in Development's section. If the change adds a model to `models.allowed` while the Bedrock fallback is on, first run `.\verify\bedrock-models.ps1 -Environment dev`, which sends each model one short request on Bedrock and must pass (Requirement 5.14). Then:

   ```powershell
   .\config\validate.ps1
   terraform -chdir=infra\envs\dev plan -out=dev.tfplan
   terraform -chdir=infra\envs\dev apply dev.tfplan
   aws ecs wait services-stable --cluster claude-gateway-dev --services claude-gateway-dev --profile dot-web-internal
   ```

   Review the plan before you apply it: it must change only what you meant to change. If the new tasks don't become healthy, ECS rolls back on its own and the warning topic gets a deployment-failed alert.
3. **Verify in Development.** Run `.\verify\verify-env.ps1 -Environment dev`, then the design's verification steps 7 to 10 (sign-in and models, a long stream, access control, rollback). `verify-env.ps1` also checks that Bedrock model invocation logging is still off (Requirement 9.12), which must be true at every release, because that logging would record prompts and responses. To check it on its own:

   ```powershell
   aws bedrock get-model-invocation-logging-configuration --region us-east-2 --profile dot-web-internal
   ```

   It must return no `loggingConfig`.
4. **Promote.** For each new image digest, run `promote.ps1`:

   ```powershell
   .\images\promote.ps1 -Repository claude-gateway -Digest sha256:<digest>
   .\images\promote.ps1 -Repository claude-gateway-token-refresher -Digest sha256:<digest>
   ```

   It refuses a digest whose Inspector scan isn't active, which happens when an image hasn't run for 7 days; rebuild that image and start again. It also refuses a digest with an active Critical or High finding. To accept a finding, add an exception line to `CHANGELOG.md`, in the form `- Finding exception: <finding ID>, expires <yyyy-mm-dd>: <reason>`, and pass the ID with `-AcceptFinding <finding ID>`. The finding ID is the last part of the finding ARN, which `promote.ps1` lists. It belongs to that digest only, so a rebuilt image needs new exceptions. The exception counts through the end of its expiry date. For example:

   ```text
   - Finding exception: 6f1c2a9e0d3b4c5a8e7f6a5b4c3d2e1f, expires 2027-01-15: CVE-2026-41234 is in a library the gateway never loads; the next Claude Code release removes it
   ```

5. **Copy to Production.** Set the same digests in `environments.prod.gateway`, and copy the settings changes Development verified into Production's section. Run `.\config\validate.ps1`.
6. **Apply to Production.** Follow [Production change control](#production-change-control):

   ```powershell
   terraform -chdir=infra\envs\prod plan -out=prod.tfplan
   terraform -chdir=infra\envs\prod apply prod.tfplan
   aws ecs wait services-stable --cluster claude-gateway-prod --services claude-gateway-prod --profile dot-web-internal
   ```

7. **Smoke test Production.** Run `.\verify\verify-env.ps1 -Environment prod` and verification step 7.
8. **Roll back** if Production misbehaves: set the previous digests in `environments.prod.gateway` and apply. The Git history of `config\settings.yaml` has every earlier digest. A rollback image that hasn't run for 7 days has no current scan, an accepted trade-off for a fast rollback.

## Production change control

Nothing in AWS enforces these rules, so the operator does (Requirement 8.10):

- Apply to Production only with the `AdministratorAccess` permission set, from your own workstation, signed in as yourself.
- Apply only a change that passed verification in Development.
- Save the plan with `-out` and review it before you apply it. It must change nothing you didn't expect. An environment's plan can't touch the network stack or the other environment, because each has its own state, but read it for surprises such as a replaced database or load balancer.

CloudTrail is the record. The account's trail, `DASOIT-Cloudtrail`, logs every API call with the Identity Center user who made it. To see recent changes to a resource:

```powershell
aws cloudtrail lookup-events --lookup-attributes AttributeKey=ResourceName,AttributeValue=claude-gateway-prod --max-results 20 --profile dot-web-internal
```

`CHANGELOG.md` says why each change was made, and the Git history of `config\settings.yaml` shows what changed. A deployment pipeline with required approvals is deferred.

## Gateway upgrades

The gateway is the `claude` binary, so an upgrade is a new Claude Code version in the gateway image.

1. Read the Claude Code release notes between the current version and the new one for gateway changes, especially new `gateway.yaml` keys and minimum versions.
2. Set `images.claude_code_version` in `config\settings.yaml` (at least 2.1.295, which this design needs), run `.\config\validate.ps1`, and run `.\images\gateway\build.ps1`.
3. Follow [Releases](#releases) from step 2.

The gateway updates its own database tables when it starts. Those changes are append-only, so rolling back to the previous image is safe. If the upgrade added a `gateway.yaml` key that the older version doesn't know, remove it before you roll back, or the older gateway won't start.

Fixes in new Claude Code releases, including security fixes, reach the gateway only through this procedure. Upgrade at least as often as other services that hold production credentials, and soon after any Inspector finding on the gateway image.

The token refresher follows the same steps, with `images.aws_cli_image_tag` and `.\images\token-refresher\build.ps1`. PostgreSQL minor versions upgrade on their own in each environment's weekly maintenance window, Development's on Wednesday and Production's on Sunday, both 07:00 to 08:00 UTC. A major PostgreSQL upgrade isn't covered here; plan it as its own change.

## Secret rotation

Each environment has three secrets in Secrets Manager. The gateway reads them only when a task starts, so each rotation ends with a new deployment. Each environment's secrets are its own, so rotate them one environment at a time, Development first.

### JWT secret

`claude-gateway-<env>/jwt-secret` holds two keys, as JSON: `current`, which signs the gateway's session tokens, and `previous`. The gateway accepts tokens signed with either key. Until the first rotation, `previous` is a random key that has signed nothing. Terraform writes the first value and never rewrites it, so an apply doesn't undo a rotation (Requirement 7.5).

Rotate the key in three changes, with a wait before the last, so no developer is signed out. The first change lets every task accept the new key before any task signs with it. Run each step once: running step 2 twice swaps the keys back.

Set up, once per rotation:

```powershell
$id = 'claude-gateway-dev/jwt-secret'
$letters = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789'
function Get-JwtKeys { aws secretsmanager get-secret-value --secret-id $id --query SecretString --output text --profile dot-web-internal | ConvertFrom-Json }
function Set-JwtKeys($Current, $Previous) {
  if ("$Current" -cnotmatch '^[A-Za-z0-9]{48}$' -or "$Previous" -cnotmatch '^[A-Za-z0-9]{48}$' -or $Current -ceq $Previous) {
    throw 'Each key must be 48 letters and digits, and the two must differ. Nothing was changed.'
  }
  $value = @{ current = $Current; previous = $Previous } | ConvertTo-Json -Compress
  aws secretsmanager put-secret-value --secret-id $id --secret-string $value --profile dot-web-internal | Out-Null
  if ($LASTEXITCODE -ne 0) { throw 'The secret was not changed.' }
  aws ecs update-service --cluster claude-gateway-dev --service claude-gateway-dev --force-new-deployment --profile dot-web-internal | Out-Null
  aws ecs wait services-stable --cluster claude-gateway-dev --services claude-gateway-dev --profile dot-web-internal
}
```

1. **Add the new key as `previous`.** Tasks keep signing with the old key and start accepting the new one.

   ```powershell
   $keys = Get-JwtKeys
   Set-JwtKeys $keys.current ([Security.Cryptography.RandomNumberGenerator]::GetString($letters, 48))
   ```

2. **Swap them.** Tasks sign with the new key and still accept the old one.

   ```powershell
   $keys = Get-JwtKeys
   Set-JwtKeys $keys.previous $keys.current
   ```

3. **Wait** `environments.dev.gateway.session_ttl_hours` (1 hour) plus 15 minutes after step 2 finishes. Every token signed with the old key has then expired.
4. **Replace the old key** with a new random one that signs nothing.

   ```powershell
   $keys = Get-JwtKeys
   Set-JwtKeys $keys.current ([Security.Cryptography.RandomNumberGenerator]::GetString($letters, 48))
   Remove-Variable keys
   ```

To sign every developer out at once, for example after a key leaks, replace both keys in one step: `Set-JwtKeys` with two new random keys. Everyone signs in again. The keys are 48 letters and digits, like the ones Terraform generates, because the gateway reads them from environment variables.

### OIDC client secret

`claude-gateway-<env>/oidc-client-secret` is the gateway's client secret at the identity provider. Rotate it before it expires (its expiry date is recorded at handover), when the IdP administrators ask, or if it may have leaked. It's never sent by email, chat, ticket, or file.

1. Set up an unrecorded call with the IdP administrators, as in `docs\handoff-idp.md`, under Client secrets.
2. They add a new client secret to the environment's registration. If the IdP allows two at once, they keep the old one active for now. If it doesn't, the old one stops working at once: new sign-ins and session renewals fail until step 4 finishes, so be ready.
3. Enter the new secret without saving it anywhere:

   ```powershell
   $secret = Read-Host -AsSecureString 'OIDC client secret'
   aws secretsmanager put-secret-value --secret-id claude-gateway-dev/oidc-client-secret --secret-string (ConvertFrom-SecureString $secret -AsPlainText) --profile dot-web-internal | Out-Null
   Remove-Variable secret
   ```

4. Start new tasks, which read the new secret:

   ```powershell
   aws ecs update-service --cluster claude-gateway-dev --service claude-gateway-dev --force-new-deployment --profile dot-web-internal | Out-Null
   aws ecs wait services-stable --cluster claude-gateway-dev --services claude-gateway-dev --profile dot-web-internal
   ```

5. Sign in with `/login` against the environment. Only a real sign-in uses the client secret.
6. Ask the IdP administrators to remove the old secret. Record the new secret's expiry date in `CHANGELOG.md`.

### Database password

`claude-gateway-<env>/db-password` holds the database's master password. It never rotates on its own (Requirement 4.8). `environments.<env>.database.credential_generation` counts rotations: raising it makes the next apply generate a new password, set it on the database, and then write it to the secret.

1. Add 1 to `environments.dev.database.credential_generation` and run `.\config\validate.ps1`.
2. Plan and review:

   ```powershell
   terraform -chdir=infra\envs\dev plan -out=dev.tfplan
   ```

   The plan must change only `module.gateway.aws_db_instance.this` (its `password_wo_version`) and `module.gateway.aws_secretsmanager_secret_version.db_password`. It must not replace the database.
3. Apply, then start new tasks at once:

   ```powershell
   terraform -chdir=infra\envs\dev apply dev.tfplan
   aws ecs update-service --cluster claude-gateway-dev --service claude-gateway-dev --force-new-deployment --profile dot-web-internal | Out-Null
   aws ecs wait services-stable --cluster claude-gateway-dev --services claude-gateway-dev --profile dot-web-internal
   ```

   RDS applies a password change at once, whatever the maintenance window, with no downtime. Running tasks keep their open database connections, but a new connection with the old password fails, so don't wait between the apply and the new deployment.
4. Run `.\verify\verify-env.ps1 -Environment dev`. Its device sign-in check writes to the database, which shows the new tasks have the new password.

If the apply sets the database's password but fails to write the secret, add 1 again and apply again. Don't edit the secret by hand.

## Certificate renewal

Each environment's ACM certificate renews on its own, because its load balancer uses it and its validation record stays in public DNS (records 1 and 2 in `docs\handoff-dns.md`, which are kept permanently). ACM's events for the certificate go to the environment's warning topic: renewal, approaching expiration, and renewal action required. Both certificates expire June 19, 2027, and AWS renews them before then.

A renewal changes the certificate's fingerprint, so every developer sees Claude Code's trust prompt again. When a renewal email arrives:

1. Run `.\verify\verify-env.ps1 -Environment dev`. It checks that the new certificate is trusted and issued by Amazon, and prints its SHA-256 fingerprint and expiry date.
2. Update the environment's row in `docs\developer-setup.md`, under Certificate fingerprints: the first 16 characters, the full fingerprint, and the expiry date.
3. Tell the environment's users (testers for Development, all developers for Production) to expect the prompt, and give them the new fingerprint. If the gateway's settings for them include ones that need approval, they approve them again too.
4. Record the new fingerprint in `CHANGELOG.md`.

A "renewal action required" email usually means ACM can't find the validation record. Check records 1 and 2 as `docs\handoff-dns.md` describes.

## Scaling

ECS keeps each environment between `environments.<env>.gateway.min_tasks` and `environments.<env>.gateway.max_tasks` tasks, aiming for 60% average CPU and 70% average memory: Production 2 to 4, Development 1 to 2. The at-maximum and upstream-request-limit alarms say when the limits are too low.

To change the limits, edit `gateway.min_tasks` or `gateway.max_tasks` and follow [Releases](#releases) for a settings change. `.\config\validate.ps1` refuses a Production minimum below 2. The plan refuses a maximum the database can't serve: (maximum × 2) × 5 connections must fit the database class, which allows Production up to 18 tasks on `db.t4g.small` and Development up to 8 on `db.t4g.micro`.

- **Task size:** `environments.<env>.gateway.cpu` and `environments.<env>.gateway.memory_mib`, in Fargate's allowed pairs. A change rolls out as a normal deployment.
- **Database class:** `environments.<env>.database.instance_class`. The module doesn't apply database changes immediately, so RDS makes the change in the environment's next maintenance window. A Multi-AZ database changes its standby first, then fails over, which takes 1 to 2 minutes.
- **Temporary changes,** such as the resilience test's 2 to 4 tasks and back, also go through the settings file and an apply each way, so Terraform's state stays accurate.

## Database replacement

The database holds only pending sign-ins and rate-limit counters, so nothing is lost by replacing it with an empty one (Requirement 15.2). The gateway creates its tables when it starts. Use [New empty database](#new-empty-database) unless there's a reason to keep the old rows; it's simpler and faster.

While the database is down, signed-in developers keep working for 5 minutes, the readiness grace period. Then every task fails its health check and the service is down until the database is back. Developers who were partway through signing in start again.

The restore drill (task 19.3) times both methods and records the results in [Record of runs](#record-of-runs).

### New empty database

1. If the database still exists, turn off its deletion protection, which is the override Terraform needs to delete it:

   ```powershell
   aws rds modify-db-instance --db-instance-identifier claude-gateway-dev --no-deletion-protection --apply-immediately --profile dot-web-internal | Out-Null
   ```

2. Deleting the database takes a final snapshot named `claude-gateway-dev-final`, and the delete fails if that name is taken by an earlier replacement. If it exists, delete it, or copy it to another name first:

   ```powershell
   aws rds describe-db-snapshots --db-snapshot-identifier claude-gateway-dev-final --profile dot-web-internal
   aws rds copy-db-snapshot --source-db-snapshot-identifier claude-gateway-dev-final --target-db-snapshot-identifier claude-gateway-dev-final-<yyyymmdd> --kms-key-id alias/claude-gateway-dev --profile dot-web-internal
   aws rds delete-db-snapshot --db-snapshot-identifier claude-gateway-dev-final --profile dot-web-internal
   ```

3. Add 1 to `environments.dev.database.credential_generation` and run `.\config\validate.ps1`. This matters: a new database gets a new password, and the secret is rewritten only when this number changes. Without it, the tasks would get the old password.
4. Plan the replacement and review it. It must replace `module.gateway.aws_db_instance.this`, change `module.gateway.aws_secretsmanager_secret_version.db_password`, and change nothing else. If the database is already gone, leave out `-replace`; the plan creates it.

   ```powershell
   terraform -chdir=infra\envs\dev plan -replace=module.gateway.aws_db_instance.this -out=dev.tfplan
   terraform -chdir=infra\envs\dev apply dev.tfplan
   ```

   The new database has the same name, so the same address, and the gateway's configuration doesn't change. Deletion protection is on again.
5. Start new tasks, which create the tables and connect with the new password, then check:

   ```powershell
   aws ecs update-service --cluster claude-gateway-dev --service claude-gateway-dev --force-new-deployment --profile dot-web-internal | Out-Null
   aws ecs wait services-stable --cluster claude-gateway-dev --services claude-gateway-dev --profile dot-web-internal
   .\verify\verify-env.ps1 -Environment dev
   ```

### From a backup

These steps haven't been run yet; the restore drill checks them. They restore the latest backup to a new database, swap the names, and put the restored database under Terraform. Production is shown, because it's where a backup might be worth keeping.

1. Restore the backup with the environment's network and settings. The restored database uses the same KMS key as the backup.

   ```powershell
   $sg = aws ec2 describe-security-groups --filters Name=group-name,Values=claude-gateway-prod-db --query 'SecurityGroups[0].GroupId' --output text --profile dot-web-internal
   aws rds restore-db-instance-to-point-in-time --source-db-instance-identifier claude-gateway-prod --target-db-instance-identifier claude-gateway-prod-restored `
     --use-latest-restorable-time --db-instance-class db.t4g.small --multi-az --storage-type gp3 `
     --db-subnet-group-name claude-gateway-prod --vpc-security-group-ids $sg --db-parameter-group-name claude-gateway-prod-postgres18 `
     --no-publicly-accessible --deletion-protection --copy-tags-to-snapshot --profile dot-web-internal | Out-Null
   aws rds wait db-instance-available --db-instance-identifier claude-gateway-prod-restored --profile dot-web-internal
   ```

   If the database was already deleted, its automated backups were deleted with it, and only its final snapshot is left. Restore that with `aws rds restore-db-instance-from-db-snapshot` and the same settings instead.
2. Move the broken database out of the way, then give the restored one its name. A renamed database keeps the same address pattern, so the gateway's configuration doesn't change.

   ```powershell
   aws rds modify-db-instance --db-instance-identifier claude-gateway-prod --new-db-instance-identifier claude-gateway-prod-broken --apply-immediately --profile dot-web-internal | Out-Null
   aws rds wait db-instance-available --db-instance-identifier claude-gateway-prod-broken --profile dot-web-internal
   aws rds modify-db-instance --db-instance-identifier claude-gateway-prod-restored --new-db-instance-identifier claude-gateway-prod --apply-immediately --profile dot-web-internal | Out-Null
   aws rds wait db-instance-available --db-instance-identifier claude-gateway-prod --profile dot-web-internal
   ```

   If the broken database can't be renamed, delete it instead, after turning off its deletion protection.
3. Put the restored database under Terraform:

   ```powershell
   terraform -chdir=infra\envs\prod state rm module.gateway.aws_db_instance.this
   terraform -chdir=infra\envs\prod import module.gateway.aws_db_instance.this claude-gateway-prod
   ```

4. Add 1 to `environments.prod.database.credential_generation`, because the restored database has the password from the time of the backup. Run `.\config\validate.ps1`, then plan. The plan changes the database in place, to set the new password and any setting the restore didn't copy, and writes the secret. If it would replace the database, don't apply: use [New empty database](#new-empty-database) instead.
5. Apply, start new tasks, and check, as in step 5 of [New empty database](#new-empty-database).
6. Once the service works, delete `claude-gateway-prod-broken`, after turning off its deletion protection.

## Full environment rebuild

`terraform apply` builds whatever is missing from an environment and puts back whatever has drifted. That's the rebuild for an environment whose resources were deleted or changed by hand. For the database, use [Database replacement](#database-replacement) instead, because of the password and the snapshot name.

1. Plan and review. For Production, follow [Production change control](#production-change-control).

   ```powershell
   .\config\validate.ps1
   terraform -chdir=infra\envs\dev plan -out=dev.tfplan
   terraform -chdir=infra\envs\dev apply dev.tfplan
   ```

2. Then check what the plan recreated:
   - **Load balancer:** a new one has a new DNS name. Read it with `terraform -chdir=infra\envs\dev output -raw alb_dns_name` and update the hostname's CNAME (record 3 or 4) on DOTADS06, as in `docs\handoff-dns.md`.
   - **Certificate:** a new one needs its validation record. Compare `terraform -chdir=infra\envs\dev output -json acm_validation_records` with records 1 and 2, and update the record if it differs. A new certificate also has a new fingerprint: see [Certificate renewal](#certificate-renewal).
   - **OIDC client secret:** a new secret is empty, and no task can start until it's set. Arrange the handover, as in [OIDC client secret](#oidc-client-secret).
   - **Alert topics:** new email subscriptions must be confirmed from the email each address gets.
   - **Task role:** a new role has the same name and ARN, so the Google federation trust still accepts it.
3. Run `.\verify\verify-env.ps1 -Environment dev`.

**After a teardown.** Deleted secrets stay in a 7-day recovery window, and their names can't be reused until it ends. To rebuild within that time and keep the OIDC client secret, restore the KMS key and the secrets and import them, before the apply. The secrets are encrypted with the old key, so it comes back first:

```powershell
$key = aws kms describe-key --key-id alias/claude-gateway-dev --query KeyMetadata.KeyId --output text --profile dot-web-internal
aws kms cancel-key-deletion --key-id $key --profile dot-web-internal | Out-Null
aws kms enable-key --key-id $key --profile dot-web-internal
terraform -chdir=infra\envs\dev import 'module.gateway.aws_kms_key.this[0]' $key
foreach ($name in 'jwt-secret', 'oidc-client-secret', 'db-password') {
  $arn = aws secretsmanager restore-secret --secret-id "claude-gateway-dev/$name" --query ARN --output text --profile dot-web-internal
  terraform -chdir=infra\envs\dev import "module.gateway.aws_secretsmanager_secret.this[`"$name`"]" $arn
}
```

Teardown deletes the key's alias, so if `describe-key` finds nothing, take the key ID from the CloudTrail `ScheduleKeyDeletion` event. These steps haven't been run. Otherwise, wait for the 7 days to pass and rebuild from nothing; the OIDC handover then happens again.

## Teardown

Tearing an environment down removes only what its own Terraform state created (Requirement 10.5). The shared bootstrap and network stacks, and the other environment, are untouched. Production's teardown is a Production change.

1. Turn off deletion protection on the database and the load balancer. This is the explicit override: Terraform can't delete either while it's on, and nothing in the code turns it off.

   ```powershell
   aws rds modify-db-instance --db-instance-identifier claude-gateway-dev --no-deletion-protection --apply-immediately --profile dot-web-internal | Out-Null
   $lb = aws elbv2 describe-load-balancers --names claude-gateway-dev-alb --query 'LoadBalancers[0].LoadBalancerArn' --output text --profile dot-web-internal
   aws elbv2 modify-load-balancer-attributes --load-balancer-arn $lb --attributes Key=deletion_protection.enabled,Value=false --profile dot-web-internal | Out-Null
   ```

   If you stop the teardown after this step, the next apply turns deletion protection back on.
2. Empty the access log bucket, which Terraform can't delete while it holds logs:

   ```powershell
   aws s3 rm s3://claude-gateway-dev-alb-logs-577881328002 --recursive --profile dot-web-internal
   ```

3. If `claude-gateway-dev-final` exists from an earlier replacement, copy or delete it, as in step 2 of [New empty database](#new-empty-database).
4. Destroy. Terraform shows the plan and asks before it deletes anything. Check that every resource in it is under `module.gateway` and named for this environment.

   ```powershell
   terraform -chdir=infra\envs\dev destroy
   ```

What's left afterwards:

- The final snapshot, `claude-gateway-dev-final`, until someone deletes it. It's encrypted with the environment's KMS key, which AWS deletes 30 days after the teardown. To keep the snapshot longer, copy it with another key before then.
- The three secrets, for 7 days, and the KMS key, for 30 days, both recoverable until then (see [Full environment rebuild](#full-environment-rebuild)).
- The CloudTrail record.
- DNS: remove the hostname's CNAME (record 3 or 4) from DOTADS06 unless the environment will be rebuilt. Keep the validation records.

## Recovery

When Production fails in a way that automatic recovery doesn't fix, the platform team restores service in us-east-2 within 1 hour (Requirement 15.1). There's no data-loss target, because the database holds nothing that has to be kept (Requirement 15.2). The plan covers failures inside us-east-2 only (Requirement 15.4). A region-wide outage is out of scope, because this account connects to the state network only in us-east-2.

These recover on their own, so don't intervene: a failed task, an Availability Zone outage, a database failover or maintenance, a failed deployment, and Vertex AI failures while the Bedrock fallback is on.

For the rest:

| What failed | Do this | How you know |
| - | - | - |
| The database is lost or unusable | [New empty database](#new-empty-database) | An RDS failure event, then the no-healthy-targets alarm once the 5-minute readiness grace period ends |
| Resources were deleted or changed outside Terraform | [Full environment rebuild](#full-environment-rebuild) | The plan shows them being created or changed back |
| A release went bad | Roll back, step 8 of [Releases](#releases) | Alarms or developer reports after a release |
| No traffic in or out, after a Netops change | Ask DOT Netops to check the Transit Gateway routes for `claude-gateway` (N3) | No-healthy-targets and deployment-failed alarms, and tasks that can't pull images |
| The certificate isn't trusted, or sign-in fails a certificate check | `.\verify\verify-env.ps1 -Environment prod`, then [Certificate renewal](#certificate-renewal) | Developer reports |

The hour includes working out which row applies. The restore drill (task 19.3) measures how long each database replacement takes.

## Spend limits

There are none today (Requirement 12.4). `gateway.yaml` has no `admin` block, so the gateway enforces no per-developer spend limits, and there's no GCP budget alert. Vertex AI spend is reviewed from the monthly GCP bill. Bedrock fallback spend shows on the monthly AWS bill, under the `Project` tag once it's activated as a cost allocation tag.

Turning spend limits on would mean adding an `admin` block and its keys to the gateway's configuration, and the gateway would then keep spend counters in the database. That would change [Recovery](#recovery): an empty replacement database would lose the counters, so the recovery plan's no-data-loss assumption would need revisiting first (Requirement 15.3).

## Telemetry

There's none today. `gateway.yaml` has no `telemetry` block, so the gateway forwards nothing over OTLP (Requirement 9.5). Its logs in CloudWatch hold metadata only, and the managed settings it sends set Claude Code's five `OTEL_LOG_*` content-logging variables to `0`.

If the project owner asks for a telemetry destination later, it gets metadata only (Requirement 9.9): who, when, model, upstream, token counts, latency, and status. Never turn on an `OTEL_LOG_*` variable, and repeat the design's no-content-in-logs check (a unique marker in a prompt, searched for in every log) against the new destination before it goes live. Once a tester has sent a prompt with a new marker, `.\verify\find-marker.ps1 -Environment dev -Marker <marker>` searches the environment's CloudWatch log groups, including any new one whose name contains `claude-gateway-dev`, and its load balancer access logs. A destination outside AWS, such as an OTLP collector, has to be searched for the same marker there.

## Record of runs

| Procedure | Environment | Date | Result |
| - | - | - | - |
| Database password rotation | Development | Not run yet | Development has no database until its full apply, which waits for the GCP and IdP answers (G8, G9). Task 16 records the plan, the apply and deployment times, and the `verify-env.ps1` result here |
| Resilience tests (task 19.2) | Production | Not run yet | |
| Restore drill (task 19.3) | Production and Development | Not run yet | |
