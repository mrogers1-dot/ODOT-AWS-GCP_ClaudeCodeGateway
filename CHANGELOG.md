# Changelog

This file records every notable change to this project, newest first. It's based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), with an extra **Decided** section for project decisions.

The project has no releases yet, so entries are grouped by date. Dates before November 23, 2026 come from file history. Work between November 9 and November 16 can't be dated more precisely, so it's grouped under November 16.

## 2026-12-01

### Added

- Task 10.11: the ECS service's autoscaling in the gateway module (`autoscaling.tf`).
  - A scalable target for the desired count of service `claude-gateway-<env>`, between `gateway.min_tasks` and `gateway.max_tasks` (Production 2–4, Development 1–2), with a `Name` tag. It refers to the cluster and the service, so it's registered after the service exists.
  - Two target tracking policies, `claude-gateway-<env>-cpu` on average CPU at 60% and `claude-gateway-<env>-memory` on average memory at 70%. Each has a 300 s scale-in cooldown and a 60 s scale-out cooldown, with scale-in on.
  `tests/autoscaling.tftest.hcl` (3 runs) checks Production's and Development's targets and both policies. `tests/autoscaling.tests.ps1` (1 Pester check) reads the code for the target's references to the cluster and the service. Each test failed first. Fifteen deliberate mistakes were each caught, among them CPU at 70%, the memory metric for CPU, ALB request count, swapped cooldowns, scale-in off, the minimum from `max_tasks` or at 0, a fixed maximum, the running count instead of the desired count, step scaling, a third policy, and the cluster's name in place of the service's.

### Fixed

- Task 10.2's key policy let CloudWatch alarms and EventBridge publish to the encrypted alert topics, but not RDS, so task 10.12's RDS event notifications would have been dropped. SNS needs each AWS service that publishes to a topic encrypted with a customer-managed key to have `kms:GenerateDataKey*` and `kms:Decrypt` under its own principal, and RDS's is `events.rds.amazonaws.com`. The key policy's publishing statement now names it too, and the design's key policy description says so. The `key_policy` run in `tests/kms.tftest.hcl` checks the three principals, and it failed before RDS was added.
- Task 10.10's ECS service didn't set `enable_ecs_managed_tags = true`, which the design's Tags section requires alongside `propagate_tags = "SERVICE"`. It now does, so ECS also tags each running task with its cluster and service. In `tests/ecs.tftest.hcl`, the `service` run checks the setting in its own assertion, split from the ECS Exec check, and it failed before the setting was added. The rest of the design's ECS service and task section was compared with `ecs.tf`, and nothing else is missing.

## 2026-11-30

### Added

- Task 10.10: the environment's ECS cluster, task definition, and service in the gateway module (`ecs.tf`).
  - Cluster `claude-gateway-<env>` with Container Insights on.
  - Task definition `claude-gateway-<env>`: the settings' CPU and memory (1024 and 2048), Fargate, `awsvpc`, X86_64 Linux, and the ephemeral volumes `run-config`, `run-gcp`, and `tmp`. Each image is referenced by the settings' digest in the shared repositories. Every container runs as UID 65532 with a read-only root filesystem and logs with `awslogs` to `/ecs/claude-gateway-<env>`, under its image's stream prefix.
  - `config-init` runs `write-config`, non-essential, with `GATEWAY_YAML` and `GCP_CREDENTIALS_JSON` from task 10.9, writing `run-config` at `/run/gateway` and `run-gcp` at `/run/gcp`.
  - `token-refresher` runs `refresh` once `config-init` succeeds, with `GCP_TOKEN_AUDIENCE`, writing only `run-gcp`. Its health check runs `healthcheck` every 30 s (5 s timeout, 3 retries, 60 s start period). With the Bedrock fallback off it's essential. With it on it's non-essential and restarted if it exits with anything but 0, every 60 s at most.
  - `gateway` runs `claude gateway --config /run/gateway/gateway.yaml` on port 8080, essential, with 30 s to stop. It reads `run-config` and `run-gcp` and writes only `tmp` at `/tmp`. It gets the design's four environment variables and the three secrets through `secrets`. It starts once `config-init` succeeds and the refresher is healthy, or with the fallback on, has started.
  - Service `claude-gateway-<env>` on Fargate `LATEST` in the app subnets, with only the service security group and no public IP, behind the target group on the gateway's port 8080. It starts at `gateway.min_tasks`, and Terraform then ignores `desired_count`. Deployments keep 100% and allow 200%, with the circuit breaker rolling back. AZ rebalancing is on, ECS Exec off, and the health check grace period 60 s. Tags propagate from the service. It's created after the HTTPS listener.
  - The cluster, task definition, and service have `Name` tags.
  `tests/ecs.tftest.hcl` (10 runs) checks the cluster, the task definition, each container, both fallback settings, and Production's and Development's services. `tests/ecs.tests.ps1` (2 Pester checks) reads the code for the ignored `desired_count` and the wait for the listener. Each test failed first. Forty-six deliberate mistakes were each caught, among them ARM64, an image by tag, a root user, a writable root filesystem, `config-init` essential, the refresher waiting for `START`, the refresher essential with the fallback on or not with it off, a restart on exit 0, the gateway waiting for the wrong refresher state, a secret as a plain variable, a secret given to the refresher, a public IP, 50% minimum health, no rollback, ECS Exec on, and the service created before the listener.
- Task 10.9: `gateway.yaml` and the Google credential file in the gateway module (`templates/gateway.yaml.tftpl`, `templates/gcp-credentials.json.tftpl`, rendered in `ecs.tf`).
  - `gateway.yaml` listens on 0.0.0.0:8080 with the environment's `https://` public URL and the load balancer subnets as trusted proxies. It admits the state network prefix list's entries, which `data.tf` reads, so a change DOT Netops makes reaches the gateway at the next apply.
  - Sign-in uses the issuer, the environment's client ID, and the GCP build's `scopes`, `allowed_email_domains`, `groups_claim`, and `userinfo_fallback`. One set to `""` is left out, so the gateway's default applies; the default scopes include `offline_access`. Sessions last `session_ttl_hours`, 1 in both environments.
  - The store reaches the database as `gateway` with `sslmode=verify-full` and no `sslrootcert`, and keeps reporting ready for 300 s. The upstreams are `vertex-us` (region `us`) and, only while `bedrock.enabled` is `true`, `bedrock-fallback` in `bedrock.region`. `auto_include_builtin_models` is `false`, and `models` is `models.allowed`. There's no `admin` or `telemetry` block, and the three secrets are `${...}` references.
  - The managed policies come from the new `managed_settings` input. Each gets `ANTHROPIC_DEFAULT_OPUS_MODEL`, `_SONNET_MODEL`, and `_HAIKU_MODEL` from `models.default_*` where it doesn't set its own, and the five `OTEL_LOG_*` variables set to `"0"` whatever it sets. They go under the key the file uses, `code`, `cli`, or `settings`. A file that uses more than one stops the task definition, because it would stop the gateway at boot.
  - The credential file exchanges `/run/gcp/token` at the environment's Workload Identity provider and impersonates its service account.
  - Both files are `null` while a value they need is. The task definition now also names the four OIDC settings and `config/managed-settings.yaml` while they're `null`.
  - `config/settings.yaml` has the four OIDC settings in its shared `oidc` section, `null` until G8. `config/validate.ps1` accepts `null` or `""` for each, and otherwise requires `scopes` to include `openid` and `offline_access`, `allowed_email_domains` to be bare domains, `groups_claim` to have no spaces, and `userinfo_fallback` to be `true` or `false`.
  `tests/templates.tftest.hcl` (11 runs) renders both files and reads them back with `yamldecode` and `jsondecode`, against `tests/fixture-managed-settings.yaml`. `config/validate.tests.ps1` has six new cases. Every module test file now passes the fixture managed settings, and the pending-values test checks that both files are `null`. Each test failed first, or was seen to catch its mistake. Thirty-eight deliberate mistakes were each caught, among them an `http://` public URL, the client secret as a value, `sslmode=require`, the password in the URL, Vertex AI `global`, Bedrock listed with the setting off, an `admin` or `telemetry` block, a policy allowed to turn content logging on, the defaults overwriting a policy's own, a missing `OTEL_LOG_*` variable, variables put under `cli` in a `code` file, an `https:` credential audience, and scopes without `offline_access`. One plant, a precondition of `true`, made the configuration invalid instead of testing anything, because a precondition must refer to something; replanted as a limit of 2, it was caught.
- Task 10.8: the environment's IAM roles in the gateway module (`iam.tf`).
  - `claude-gateway-<env>-exec`, which only ECS tasks in this account may assume (`aws:SourceAccount`). Its policy, `start-tasks`, allows `ecr:GetAuthorizationToken` on `*`, and `ecr:BatchGetImage` and `ecr:GetDownloadUrlForLayer` on the two shared repositories. It also allows `logs:CreateLogStream` and `logs:PutLogEvents` on the environment's log group and its streams, and `secretsmanager:GetSecretValue` on the environment's three secrets. With the environment's own key, it allows `kms:Decrypt` on that key only through Secrets Manager in us-east-2.
  - `claude-gateway-<env>-task`, with the same trust plus `aws:SourceArn` like `arn:aws:ecs:us-east-2:577881328002:*`. Its policy, `google-token`, allows only `sts:GetWebIdentityToken`. A request must name an audience, every audience must be the environment's Google provider, the signing must be RS256, and the token can last at most 3600 seconds.
  - While `bedrock.enabled` is `true`, the task role also has `bedrock-fallback`: `bedrock:InvokeModel` and `bedrock:InvokeModelWithResponseStream` through `us.anthropic.*` inference profiles in `bedrock.region` and on US Claude models, and `bedrock:CountTokens` on US Claude models. With `false`, the role has no Bedrock permission.
  - Both roles have `Name` tags. `settings.tf` builds the Google audience, `https://iam.googleapis.com/projects/<number>/locations/global/workloadIdentityPools/<pool>/providers/<provider>`, and names the two repositories, for task 10.10 too.
  `tests/iam.tftest.hcl` (8 runs) checks both roles' trust, every statement exactly, the AWS-managed-key case, Development's audience, and the Bedrock policy on, off, and following its region. `tests/iam.tests.ps1` (4 Pester checks) reads the code for what a plan can't show: no other policy is attached to either role, by any resource or by the role itself, and no policy uses `aws_iam_policy_document`. The network check's targeted plan in `tests/inputs.tftest.hcl` now includes the execution role's policy. Each test failed first, or was seen to catch its mistake. Thirty-two deliberate mistakes were each caught, among them a trust without its condition, image pushes, every log group or secret, a key without `kms:ViaService`, any Google audience, a missing audience, 12-hour or ES384 tokens, Bedrock on with the setting off, `global` inference profiles, a managed policy attached to the task role, and the audience built without its null guard.
- Task 10.7: the environment's secrets in the gateway module (`secrets.tf`).
  - `claude-gateway-<env>/jwt-secret`, `/oidc-client-secret`, and `/db-password`, each encrypted with the environment's key (or Secrets Manager's AWS-managed key with `use_customer_managed_key: false`), with a 7-day recovery window and a `Name` tag.
  - The JWT secret is an ephemeral `random_password` of 48 letters and digits, about 285 bits, written once with `secret_string_wo` at version 1. The runbook rotates it by hand.
  - The database password secret gets the same ephemeral value and version (`database.credential_generation`) as the instance's `password_wo`, so incrementing the version rotates both.
  - The OIDC client secret has no value. The operator enters it at the IdP handover. No secret rotates automatically.
  `tests/secrets.tftest.hcl` (5 runs) checks the names in both environments, the key, the recovery window, the tags, which secret each value goes to, and the versions. `tests/secrets.tests.ps1` (6 Pester checks) reads the code for what a plan can't show: each value comes only from its ephemeral generator through `secret_string_wo`, the JWT generator's length and characters, the database secret's version is the instance's, the database secret is written after the instance, the OIDC secret has no value, and nothing rotates automatically. Each test failed first. Nineteen deliberate mistakes were each caught, among them a 30-day recovery window, the JWT value sent to the OIDC secret, the JWT generator shared with the database, a managed `random_password`, the database secret fixed at version 1, a value for the OIDC secret, and automatic rotation.
- Task 10.6: the environment's database in the gateway module (`rds.tf`).
  - `claude-gateway-<env>`: PostgreSQL at the settings' major version, with automatic minor upgrades. The class, Multi-AZ setting, backup retention, and maintenance window come from the settings. It has gp3 storage of 20 GiB growing to 100 GiB and sits in subnet group `claude-gateway-<env>` (the data subnets) with only the database security group. It isn't publicly accessible.
  - Its storage is encrypted with the environment's key. It has deletion protection, a final snapshot `claude-gateway-<env>-final`, tags copied to snapshots, and backups in 05:00–06:00 UTC.
  - Parameter group `claude-gateway-<env>-postgres18` sets `rds.force_ssl = 1` and `log_min_duration_statement = 1000`.
  - Database Insights Standard mode, with its free 7 days of Performance Insights encrypted with the environment's key. The `postgresql` and `upgrade` logs are exported to log groups Terraform creates first, with `logs.retention_days` and the key. Enhanced Monitoring runs at the settings' interval through role `claude-gateway-<env>-rds-monitoring`, which exists only while the interval isn't 0 and only RDS monitoring in this account can assume.
  - Master user `gateway` and database `claude_gateway`. The password is an ephemeral `random_password` of 40 letters and digits, sent with `password_wo` and versioned by `database.credential_generation`, so it never enters state. The module now requires `hashicorp/random ~> 3.7`.
  - The plan fails when `(gateway.max_tasks × 2) × 5` connections exceed the instance class's approximate limit, or the class has no limit in the module's table. The message names both settings.

  `tests/rds.tftest.hcl` (10 runs) checks Production's and Development's instances, the parameter group, monitoring in both, and the connection budget over, at, and without a limit. `tests/rds.tests.ps1` (3 Pester checks) reads the code for what a plan can't show: the password comes only from the ephemeral value through `password_wo`, the generator is ephemeral with 40 letters and digits, and the instance's log exports refer to the log groups, so they're created first. Each test failed first. Thirty-four deliberate mistakes were each caught. One, Multi-AZ set to `true` for every environment, passed at first because only Production's instance was checked, so a Development run was added.
- Task 10.5: the environment's load balancer and access logs in the gateway module (`alb.tf`, `alb_logs.tf`).
  - `claude-gateway-<env>-alb`: internal, IPv4, in the two load balancer subnets with only the load balancer security group, idle timeout 3600 s, invalid header fields dropped, and deletion protection on. Access logging is turned on only after the bucket policy exists.
  - One listener, HTTPS on 443 with `ELBSecurityPolicy-TLS13-1-2-2021-06` and the environment's certificate, taken from the validation resource so the listener waits until ACM issues it. Its one action forwards to the target group. There's no port 80 listener.
  - Target group `claude-gateway-<env>-gateway`: IP targets on HTTP 8080, health check `GET /readyz` expecting `200` every 15 s (healthy 2, unhealthy 3), deregistration delay 30 s.
  - Bucket `claude-gateway-<env>-alb-logs-577881328002`: SSE-S3, all four Block Public Access settings, ACLs off, a policy that denies requests without TLS and lets Elastic Load Balancing's log delivery service put objects under `AWSLogs/577881328002/` only, and expiry of every object after `logs.retention_days`.
  - Each resource has a `Name` tag.

  `tests/alb.tftest.hcl` (6 runs) checks the values. `tests/alb.tests.ps1` (4 Pester checks) reads the code for what a plan can't show: no other listener, the listener's certificate reference, the load balancer's wait for the bucket policy, and the empty lifecycle filter. Each failed first, or was seen to catch its mistake. Twenty-six deliberate mistakes were each caught, among them an internet-facing or dualstack load balancer, a 60 s idle timeout, a TLS 1.2-only policy, a port 80 listener, a health check on `/` or accepting `200-399`, KMS encryption on the log bucket, log delivery for any account, and expiry under one prefix only. One, the listener given the certificate's ARN directly instead of through the validation resource, plans the same ARN, so a Pester check was added for it.
- Task 10.4: the environment's certificate in the gateway module (`acm.tf`). It's an ACM public certificate for exactly the environment's hostname, from its settings section, with no other names, DNS validation, an RSA 2048 key, and a `Name` tag. `aws_acm_certificate_validation` makes the apply wait until the validation CNAME is in public DNS. The module's first output, `acm_validation_records`, lists each record's name, type, and value for the DNS handoff (task 14). `tests/acm.tftest.hcl` (5 runs) checks Production's and Development's certificates, the validation resource, and the output. Each run failed first. Seven deliberate mistakes were each caught: the hostname typed into the code, a wildcard alternative name, an EC key, email validation, the validation resource given the certificate's ID instead of its ARN, the output's value replaced, and the `Name` tag dropped.
- Task 10.3: the environment's security group rules in the gateway module (`security_groups.tf`), each its own `aws_vpc_security_group_*_rule` resource:
  - `claude-gateway-<env>-alb`: TCP 443 in from the state network prefix list, taken from the settings file; TCP 8080 out to the service group.
  - `claude-gateway-<env>-svc`: TCP 8080 in from the load balancer group; TCP 443 out to `0.0.0.0/0`; TCP 5432 out to the database group.
  - `claude-gateway-<env>-db`: TCP 5432 in from the service group, and no outbound rule. Terraform removes AWS's default allow-all egress rule when it creates a group.

  `tests/security_groups.tftest.hcl` (4 runs) checks each rule's group, protocol, ports, and its one source or destination. `tests/security_groups.tests.ps1` (4 Pester checks) reads the code, because a plan can't show what isn't declared. It checks that there are exactly these six rules, no `count` or `for_each` on them, no `aws_security_group_rule`, no inline rules on the groups, and no prefix list ID typed into the code. The tests failed first with no rules. After Green, twelve deliberate mistakes were each caught. Among them: the load balancer open to `0.0.0.0/0`, the load balancer sending to the database, the database admitting the load balancer, HTTPS out widened to a port range, an inline allow-all egress block on the database group, and an extra egress rule. One mistake, a rule pointed at the wrong group, wasn't caught on the first attempt only because the planted change didn't alter the rule; replanted correctly, it was caught.
- Task 10.2: the environment's KMS key in the gateway module (`kms.tf`), with alias `alias/claude-gateway-<env>` and automatic rotation. Its policy has three statements:
  - the account root administers it with `kms:*`, so IAM policies apply;
  - CloudWatch Logs in us-east-2 may use it only for this environment's log groups, `/ecs/claude-gateway-<env>` and `/aws/rds/instance/claude-gateway-<env>/*`, through `kms:EncryptionContext:aws:logs:arn`;
  - CloudWatch alarms and EventBridge get `kms:GenerateDataKey*` and `kms:Decrypt`, to publish to the encrypted alert topics.

  With `use_customer_managed_key: false` there's no key and no alias. `tests/kms.tftest.hcl` (3 runs) checks the alias, rotation, each statement exactly (using the Development fixture, so a statement naming Production's log groups fails), and the switch. Each run failed first. Nine deliberate mistakes in the key were each caught, among them a wildcard log group, Production's database log groups in Development's key, a dropped encryption-context condition, and an extra `kms:*` for the alarm services.
- Task 10.1: the gateway module's inputs, `infra/modules/gateway`, not yet used by an environment root.
  - `variables.tf` declares typed inputs: `environment` (`prod` or `dev`), the environment's settings section (`settings`), the shared `project`, `aws`, `netops`, `gcp`, and `oidc` sections, and the network stack's outputs (`network`). A wrong type or a missing key stops the plan. A `null` value passes.
  - `settings.tf` holds every settings lookup in one `locals` block. It also lists, by settings path, the values each resource needs. The task definition refuses a `null` OIDC issuer or client ID, Google audience value, Vertex AI project, service account, or region, allowed or default model, or image digest. The task role refuses a `null` Google audience value. Each precondition's message names the settings still `null`.
  - The network check's resources (the KMS key, log group, three security groups, execution role, and cluster), the task definition, and the task role exist with only their names and required arguments. Tasks 10.2–10.10 fill them in.
  - `tests/inputs.tftest.hcl` (6 runs, mock AWS provider) uses `tests/fixture-settings.yaml`, a Production-like and a Development-like section with every value decided and the Bedrock fallback on and off. It checks that valid inputs plan in full, that an environment other than `prod` or `dev` is refused, that a `null` client ID stops the task definition and is named, that with every pending value `null` each one is named, and that a plan targeted at the network check's resources succeeds with them `null`. The helper module `tests/pending` returns the fixture with those values `null`.
  - Each test failed first for its own reason. After Green, seven deliberate mistakes were each caught. Among them: a dropped digest or issuer, either precondition turned off, and the cluster or execution role made to depend on a resource that needs pending values.
- `config/settings.yaml`: `database.credential_generation: 1` in both environments, and `alerts.inspector_findings`, `true` for Production and `false` for Development. `config/validate.ps1` rejects a `credential_generation` that's missing, below 1, or not a whole number, and an `inspector_findings` that isn't `true` or `false`. Four new cases are in `config/validate.tests.ps1`, and each failed before its check existed. The whole-number case was added after a planted mistake that allowed 1.5 wasn't caught.

- Task 9: the promotion script, `images/promote.ps1`, not yet run against ECR. Given a repository and a digest, it:
  - refuses a repository other than the project's two, or a digest that isn't `sha256:` and 64 lowercase hex characters, before calling AWS;
  - refuses a digest that isn't in the repository;
  - refuses the digest unless Inspector's scan of it is `ACTIVE` with reason `SUCCESSFUL`. While a scan is pending it says to try again; once monitoring has ended (`INACTIVE`, for example `SCAN_ELIGIBILITY_EXPIRED`) it says to rebuild, because Inspector has closed that image's findings;
  - lists the digest's active Critical, High, and untriaged findings. Untriaged findings are warnings. It refuses while any Critical or High finding isn't accepted, and lists each one's ID, severity, vulnerability, and reason;
  - adds `prod-<yyyymmdd>-<n>` with the next free `n` to the same digest, through `ecr put-image` with the digest's own manifest and `--image-digest`, so ECR refuses the tag for any other manifest. It changes no other tag, and `-WhatIf` runs every check without tagging. A digest that already has a `prod-*` tag is checked again but gets no second tag;
  - prints the `environments.prod.gateway` setting to change next.
- `images/Findings.psm1`: the finding check, which makes no AWS call. `Read-FindingException` reads the exception lines in `CHANGELOG.md`, and `Resolve-Finding` decides each finding. A finding is accepted only when its ID is passed with `-AcceptFinding` and an exception line names that exact ID, gives a reason, and has a real expiry date that's today or later. An exception line is:
  - `- Finding exception: <finding ID>, expires <yyyy-mm-dd>: <reason>`
  - The finding ID is the last part of the Inspector finding ARN, which the script lists. It belongs to one digest, so a rebuilt image needs new exceptions. The runbook (task 16) will document the format.
- Tests: `images/promote.tests.ps1` (23 tests) runs the script with a stub `aws` that answers as ECR and Inspector do, and with PATH reaching only Terraform and System32. It checks Inspector's filters exactly, because a filter that matched nothing would let any image through. `images/Findings.tests.ps1` (16) tests the finding check with no stub. The script tests failed first with no script. The already-promoted test failed while the script tagged the digest again. The finding tests failed with no module. After Green, eight deliberate mistakes in the finding check and six in the script were each caught. One of them, passing every blocking finding as accepted to the check, wasn't caught at first, so a script test was added for a current exception without `-AcceptFinding`. Another, matching exception IDs by prefix, was caught only by chance, so a finding test now has an exception whose ID is the start of the finding's.
- `Set-TerraformOnlyPath` in `infra/tests/TerraformCode.psm1`: points PATH at System32 and a `terraform.cmd` that calls the real Terraform, so a script can read the settings but can't reach the real `docker` or `aws`. `images/token-refresher/build.tests.ps1` and the promotion tests use it.

### Fixed

- The gateway module's security groups and KMS key had no `Name` tag, which the design's Tags section gives every resource. They now do: each group's is its name, such as `claude-gateway-prod-alb`, and the key's is `claude-gateway-<env>`. The tests in `tests/security_groups.tftest.hcl` and `tests/kms.tftest.hcl` check them, and each check failed before its tag was added. A group tagged with a name other than its own and a dropped key tag were each caught. Task 10 in `tasks.md` now says every later subtask's test checks its resources' `Name` tags. The log group, roles, cluster, and task definition get theirs in the subtasks that complete them (10.8, 10.10, 10.12).

### Decided

- The token refresher's health check runs every 30 s, with a 5 s timeout, 3 retries, and a 60 s start period, which covers one failed first call and its retry 60 s later. The design gave no timings. With the fallback off, the gateway waits at least one interval for its first passing check. The design's ECS section now gives them.
- The task definition names the gateway's entry point, `claude`, so it doesn't depend on the gateway image's, which task 8 hasn't written. That image must have `claude` on its `PATH`.
- `config-init` logs under the `token-refresher` stream prefix, its image's, keeping the design's two prefixes. Its streams are still its own, `token-refresher/config-init/<task ID>`.
- The gateway gets the JWT and database secrets through the secret versions Terraform writes, so no task starts before they have values. The OIDC client secret has no value until the operator sets it, so the first deployment's tasks can't start and the circuit breaker may stop it. Tasks 14 and 18 now force a new deployment after the secret is set.
- The GCP build's OIDC sign-in settings go in the settings file's shared `oidc` section, `null` until G8, rather than waiting for task 11 with the gateway's defaults. Production then can't be deployed with sign-in wider than the GCP build's by accident (Requirement 6.9). The design's template had a placeholder for them and no setting.
- Where a managed policy sets its own `ANTHROPIC_DEFAULT_*_MODEL`, it keeps it, and `models.default_*` fills in only the ones it doesn't set. Task 11 brings each policy's values up to 4.7 or later, which only makes sense if they're kept. The `OTEL_LOG_*` variables are forced to `"0"` either way.
- The managed settings reach the module as an input, `managed_settings`, decoded by the environment root, rather than the module reading `config/managed-settings.yaml` itself. The module takes all its values from its inputs. Task 10.13 now says the root passes it, or `null` while the file doesn't exist.
- `gateway.yaml` writes each value with `jsonencode`, which YAML reads, rather than unquoted as the design's template had, so a value with `:` or `#` can't change the file's structure. The managed block is written with `yamlencode`.
- `session.ttl_hours` comes from each environment's `gateway.session_ttl_hours`, 1 in both, rather than being typed in. The setting already existed, and `config/validate.ps1` already checks it.
- The network check's targeted apply includes the execution role's policy, and each federation spike's includes the task role's token policy. A role's policy is its own resource, so targeting only the role would have created a role that couldn't pull images or write logs. Decision 2 in `tasks.md`, and tasks 12, 13, and 17, now say so.
- The execution role names the secrets by the ARNs Secrets Manager gives them, each with its random suffix, rather than by name with a `-??????` wildcard as the design had said. That's the tighter grant, it follows a recreated secret on the next apply, and it's what decision 2 in `tasks.md` relies on. The design's IAM section now says so.
- The log write statement names the log group's ARN and `<ARN>:*`, its streams. `PutLogEvents` acts on a stream, which the log group's ARN alone doesn't match.
- The Bedrock inference-profile ARN is in `bedrock.region`, where the gateway calls Bedrock, rather than a typed-in `us-east-2`. It's the same today. With another US region in the setting, the typed-in region would have denied every fallback request. The design's IAM section now says so.
- The database password secret is written after the database instance (`depends_on`). An ephemeral value is generated once per apply, which a scratch apply confirmed: two resources got the same value, and state held neither. If the two were written in parallel and the instance failed, Terraform would replace it next time with a new password while the secret kept the old one. In order, no targeted apply can write one without the other either. If the secret's write fails after the instance's succeeds, incrementing `credential_generation` again brings them back together. The design's Secrets table now says so.
- The JWT secret is 48 letters and digits, with no punctuation, for the same reason as the database password. Terraform writes it once, at version 1, because the runbook rotates it by hand. The design's Secrets table now says so.
- The database password is 40 letters and digits, with no punctuation. The gateway reads it from an environment variable into `gateway.yaml`, where some punctuation would need quoting. 40 characters is about 238 bits.
- The module creates the database's two log groups itself, before the instance, in task 10.6 rather than with the other log group in task 10.12. If RDS exported logs before they existed, it would create them with no retention and no key, and Terraform's apply would then fail on them.
- The connection budget uses conservative approximate limits: `db.t4g.micro` 80, `db.t4g.small` 180, `db.t4g.medium` 400, `db.m7g.large` 800. They come from PostgreSQL's default `max_connections`, `LEAST(DBInstanceClassMemory/9531392, 5000)`, with RDS's reserved memory taken off. The design had said about 200 for `db.t4g.small` and 80–110 for `db.t4g.micro`; it now gives the table's values.
- `rds.force_ssl` is applied with `pending-reboot`, which works whether RDS treats it as static or dynamic. The parameter group exists before the instance, so the value applies from the start. It's already PostgreSQL 18's default and is set so it can't change with AWS's defaults.
- The access log bucket lets `logdelivery.elasticloadbalancing.amazonaws.com` deliver logs, AWS's current policy for every Region, rather than us-east-2's Elastic Load Balancing account (`033677994240`), which AWS now calls the legacy policy ([Enable access logs for your Application Load Balancer](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/enable-access-logging.html)). The account ID in the allowed path, `AWSLogs/577881328002/`, limits it to this account's load balancers. The logs have no prefix. The design's Load balancer table now says so.
- The gateway module writes IAM and key policies with `jsonencode()`, as the bootstrap and network stacks do, not with `aws_iam_policy_document`, which tasks 10.2 and 10.8 had named for their Refactor steps. The module's tests use the mock AWS provider, which returns a random string for that data source's JSON (seen in a scratch test: the plan failed with "policy contains an invalid JSON"), so no test could check what a policy allows.
- The database's instance identifier is `claude-gateway-<env>`, so its log groups are `/aws/rds/instance/claude-gateway-<env>/*`, which the key policy names. The design hadn't named the identifier; its Database table and key policy entry now do.
- The gateway module takes `project` for its name, not `project.tags`. The environment roots apply the tags through the provider's `default_tags`. The network stack's outputs reach the module as an input, which the root reads from remote state, so the module's `data.tf` doesn't read that state. The module also has a `settings.tf`, like the network stack's. The design's Terraform layout was updated.
- `promote.ps1` doesn't tag a digest that already has a `prod-*` tag. It still checks the scan and findings, so running it again on a promoted digest is a safe way to confirm the digest can still be deployed. Task 9.1 and the design's release process now say so.

## 2026-11-27

### Infrastructure

- Task 7.3: the token-refresher image was built and pushed with `images/token-refresher/build.ps1` as `claude-gateway-token-refresher:2.41.1-20261127-1`, digest `sha256:edcf1004cedeabe0ddd1d030f6db029015dcde62bc4b3ea2720d1f957bb98b70`. ECR holds it as one OCI image manifest, with no attestation manifests. Inspector's coverage shows the digest `ACTIVE` (`SUCCESSFUL`), scanned 27 seconds after the push, and it has no findings. The digest is set in `environments.dev.gateway.refresher_image_digest`, and `config/validate.ps1` passes with 20 values pending.

### Added

- Tasks 7.1 and 7.2: the token-refresher image, `images/token-refresher`, not yet built or pushed. It's `public.ecr.aws/aws-cli/aws-cli:2.41.1` plus three scripts, installed as the commands the task definition names:
  - `write-config` writes `/run/gateway/gateway.yaml` from `GATEWAY_YAML` and `/run/gcp/credentials.json` from `GCP_CREDENTIALS_JSON`, byte for byte and mode 0640, and fails without writing anything if either is unset or empty.
  - `refresh` asks STS for a 3600-second RS256 token for `GCP_TOKEN_AUDIENCE` every 900 s, writes it through `token.tmp` and a rename, retries after 60 s, and stops a call after 60 s. Each failure logs `TOKEN_REFRESH_FAILED` with the reason and keeps the current token. It never logs the token, refuses to start without an audience, and exits 0 at once on SIGTERM.
  - `healthcheck` passes while the token is non-empty and under 1800 s old.
  - They share their paths and intervals through `common.sh`. The image runs as UID 65532 and creates `/run/gateway` and `/run/gcp` owned by it, and installs no packages.
- `images/token-refresher/build.ps1`: refuses a missing or unpinned `images.aws_cli_image_tag` before calling Docker or AWS, then builds one `linux/amd64` manifest with no attestations, pushes it with the next free `2.41.1-<yyyymmdd>-<n>` tag, and prints the digest. `images/ImageTags.psm1` numbers the tags, for reuse by the gateway build and `promote.ps1`.
- Tests: `images/token-refresher/token-refresher.tests.ps1` (28 tests) builds the image and runs each script in a container with a read-only root filesystem and task-like volumes, with a stub `aws` command. `images/token-refresher/build.tests.ps1` (6) and `images/ImageTags.tests.ps1` (3) need no Docker or AWS. The image tests failed first with no base image tag, then each script test failed for its own reason while the scripts were empty. After Green, eight deliberate mistakes in the scripts and three in the build and tag code were each caught. A fourth, comparing tag numbers as text, changed nothing, because `Measure-Object` already compares numeric text as numbers.
- `.gitattributes` keeps `*.sh` files LF in every checkout, because Git on Windows (`core.autocrlf`) would otherwise give them CR line endings that break them in the image. A test checks the attribute and the files.

### Fixed

- The first real run of `images/token-refresher/build.ps1` failed at `docker login` with "error storing credentials ... The stub received bad data." The ECR password is 3,068 characters, 6,136 bytes as Windows stores it, and Windows Credential Manager holds at most 2,560, so Docker Desktop's credential store (`credsStore: desktop`) can't save it. A temporary Docker config with no `credsStore` wasn't enough on its own: Docker on Windows then falls back to `docker-credential-wincred`, which is on PATH in Docker Desktop's `resources\bin` folder, and failed the same way.
  - `build.ps1` now signs in and pushes with a temporary Docker config that has no credential store, with every folder that holds a `docker-credential-*` helper left off PATH, and with `DOCKER_HOST` set to the current context's engine, because a new config has none of Docker Desktop's contexts. The password stays in that config's `config.json` until the build ends, when the folder is deleted, whether the build succeeds or fails, and `DOCKER_CONFIG`, `DOCKER_HOST`, and PATH are restored. The user's own Docker config isn't changed.
  - Three tests in `images/token-refresher/build.tests.ps1` cover it, with `docker` and `aws` stubbed and the real tools unreachable: the temporary config has no credential store and is deleted afterward, no credential helper is on PATH during the login and push, and a failed push still deletes the config and restores the variables. Each failed before its change; the last one failed with the cleanup moved out of the `finally` block.
  - Checked by hand the same way, without pushing: `docker login` to the ECR registry succeeded, the login could read the repository, `buildx` built the image, and the folder was removed.
- Every build of the token-refresher image warned `InvalidDefaultArgInFrom`, because `AWS_CLI_IMAGE_TAG` has no default. It has none on purpose: `config/settings.yaml` is its only source, and `build.ps1` and the tests always pass it. The `Dockerfile` now skips that check with a `# check=skip=InvalidDefaultArgInFrom` directive, and a new image test runs `docker build --check`, which failed with the warning before the change. The change is to comments only, so the pushed image didn't need rebuilding.

### Changed

- `test.ps1` lists skipped tests by block. The image tests skip themselves when no Docker engine is running, so a run without Docker passes but shows `SKIPPED 22 tests`.
- `Read-Settings` in `infra/tests/TerraformCode.psm1` takes an optional `-Path`, so `build.ps1` can be tested on a copy of the settings file.

### Decided

- The token-refresher base image is `public.ecr.aws/aws-cli/aws-cli:2.41.1` (`images.aws_cli_image_tag`), the release on the admin workstation, which has `sts get-web-identity-token`. One fewer settings value is pending (21).
- All three containers run as UID 65532, distroless's `nonroot` user, so a gateway image on `gcr.io/distroless/cc-debian12:nonroot` matches without changes. It's the `UID` build argument if Luke's gateway image uses another. The design's ECS section now names it.
- The image tests run with `test.ps1` and are skipped, with a listing, when Docker isn't running, rather than kept in a separate script that's easy to forget. Task 7.1 names the test file `token-refresher.tests.ps1` instead of `test.ps1` for this reason.

## 2026-11-24

### Infrastructure

- Task 6: `docs/handoff-netops.md` (request N3) was sent to DOT Netops by email. Task 6 completes when the attachment shows a route table association and a traceroute to `10.231.230.10` reaches AWS.

- Task 5.3: the network stack was applied after plan review (32 added, 0 changed, 0 destroyed), with its state in `claude-gateway-tfstate-577881328002` under `claude-gateway/network.tfstate`. The VPC is `vpc-0ddd1300bbf50e43d` and the Transit Gateway attachment is `tgw-attach-0f0dfd97dca1a604f`, which the DOT Netops request (task 6) names. Checked with the AWS CLI afterward:
  - The VPC is `10.231.230.0/23`, with no IPv6 block, and DNS resolution and hostnames on. It has no internet or NAT gateway.
  - The attachment is `available` on the two Transit Gateway subnets (`10.231.230.224/28` in `use2-az1`, `10.231.231.224/28` in `use2-az2`), DNS support on, appliance mode off, and has no Transit Gateway route table association yet.
  - The route tables match the design: app has `0.0.0.0/0` to the Transit Gateway and the S3 endpoint's route; load balancer has only `pl-0082be12f935f8c02` to the Transit Gateway; data and Transit Gateway have only the local route. The VPC's main route table, which no subnet uses, has only the local route.
  - Flow logs are `ACTIVE` with delivery `SUCCESS`, and the log group has streams. Both Resolver rules and the Route 53 Profile show `COMPLETE`; the VPC also has AWS's automatic `rslvr-autodefined-rr-internet-resolver` association, which every VPC gets. The default security group has no rules.
  - A plan against the stored state shows no changes.

- Task 4.3: the bootstrap stack was applied after plan review (1 imported, 13 added, 0 changed, 0 destroyed). The plan showed the outbound federation setting as an import with no changes. Inspector is now on for ECR, the registry uses `ENHANCED` scanning with one `CONTINUOUS_SCAN` rule for `claude-gateway*`, and the state bucket and both ECR repositories exist. The stack's state was then moved into `claude-gateway-tfstate-577881328002` under `claude-gateway/bootstrap.tfstate` with `terraform init -migrate-state`, and a plan against it shows no changes.

### Decided

- Inspector's ECR rescan setting stays at its default for newly activated accounts: an image is monitored for 7 days after it's pushed and 7 days after it last runs in ECS (`DAYS_7`, `LAST_IN_USE_AT`). The design had said `LIFETIME`, which Terraform can't set. Running images stay monitored; an unused rollback image stops being rescanned after 7 days. The design's Container images section and the requirements' Image scanning entry were updated.
- Requirement 8.11 now says what's rescanned: each image while Inspector monitors it, for 7 days after it's pushed and 7 days after it last runs, so running images stay monitored and unused stored images don't. Requirement 8.13 now also refuses promotion while the digest's scan isn't active, including after monitoring expires, because Inspector closes an expired image's findings and promotion would otherwise pass on them; such an image is rebuilt. The design's release process and task 9.1's tests follow. The criterion count is unchanged (134).

- OIDC client secrets are handed over on an unrecorded call. The IdP administrators have no AWS access, and an environment's `oidc-client-secret` exists only after its first apply. So the administrator generates the client secret during the call and shows it once, and the operator enters it into Secrets Manager. Production gets a new client secret on its existing registration rather than a copy of the GCP build's, so either can be revoked without affecting the other. Development's registration is created now, without a secret. The design's IdP handoff and task 2 were updated.
- The GCP handoff also asks who administers the IdP registrations (G9), and the IdP handoff goes to them once the GCP team names them.

### Added

- Task 6's request to DOT Netops, `docs/handoff-netops.md`, not yet sent: associate the attachment `tgw-attach-0f0dfd97dca1a604f` with the spoke route table, propagate `10.231.230.0/23`, confirm the default route to the shared services VPC, and open TCP 443 from the state network. It describes the attachment and this VPC's routes, says how we'll check the result, and includes the design's Egress table for reference. Before it was written, a traceroute to `10.231.230.10` stopped at `10.16.3.2` and the attachment had no association, which is task 6's Red check.

- `docs/handoffs.tests.ps1` now also covers `docs/handoff-netops.md`: it must carry the attachment ID, the account, the VPC block, the attachment subnets, the Transit Gateway, the state network prefix list, N3, and every row of the design's Egress table. Every attachment, Transit Gateway, VPC, and prefix list ID and every CIDR block in any handoff document must be one in the settings file or the requirements; a planted wrong value of each kind was caught. The tests failed on the empty document before it was written. They now read the settings file through `Read-Settings` in `infra/tests/TerraformCode.psm1` instead of their own copy of that code.

- Tasks 5.1 and 5.2: the network stack, `infra/network`, not yet applied. It reads `config/settings.yaml` and creates the VPC `claude-gateway` (`10.231.230.0/23`, IPv4 only, DNS resolution and hostnames on); eight subnets, four tiers in each of `use2-az1` and `use2-az2`, placed by AZ ID, none assigning public IPs; one route table per tier, with inline routes so Terraform also removes routes added outside it (app: `0.0.0.0/0` to the Transit Gateway; load balancer: only the state network prefix list to the Transit Gateway; data and Transit Gateway: local only); the Transit Gateway attachment `claude-gateway` on the two Transit Gateway subnets, DNS support on, appliance mode off, default route table settings left to DOT Netops; the S3 gateway endpoint on the app route table, allowing only `s3:GetObject` on the ECR layer bucket; the two Resolver rule associations and the Route 53 Profile association; flow logs for all traffic to `/vpc/claude-gateway/flow-logs`, kept 30 days; and the default security group with no rules. Its state key is `claude-gateway/network.tfstate`, and its provider refuses any account but `577881328002`. Outputs: `vpc_id`, `vpc_cidr`, `app_subnet_ids`, `alb_subnet_ids`, `alb_subnet_cidrs`, `data_subnet_ids`, and `tgw_attachment_id`.

- Flow logs reach CloudWatch Logs through a new role, `claude-gateway-flow-logs`, which the design hadn't named. Only VPC Flow Logs, for flow logs in this account, can assume it, and it can write only to the flow log group. The design's Network section now describes it.

- Network tests: `infra/network/tests/network.tftest.hcl` (10 runs, mock AWS provider, no AWS calls) and `infra/network/tests/network.tests.ps1` (4 Pester checks of the backend, the provider block, the attachment's unset default route table arguments, and that no Netops ID is written into the code). The mock gives each subnet and route table its own ID, so the tests check which subnet uses which route table. The unset arguments are checked by Pester because a plan can't tell an unset computed argument from an unknown one; task 5.1 was updated to match.

- `infra/tests/forbidden-resources.tests.ps1`: fails if any stack under `infra/` declares an internet, NAT, or egress-only internet gateway, a VPC endpoint other than a gateway endpoint, any Transit Gateway resource but the one VPC attachment, a prefix list or prefix list entry, a Resolver rule, or a Route 53 Profile or profile resource association. Data sources and associations are allowed. It also checks that the one attachment is in the network stack. 28 cases plant each forbidden type, and each allowed one, in a temporary folder.

- Every new test was seen to fail before the code it checks existed, and a NAT gateway planted under `infra/` was caught. Four deliberate mistakes in the network stack were each caught: an internet route on the load balancer subnets, public IPs on subnets, the attachment in the app and load balancer subnets, and a default route table association on the attachment.

- Tasks 4.1 and 4.2: the bootstrap stack, `infra/bootstrap`. It reads `config/settings.yaml` and creates the state bucket `claude-gateway-tfstate-577881328002` (versioned, noncurrent versions kept 90 days, SSE-S3, Block Public Access, `BucketOwnerEnforced`, TLS-only policy, `prevent_destroy`); the ECR repositories `claude-gateway` and `claude-gateway-token-refresher` (immutable tags, AES256, lifecycle rules keeping 10 `prod-*` images and 20 others); Inspector for ECR with `ENHANCED` continuous scanning of `claude-gateway*`; and an `import` of the outbound federation setting, with `prevent_destroy`. Its provider refuses any account but `577881328002` (`allowed_account_ids`). Outputs: `state_bucket`, `repository_urls`, and `outbound_issuer_url`.
- Bootstrap tests: `tests/bootstrap.tftest.hcl` (5 runs, mock AWS provider, no AWS calls) and `tests/bootstrap.tests.ps1` (5 Pester checks of the import block, `prevent_destroy`, the S3 backend, and the provider settings, which `terraform test` can't see). The backend check compares `backend.tf` with the settings file, because backend blocks can't read it. Each was seen to fail before the code it checks existed, and the bucket's `prevent_destroy` check was seen to fail with the setting removed.
- The AWS provider is pinned to `~> 6.74`, the release tested (6.74.0), with its lock file committed.
- Task 2's handoff documents, not yet sent:
  - `docs/handoff-gcp.md` for Luke and the GCP team: questions G1–G4, G8, and who administers the IdP registrations (G9), with reasons; the values table; the token's `iss`, `sub`, and `aud` claims; the `gcloud` commands; and the checks list.
  - `docs/handoff-idp.md` for the IdP administrators: confirm Production's redirect URI and report its assignment (G8), create Development's registration (G9), confirm refresh tokens for `offline_access`, and how client secrets are handed over.
  - Both are written for readers outside this project and ask that no secret be sent by email.
- `docs/handoffs.tests.ps1`, 38 Pester tests. Each document must carry the values its readers act on, read from `config/settings.yaml` (with Terraform's YAML parser) and the requirements: the issuer, task role ARNs, pool and provider IDs, `roles/aiplatform.user`, redirect URIs, `offline_access`, and its open questions. Every issuer URL, role ARN, redirect URI, Google role, and pool ID in any `docs/handoff-*.md` must be an expected one; a planted wrong value of each kind was caught.
- Checked against AWS's token claims documentation: for a role session, the token's `sub` is the role ARN, which the providers' attribute condition depends on.

### Fixed

- `test.ps1` failed on every applied stack unless `AWS_CONFIG_FILE` pointed at the repository's `.aws/config`. Once an operator sets a stack up with its S3 backend, its `.terraform` folder records the backend, and `terraform init -backend=false` still reads that record, which needs the backend's AWS profile. Setting `AWS_CONFIG_FILE` in `test.ps1` wouldn't have been enough: with the profile defined but no current sign-in, the same init still failed. `test.ps1` now runs each stack's Terraform tests through `Invoke-TerraformTest` (`infra/tests/TerraformTest.psm1`), which points `TF_DATA_DIR` at `.tools\terraform-test` for the run, so the tests need no AWS profile or sign-in and never touch an operator's `.terraform` folder. The folder is shared by every stack, so the AWS provider is downloaded once per clone, and `.gitignore` already excludes `.tools/`. `infra/tests/TerraformTest.tests.ps1` covers it with a stack whose backend record names an undefined profile; that test failed with the profile error before the change.

### Changed

- The requirements now record the network stack's VPC and attachment IDs in Confirmed environment, where the handoff tests read the attachment ID. The Introduction says the VPC was created, and N3 names the attachment ID.

- `infra/bootstrap/tests/bootstrap.tests.ps1` now uses the shared helpers in `infra/tests/TerraformCode.psm1` to read `.tf` files and the settings file, instead of its own block parser and regular expressions over `settings.yaml`. Its checks are unchanged.

## 2026-11-23

### Decided

- Tests use Pester 6.2.0, the current release, instead of Pester 5. It's saved into `.tools/Modules` in each clone, which `.gitignore` excludes, instead of being installed for the user. On state workstations the user module folder is on a network share (`\\itcfs007\HOME`). Task list decision 1 and task 1.1 were updated to match.
- Both environments use the Vertex AI `us` multi-region endpoint and never `global`, so model requests are processed in the US (Requirements 5.1 and 5.9). Without `global` there's no upstream failover beyond Google's own routing across US regions; Amazon Bedrock stays open as U3.
- Developers can use only Claude 4.7 and later, the models the `us` endpoint serves, so each environment has one upstream (Requirement 5.8). The gateway refuses any other model, and new sessions and background tasks start on allowed defaults (Requirement 5.10). Any older model in the GCP build's configuration is replaced with the newest enabled model of the same family (Requirement 5.11). A `us-east5` second upstream for older models was considered and dropped.
- Both environments' managed settings include a `match: {}` catch-all policy, so a developer who matches no other policy still gets the default models, `enforceAvailableModels: true`, and the content-logging settings. If the GCP build has none, the one added sets only those keys and grants no extra access (Requirements 5.12 and 5.13).
- GCP questions answered from Google's documentation (November 23, 2026):
  - **G5 (second location):** answered. Claude 4.7 and later are served only at `us`, `eu`, and `global`, and `us` already routes across US regions.
  - **G6 (`global` and data residency):** answered by not using `global`. Requests to `global` can be processed outside the US.
  - **G2, G4, and G7** were narrowed: the exact org policy value needed, which models to report, and the exact quota metrics to read.
- The RAM share was re-read: eight network resources, unchanged, and none of them relates to Google Cloud.
- **U3 (Amazon Bedrock fallback):** answered yes. Both environments list Bedrock in this account after Vertex AI, in us-east-2 with US inference profiles only, and `bedrock.enabled` in the settings file turns it off if Luke doesn't want it (Requirements 5.14, 5.15; design D11). A warning alert fires whenever Bedrock serves a request, because the gateway also fails over on Vertex `429` and `401`/`403` and would otherwise move traffic and spend to the AWS bill unnoticed (Requirement 9.11). Bedrock model invocation logging must stay off (Requirement 9.12).
- **G7 (Vertex AI quotas):** answered by decision. The design assumes Google's published default quotas on the `us` endpoint instead of asking the GCP team for the project's actual values. If the project's quota turns out lower, Vertex AI's `429` responses move requests to Bedrock, and the fallback alarm fires. G7 was dropped from the GCP handoff.
- **U2 (tag values):** answered. `Owner` is `odot-platform-team`, the value this account's other resources use. The `CostCenter` tag is dropped, because no one bills AWS costs back and `Project` already separates this project's costs. Every user question is now answered.
- While the Bedrock fallback is on, a failure to get AWS-signed tokens no longer takes tasks down. The token refresher becomes non-essential with a container restart policy, the gateway waits only for it to start, and the critical alarm still fires, so requests continue through Bedrock (Requirements 5.7 and 5.16). With the fallback off, the refresher stays essential as before.
- Outbound identity federation was turned on before the bootstrap stack exists, so the GCP team can configure their side now. The bootstrap stack imports the setting and protects it with `prevent_destroy`, because destroying the resource would turn federation off for the whole account.

### Added

- Task 1: the design's folder layout under `infra/`, `images/`, `docs/`, and `verify/`, with every listed file empty for now, and `test.ps1`, which runs `terraform test` in every folder with a `tests/` folder of `*.tftest.hcl` files, every `*.tests.ps1` file with Pester, and the three spec checks, and exits 1 if any fail. Each kind was shown to make it fail with a sample failing test. A `tests/` folder with only Pester files, such as task 5.1's `infra/tests/`, isn't treated as a Terraform root.
- `config/validate.tests.ps1`, 11 Pester tests that pin `config/validate.ps1`'s current behavior: the real file passes, and copies with a secret-like key, Production at 1 task, Production Single-AZ, `vertex_region: global`, a model older than 4.7, a default model missing from `allowed`, a non-US Bedrock region, or a `CostCenter` tag fail, each with its own error message. Each case was first run with a valid value and seen to fail. The tests stop if the text a case replaces is no longer in `settings.yaml` exactly once, and they work with either line ending.
- README sections on running the tests, and the new folders in the repository layout.
- `tasks.md`, the implementation plan: 21 tasks in the design's apply order (bootstrap, network, DOT Netops routing, Development, Production), each written red/green/refactor, with blocked tasks naming their open question. It records four decisions the design left open: `terraform test` with mock providers and Pester 5 as the test tools; a targeted apply of an environment's foundation resources to give the network check and federation spikes their roles; scripted checks in a new `verify/` folder; and the settings keys `database.credential_generation`, `alerts.inspector_findings`, and the file `config/managed-settings.yaml`.
- `check-task-coverage.ps1`, which fails if an acceptance criterion has no task, a task names a criterion that doesn't exist, or a task's requirement list uses a range. All 134 criteria are covered.
- `check-question-refs.ps1` now also scans `tasks.md` and, once it exists, `docs/*.md`.
- `config/validate.ps1` now rejects any `project.tags` keys other than `Project`, `Owner`, and `ManagedBy`. It caught the old `CostCenter` entry before that was removed. 22 values remain pending.
- Requirements 5.14–5.16, 9.11, 9.12, and 11.10 for the Bedrock fallback (134 acceptance criteria), and design decision D11 with the upstream, task role permissions, egress host, alarm, failure modes, risks, verification, and a $0-when-idle cost line.
- A `bedrock` block (`enabled`, `region`) in each environment's settings, `true` and `us-east-2` in both. `config/validate.ps1` rejects a missing block, a non-boolean `enabled`, and a non-US region. Tested with `eu-west-1`, `"yes"`, and a missing block (rejected) and with `true`/`us-east-2` and `false` (accepted).
- Confirmed-environment entries for Bedrock in this account (US profiles for every Claude 4.7+ model, model access authorized, invocation logging off, permissions allowed by a policy simulation) and for the account's existing tags.

### Infrastructure

- The user turned on IAM outbound identity federation in DOT-Web-Internal with the AWS CLI. It's this project's first change in AWS. The account's issuer is `https://a13f4a62-0824-49a9-9611-a9e1aeefcd79.tokens.sts.global.api.aws`; its discovery document and key set are publicly reachable and offer RS256. The issuer is now in the requirements (G1, G2), the D3 description, and the GCP handoff commands, in place of the placeholder.

- AZ1 and AZ2 are a design decision, not a question for Netops: AZ1 is `use2-az1` and AZ2 is `use2-az2` (`us-east-2a` and `us-east-2b` in this account). Netops' labels name the two halves of the `/23`, following the layout of their own VPC (`10.231.120.0/24` and `10.231.121.0/24`).
- Netops questions resolved from the RAM share, AWS, and workstation tests (November 23, 2026):
  - **N5 (AZ meaning):** withdrawn. The AZs are this design's choice.
  - **N6 (Netskope):** Netskope left the internal Netops ALB (`sfw.dot.state.oh.us`) with its own Amazon-issued certificate, so no exception is expected. Verification step 5 confirms this for the gateway.
  - **N1 (egress IPs):** measured by the network check from inside the VPC, and needed only if GCP question G2 finds VPC Service Controls.
  - **N3:** now a request, not a question. A traceroute shows the state network doesn't route `10.231.230.0/23` to AWS until Netops associates and propagates the attachment.
- Network option 1: this project builds its own VPC in DOT-Web-Internal and attaches it to the DOT Netops Transit Gateway.
- Two Availability Zones are enough.
- DOT Netops assigned `10.231.230.0/23`: `10.231.230.0/24` for AZ1 and `10.231.231.0/24` for AZ2 (Netops question N3, partly answered).
- Internet egress goes through the Transit Gateway to the Netops shared services VPC. Netops confirmed that nothing blocks Google or the identity provider (N2) and that there's no standard VPC layout to follow (N4).
- Developer sessions last 1 hour (`session.ttl_hours: 1`), with silent refresh.
- Image security: Amazon Inspector continuously scans the project's ECR repositories, Critical and High findings alert Production's warning topic, and `promote.ps1` refuses images with open Critical or High findings unless the changelog records an exception (Requirements 8.11–8.13). The ODOT Socket Firewall was reviewed. It covers language package registries but not container images, so it applies to any future language-package install (Requirement 8.14), while Inspector covers images.
- Recovery target: restore Production within 1 hour in us-east-2, with no data-loss target, because the database holds only pending sign-ins and rate-limit counters. A region-wide outage is out of scope (Requirement 15).
- Alert recipients: every critical and warning topic in both environments sends to `matthew.rogers@dot.ohio.gov`. An individual address was chosen over distribution lists, as an accepted risk.
- All non-secret settings move to one file, `config/settings.yaml`, which every Terraform stack reads (Requirement 10.6).
- Prompt, response, and tool content is banned from every log and telemetry destination in both environments. Logs keep metadata only, managed settings set Claude Code's five content-logging variables to `0`, and verification checks with a marker prompt (Requirements 9.7–9.10).
- Production sign-in access is carried over unchanged from the GCP build. Who it allows will be recorded from Luke's configuration (G8) before go-live (Requirement 6.9).
- No spend limits: the gateway runs without per-developer caps, and no GCP budget alert is set up. Vertex AI spend is reviewed from the monthly GCP bill, as an accepted risk (Requirement 12.4).
- Production change control stays with operators who have `AdministratorAccess`: they apply from their workstations after plan review and Development verification (Requirement 8.10). A GitHub Actions pipeline with required approvals, and separate deployer permission sets, are deferred.

### Added

- Requirement 14 (Network), Requirement 15 (Recovery), Requirement 8.10 (Production change control), and Requirements 6.6–6.8 (session length and refresh tokens).
- A design failure mode for losing the Production database, and a restore drill that times both a backup restore and a new empty database.
- Design decision D10 (project-owned VPC); Network and Security groups sections with the subnet plan, route tables, S3 gateway endpoint, DNS associations, and flow logs; a separate `infra/network` Terraform stack; the Netops routing handoff; a network check as verification step 1; and shared network costs.
- Results of read-only AWS checks: the AZ name-to-ID mapping, an IAM and SCP policy simulation for the actions this project needs, the existing CloudTrail trail, service quotas, and RDS engine and instance availability.
- Netops questions N5 (meaning of "AZ1" and "AZ2") and N6 (Netskope do-not-decrypt exceptions for the gateway hostnames).
- README.md, CHANGELOG.md, and .gitignore, and the first commit for the GitHub repository `mrogers1-dot/ODOT-AWS-GCP_ClaudeCodeGateway`.
- `.gitignore` rules that keep Kiro's hooks, steering, and settings out of the repository and share only `.kiro/specs/`.
- `config/settings.yaml`, with every decided value and `null` placeholders naming the open question for each undecided one.
- `config/validate.ps1` and `config/validate/main.tf`. They check the settings file with Terraform's YAML parser for secret-like keys, invalid or overlapping CIDR blocks, AZ count, hostnames, email addresses, task counts, session length, log retention, and image digests, and list pending values. Tested against the real file (passes, 19 pending) and against five broken copies (all rejected).
- README sections on configuration and alerts.
- `.kiro/specs/claude-gateway-aws/check-ears.ps1`, which checks that every acceptance criterion uses an EARS pattern and reports the criterion count per requirement.
- `.kiro/specs/claude-gateway-aws/check-question-refs.ps1`, which checks that every reference to an open question (G, N, or U) in the requirements, design, README, settings file, and diagram source points at a question that's still open.
- Confirmed-environment entries for the Netops reference service (`sfw.dot.state.oh.us`), the Netops VPC layout, state network routing, egress IPs, and the AZ decision.
- Design evidence that DOT Netops already runs the CNAME-to-internal-ALB pattern (decision D1), and a network check that resolves `sfw.dot.state.oh.us`, records the egress IP, and tests inbound routing.

### Changed

- `check-question-refs.ps1` now checks files that have only one line. Before, it read such a file one character at a time and so missed any reference in it. This was found while testing `test.ps1` with a one-line sample document.
- Tasks: the network check (task 12) no longer waits on the GCP team. It targets only Development's KMS key, log group, security groups, execution role, and ECS cluster. The task role, whose policy needs the GCP project number, is added by the federation spike (task 13). Task 10.1 now refuses `null` settings with a precondition on each resource that uses them, rather than in variable validation, and tests that the network check's targeted plan succeeds while GCP and IdP values are still `null`.
- Requirement 5.1 now names the `us` endpoint, and Requirement 5.8 replaced Production's conditional failover upstream with the Claude 4.7 floor. Requirements 5.9 (no `global` endpoint), 5.10 (model allowlist enforcement and allowed defaults), 5.11 (replacing older models), 5.12 and 5.13 (the catch-all policy), and 11.9 (model verification) were added, and 6.5 now excepts those changes from carrying the GCP build over unchanged. Requirement 5.8 also says an alias such as `sonnet` counts as the model its default resolves to. The requirements now have 128 acceptance criteria.
- Settings: `vertex_region` is `us` in both environments. `vertex_failover_region` was removed, and each environment has a new `models` block (`allowed`, `default_opus`, `default_sonnet`, `default_haiku`), pending G4 and G8. 24 values remain pending.
- `config/validate.ps1` now rejects any `vertex_region` other than `us`; any model older than Claude 4.7 or in an unrecognized ID form; and any default model missing from `models.allowed`. Tested with copies that set `global`, `claude-haiku-4-5`, `claude-sonnet-4-5@20250929`, `claude-3-5-sonnet`, and a default missing from the list (all rejected), and with a 4.7+ list and with every model value `null` (accepted).
- Design: `gateway.yaml` has one `us` upstream, `auto_include_builtin_models: false`, a `models:` list from the settings file, and managed-settings defaults. Egress (`aiplatform.us.rep.googleapis.com`), D6 upstream availability, D9, the GCP handoff, failure modes, and verification step 7 follow. New risks cover the gateway rejecting `region: us`, which hasn't been tested yet, and having no upstream failover.
- New confirmed-environment entries: Vertex AI endpoints for Claude, models offered, model allowlist enforcement, data residency, default quotas, and the federation org policy.
- The network diagram now shows the selected design: two AZs, the assigned CIDR blocks, four subnet tiers, and egress through the shared services VPC. It's dated November 23, 2026.
- `diagrams/export-pdf.ps1` now waits for each output file and stops with an error if one isn't written. Earlier runs could finish while leaving an old PNG in place.
- RDS is pinned to PostgreSQL major version 18, the current default in us-east-2.
- The risk that Organization policies block federation is lowered from Medium to Low, based on the policy simulation.
- The total cost estimate is now about $275–293 per month, including about $40–46 for shared items (the network and Inspector scanning).
- ECR scan-on-push is replaced by Inspector enhanced scanning, and the release process's promotion step now checks findings first.
- The design no longer uses `.tfvars` files. Stacks read `config/settings.yaml`, and releases set image digests there.
- The requirements review is complete. 34 of the 122 acceptance criteria were rewritten into EARS form without changing their meaning or numbering. Criteria 9.5 (telemetry) and 15.4 (region-wide outage) became real requirements in place, so references to 9.6–9.10 and 15.5 still match.

### Removed

- The proxy-only egress alternative and the conditional VPC interface endpoints.
- User question U1 (network approach), now answered.
- The three Kiro hook files, removed from the repository but kept locally. They remain in the first commit's history.

### Security

- The GitHub repository was publicly readable for a few minutes after the first push. It was made private the same day, and anonymous requests now return 404. No credentials were in the files; they did include account IDs, network addresses, and the original request email.

## 2026-11-17

### Added

- The first network topology diagram, a draft of option 1 with three AZs and two egress alternatives, exported as PDF and PNG, with the `export-pdf.ps1` script.

## 2026-11-16

### Decided

- The deployment is production: no single point of failure inside the account.
- There are two environments, Production and Development, both in DOT-Web-Internal. Nothing this project builds goes in another account.
- The Development hostname is `claude-gateway-dev.internal.dot.state.oh.us`.
- Certificates are ACM public certificates, validated with CNAME records in public DNS.
- Log retention is 30 days. The design's recommended tag set is adopted. This project creates its own Terraform state bucket, because none exists.
- Earlier answers from this period: AWS account DOT-Web-Internal (`577881328002`), region `us-east-2`, federated Google credentials, Terraform, and network access through the DOT Netops RAM share.

### Added

- The design document: architecture, decisions D1–D9, components, release process, handoffs, failure modes, verification, cost estimate, and risks.
- Requirement 13 (Production and Development environments).
- Read-only AWS discovery. It found no VPC in us-east-2 and read the shared Transit Gateway, prefix lists, Resolver rules, and Route 53 Profile. Outbound identity federation is off.
- Open questions grouped by owner: GCP team, project owner, and DOT Netops.

### Changed

- The requirements were revised for production: 2–4 tasks across AZs, Multi-AZ RDS, customer-managed KMS keys, critical and warning alerts, load balancer access logs, and resilience tests before go-live.

## 2026-11-09

### Added

- The original request (`GCP_SourceEmail_Document.txt`).
- The first requirements draft. It identified the gateway as Anthropic's Claude apps gateway, set requirements 1–12, and listed the open questions.
