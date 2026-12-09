# Implementation Plan

This plan turns the design into ordered, checkable steps. It builds the shared foundations first, then the network, then Development, then Production, which is the design's apply order: `bootstrap` → `network` → DOT Netops routing → `envs/dev` → `envs/prod`. Work that doesn't wait on another team is grouped early so it can run while the open questions are answered.

## How to use this plan

- **Order.** Tasks are in dependency order. A task marked **Parallel** can run while earlier tasks wait on another team.
- **Red, green, refactor.** Every task that changes code starts with a check that fails:
  1. **Red:** write one failing test, or run the check, and see it fail for the expected reason.
  2. **Green:** write the least code that makes it pass.
  3. **Refactor:** tidy the code while the tests stay green.

  Tasks that change live infrastructure use the design's verification step as the check: run it first and see it fail, make the change, then run it again. Operator tasks that change no code have Red and Green steps only.
- **Blocked by** names an open question from the requirements (G1–G4, G8, G9, N3). Do the parts of a task that don't need the answer; leave the rest unchecked.
- **Operator** marks a step a person runs from the admin workstation with the `dot-web-internal` SSO profile, after reviewing the `terraform plan` output.
- **After every task:** run `config/validate.ps1` if the settings changed, `terraform fmt -check` and `terraform validate` in every stack that changed, and `test.ps1` (task 1.1). Add a `CHANGELOG.md` entry.
- **Coverage.** Each task's `_Requirements:_` line names the acceptance criteria it satisfies. `check-task-coverage.ps1` fails if a criterion has no task or a task names a criterion that doesn't exist. Run it after editing this file.

## Decisions this plan makes

The design leaves these open. Each is easy to change before the task that depends on it starts.

1. **Test tools.** Terraform code is tested with `terraform test` and mock providers, which run `plan` only, make no AWS calls, and need no credentials. PowerShell scripts are tested with Pester 6.2.0, the current release. The workstation has Pester 3.4.0, and its CurrentUser module folder is on a network share, so task 1.1 saves Pester into `.tools/Modules` in the repository, which `.gitignore` excludes, and `test.ps1` loads it from there. Each clone saves it once. The token-refresher scripts are tested inside their own image with a stub `aws` command. Test files sit next to what they test (`tests/` folders for Terraform, `*.tests.ps1` files for scripts), an addition to the design's layout.
2. **Where the early checks get their roles.** The network check (verification step 1) needs an ECS cluster, an execution role, a log group, and security groups before Development's full stack exists. The federation spikes (step 3) also need the environment's task role. Both get them from a targeted apply (`terraform apply -target=...`) of the environment stack:
   - The network check targets only Development's KMS key, log group, security groups and the tasks' HTTPS egress rule (`aws_vpc_security_group_egress_rule.service_https_out`), execution role and its policy (`aws_iam_role_policy.execution`), and ECS cluster. A role's policy and a group's rule are each their own resource, so targeting the role or the group alone wouldn't apply them. None of these needs a GCP or IdP value, so the check waits only on N3. Targeting the execution role's policy also creates the environment's three secrets, because it names them; the OIDC client secret stays empty until task 14.
   - Each spike adds its environment's task role and its token policy (`aws_iam_role_policy.task`), which needs the Google audience and so the GCP project number (G1, G8).
   - A targeted apply works while other settings are still `null` only if each resource checks just the settings it uses, which task 10.1 requires.

   The design says the spike runs "before its full stack" but not how.
3. **Scripted checks.** Verification steps that are only commands (1, 3, 4, 5, 6, the Bedrock logging check, and the marker search) become scripts in a new `verify/` folder, so each is the Red and Green check for the task that needs it. So did two more on December 9, 2026: the Bedrock model check for tasks 14, 18, and 20, and step 9's cross-environment database check for task 19.1. The other steps stay manual and are written up in the runbook.
4. **Settings the design implies but doesn't name.** `database.credential_generation` (the design first called it `db_password_version`) counts database password rotations. Its name avoids `password`, `secret`, and `token`, which `config/validate.ps1` rejects as secret-like. `alerts.inspector_findings` is `true` for Production and `false` for Development, because the environment roots may differ only in their settings (Requirement 10.2). The GCP build's managed settings go in `config/managed-settings.yaml`, the file "next to the settings file" the design mentions. The GCP build's OIDC sign-in settings, which the design's `gateway.yaml` template takes "from the GCP build", go in the shared `oidc` section as `scopes`, `allowed_email_domains`, `groups_claim`, and `userinfo_fallback`, `null` until G8, and `""` for one the GCP build doesn't set.

## Tasks

### Phase 1: Shared foundations (start now)

- [x] 1. Prepare the repository and test tools

- [x] 1.1 Create the layout and a single test runner
  - Create `infra/`, `images/`, `docs/`, and `verify/` with the files the design's Terraform layout lists, empty for now. `verify/` has a `.gitkeep`, because the layout lists no files for it.
  - Save Pester 6.2.0 into the repository: `Save-Module Pester -RequiredVersion 6.2.0 -Path .tools\Modules -Repository PSGallery`. `.gitignore` excludes `.tools/`.
  - Write `test.ps1` at the repository root. It runs `terraform test` in every folder whose `tests/` folder holds `*.tftest.hcl` files, every `*.tests.ps1` file, and the three spec checks, and exits non-zero if any fail.
  - **Red:** add a deliberately failing sample test; `test.ps1` exits 1. **Green:** remove it; `test.ps1` exits 0. **Refactor:** none expected.
  - _Requirements: 10.1_

- [x] 1.2 Pin `config/validate.ps1`'s current behavior with tests
  - `config/validate.tests.ps1` runs the script against copies of `settings.yaml` in a temporary folder. The real file passes. Each of these fails: a secret-like key, Production at 1 task, Production Single-AZ, `vertex_region: global`, a model older than 4.7, a default model missing from `allowed`, a non-US Bedrock region, and a `CostCenter` tag.
  - These tests pass from the start. They protect the later edits to the script in tasks 10.1 and 11.
  - **Red:** before writing each case, break the fixture the other way (for example, a valid region) and confirm the test fails. **Green:** restore the case. **Refactor:** share fixture setup between cases.
  - _Requirements: 10.6, 7.3, 5.8, 5.9, 3.3, 13.6_

- [ ] 2. Write and send the GCP and IdP handoffs **(Parallel; send first, because the answers unblock most later tasks)**
  - `docs/handoff-gcp.md`: questions G1–G4 and G8 with their reasons, and G9's question of who administers the IdP registrations, the values table, the `gcloud` commands, and the checks list, all from the design's GCP handoff section. It names the issuer `https://a13f4a62-0824-49a9-9611-a9e1aeefcd79.tokens.sts.global.api.aws` and each environment's task role ARN as the only accepted subject, and asks for `roles/aiplatform.user` only.
  - `docs/handoff-idp.md`: confirm Production's redirect URI and report who the registration is assigned to (G8, Requirement 6.9); create Development's registration, without a client secret yet (G9); confirm the IdP issues refresh tokens for `offline_access` or its equivalent. Client secrets go straight into Secrets Manager, never by email or chat: each is generated and handed over on an unrecorded call once the environment's secret exists, and Production gets a new client secret on its existing registration.
  - **Red:** `docs/handoffs.tests.ps1` reads the values each document must carry (issuer URL, task role ARNs, provider and pool IDs, redirect URIs, and the open questions) from `config/settings.yaml` and the requirements, and fails while the documents are empty. It also fails on any issuer URL, role ARN, redirect URI, Google role, or pool ID in a handoff document that isn't an expected one, shown by planting a wrong value of each kind. **Green:** write the documents; the tests and `check-question-refs.ps1`, which also scans `docs/*.md`, pass. **Operator:** send the GCP document now, and the IdP document once the GCP team names the IdP administrators (G9).
  - The GCP document was sent to the GCP team; its date wasn't recorded. Recorded December 7, 2026, while waiting for the answers. The IdP document is written and waits for G9.
  - _Requirements: 5.4, 5.5, 6.2, 6.7, 13.3_

- [ ] 3. Record each answer as it arrives **(ongoing until no question is open)**
  - Set the answered values in `config/settings.yaml`, remove the question's row from the requirements' open questions (its number is retired, not reused), and add a `CHANGELOG.md` entry under **Decided**.
  - **Red:** `config/validate.ps1` lists the value as pending, and after the row is removed, `check-question-refs.ps1` lists every place that still names the question. **Green:** set the value and update each listed place; both checks pass, and `validate.ps1` lists one fewer pending value.
  - _Requirements: 10.6_

- [x] 4. Bootstrap stack (`infra/bootstrap`)

- [x] 4.1 Tests for the bootstrap stack
  - `infra/bootstrap/tests/bootstrap.tftest.hcl`, with a mock AWS provider, asserts:
    - State bucket `claude-gateway-tfstate-577881328002`: versioning on, noncurrent versions expire after 90 days, SSE-S3, all four Block Public Access settings, `BucketOwnerEnforced`, a bucket policy that denies `aws:SecureTransport = false`, and no `force_destroy`.
    - ECR repositories `claude-gateway` and `claude-gateway-token-refresher`: `IMMUTABLE` tags, `AES256`, and lifecycle rules keeping 10 `prod-*` images at priority 1 and 20 other images at priority 2.
    - Inspector enabled for `ECR`, and registry scanning `ENHANCED` with one `CONTINUOUS_SCAN` rule for `claude-gateway*`.
    - `aws_iam_outbound_web_identity_federation` is declared with an `import` block for `577881328002`.
    - Provider default tags are `project.tags` plus `Environment = shared` and `TerraformStack = bootstrap`.
  - `terraform test` can't see import blocks, `lifecycle` settings, or provider arguments, so `infra/bootstrap/tests/bootstrap.tests.ps1` (Pester) reads them from the `.tf` files: one import of the federation setting with `id = local.account_id`, `prevent_destroy` on the federation setting and the state bucket, and one AWS provider using `local.default_tags`, the settings' region, and `allowed_account_ids`. Mock providers can't import, so the Terraform test overrides the federation resource with the account's issuer.
  - **Red:** run `terraform test` with no stack code; it fails.
  - _Requirements: 10.1, 3.2, 8.7, 8.9, 8.11_

- [x] 4.2 Write the bootstrap stack
  - **Green:** `versions.tf` (Terraform ≥ 1.11, `aws ~> 6.74`, the release tested), `main.tf`, and `outputs.tf` (state bucket, repository URLs, `outbound_issuer_url`), reading `config/settings.yaml`. The federation resource and the state bucket have `prevent_destroy = true`.
  - **Refactor:** move repeated names into locals built from `project.name` and `aws.account_id`.
  - _Requirements: 10.1, 5.3, 8.11_

- [x] 4.3 Apply the bootstrap stack **(Operator)**
  - **Red:** `aws inspector2 batch-get-account-status` shows ECR scanning off, and `aws ecr get-registry-scanning-configuration` shows `BASIC`.
  - **Green:** apply with local state. The plan must show the federation setting as an import with no changes; stop if it shows any change. Then add `backend.tf` (`use_lockfile = true`, key `claude-gateway/bootstrap.tfstate`), which `tests/bootstrap.tests.ps1` checks against the settings file, move the state to the bucket with `terraform init -migrate-state`, and delete the local copy. Both commands from the Red step now show Inspector on and `ENHANCED` scanning, and a plan against the bucket's state shows no changes.
  - Done November 24, 2026. Inspector's ECR rescan setting was left at its default (7 days after push or last use), not set to `LIFETIME`; see the design's Container images section.
  - _Requirements: 10.1, 8.11_

- [x] 5. Network stack (`infra/network`)

- [x] 5.1 Tests for the network stack
  - `infra/network/tests/network.tftest.hcl`, with a mock AWS provider, asserts:
    - VPC `10.231.230.0/23` with DNS resolution and DNS hostnames on and no IPv6 block.
    - Eight subnets, placed by AZ ID (`use2-az1`, `use2-az2`) with the CIDRs from `network.availability_zones`, none assigning public IPs.
    - Route tables: app has `0.0.0.0/0` to `tgw-06ff2337c6cc6fb3e` and the S3 endpoint; load balancer has only `pl-0082be12f935f8c02` to the Transit Gateway; data and Transit Gateway tables have no routes beyond local.
    - The Transit Gateway attachment uses only the two Transit Gateway subnets, with DNS support on, appliance mode off, and both default route table arguments unset.
    - The S3 gateway endpoint policy allows only `s3:GetObject` on `arn:aws:s3:::prod-us-east-2-starport-layer-bucket/*`.
    - Two Resolver rule associations and one Route 53 Profile association.
    - Flow logs for `ALL` traffic to `/vpc/claude-gateway/flow-logs`, retained 30 days, delivered by a role that only VPC Flow Logs in this account can assume and that can write only to that log group.
    - The default security group has no ingress or egress rules.
    - The outputs `vpc_id`, `vpc_cidr`, `app_subnet_ids`, `alb_subnet_ids`, `alb_subnet_cidrs`, `data_subnet_ids`, and `tgw_attachment_id` exist.
  - `terraform test` can't see unset arguments, backend blocks, or provider arguments, so `infra/network/tests/network.tests.ps1` (Pester) reads them from the `.tf` files: both attachment default route table arguments unset, the S3 backend matching the settings file, one AWS provider using `local.default_tags`, the settings' region and profile, and `allowed_account_ids`, and no Netops ID written into the code.
  - `infra/tests/forbidden-resources.tests.ps1` (Pester) fails if any `.tf` file under `infra/` declares an internet gateway, NAT gateway, egress-only internet gateway, interface VPC endpoint, Transit Gateway route, route table, association, or propagation, a Transit Gateway, a managed prefix list resource, or a Resolver rule resource. Data sources and associations are allowed.
    - It also rejects any other Transit Gateway resource, any VPC endpoint that isn't a gateway endpoint, and a Route 53 Profile or profile resource association, and checks that the one Transit Gateway VPC attachment is in the network stack (Requirements 10.3, 12.2).
    - Its own cases plant each forbidden type, and each allowed one, in a temporary folder.
  - The Pester tests share `infra/tests/TerraformCode.psm1`, which reads `.tf` files without comments, finds blocks, and reads the settings file with Terraform's YAML parser.
  - **Red:** the network tests fail with no stack code. For the Pester test, a sample `.tf` file with `aws_nat_gateway` in a temporary folder makes it fail.
  - _Requirements: 14.1, 14.2, 14.3, 14.4, 14.5, 14.6, 14.8, 14.9, 14.10, 12.2, 10.3_

- [x] 5.2 Write the network stack
  - **Green:** `backend.tf` (key `claude-gateway/network.tfstate`), `providers.tf` (default tags with `Environment = shared`, `TerraformStack = network`), `settings.tf`, `vpc.tf`, `tgw.tf`, `endpoints.tf`, `dns.tf`, `flow_logs.tf`, and `outputs.tf`. Netops resources are referenced by ID from `netops` in the settings file.
  - **Refactor:** build the subnets and route table associations with one `for_each` over AZs and tiers. Move `bootstrap.tests.ps1`'s block parser and settings reading into `infra/tests/TerraformCode.psm1`.
  - _Requirements: 14.11, 1.1, 8.9, 10.3_

- [x] 5.3 Apply the network stack **(Operator)**
  - **Red:** `aws ec2 describe-vpcs --region us-east-2` returns no VPC.
  - **Green:** apply after reviewing the plan, which must show only this project's resources. The VPC exists, and the attachment `claude-gateway` shows `available` with no Transit Gateway route table association yet.
  - Done November 24, 2026: 32 resources added. The VPC is `vpc-0ddd1300bbf50e43d` and the attachment is `tgw-attach-0f0dfd97dca1a604f`. Flow log delivery shows `SUCCESS`, and a plan against the stored state shows no changes.
  - _Requirements: 14.1, 14.6, 14.11_

- [ ] 6. Send DOT Netops request N3 **(Operator. Blocked by N3 for completion)**
  - Write `docs/handoff-netops.md` from the design's DOT Netops table, with the attachment ID from the network output `tgw_attachment_id` and the design's Egress table attached. Send it.
  - **Red:** a traceroute from the workstation to `10.231.230.10` stops at `10.16.3.2`, and `aws ec2 describe-transit-gateway-attachments` shows no association for the attachment.
  - **Green:** after Netops replies, the attachment shows an association, and the traceroute reaches AWS. Task 12 then confirms the full path.
  - `docs/handoffs.tests.ps1` checks that the document carries the attachment ID (read from the requirements' Confirmed environment), the account, the VPC block, the attachment subnets, the Transit Gateway, the state network prefix list, N3, and every row of the design's Egress table, and that every attachment, Transit Gateway, VPC, and prefix list ID and every CIDR block in any handoff document is an expected one.
  - Written November 24, 2026. The Red check was seen the same day: the traceroute stops at `10.16.3.2`, and the attachment `tgw-attach-0f0dfd97dca1a604f` is `available` with no association. Sent to DOT Netops by email on November 24, 2026. On December 1, 2026 DOT Netops reported the routes in the core, and the attachment shows an association (item 1). On December 3, 2026 HTTPS from the admin workstation (`10.115.140.139`) reached both load balancers, in the us-east-2a load balancer subnet, and got their `503`, so state network traffic to the load balancer subnets and its return work (items 2 and 4, for that subnet). On December 8, 2026 HTTPS from the workstation also reached Development's new us-east-2b load balancer node and got its `503` (items 2 and 4, for that subnet too). The network check still has to confirm internet egress (item 3), which failed on December 1, and the us-east-2b app subnet.
  - _Requirements: 14.7, 5.2_

### Phase 2: Images and promotion (Parallel)

- [x] 7. Token-refresher image (`images/token-refresher`)

- [x] 7.1 Tests for the token-refresher scripts
  - `images/token-refresher/token-refresher.tests.ps1` (Pester) builds the image and runs the scripts inside it with a stub `aws` on `PATH`, each container on a read-only root filesystem with `/run/gateway` and `/run/gcp` on volumes, as ECS runs them. It's named `*.tests.ps1` so `test.ps1` runs it; without a running Docker engine its image tests are skipped, and `test.ps1` lists them as skipped. Sleep intervals come from environment variables so tests run in seconds; the defaults stay 900 s and 60 s. The tests check:
    - `write-config.sh` writes `/run/gateway/gateway.yaml` from `GATEWAY_YAML` and `/run/gcp/credentials.json` from `GCP_CREDENTIALS_JSON`, each with mode 0640, and exits 0.
    - `refresh-token.sh` calls `aws sts get-web-identity-token` with `--region us-east-2`, the regional endpoint, `--audience "$GCP_TOKEN_AUDIENCE"`, `--signing-algorithm RS256`, and `--duration-seconds 3600`. It writes `token.tmp` and then renames it to `token`, so a reader never sees a partial file.
    - On a failed call, it logs `TOKEN_REFRESH_FAILED` and retries after the retry interval. A call that hangs is stopped after 60 s.
    - `healthcheck.sh` exits 0 when the token is non-empty and under 1800 s old, and non-zero when it's missing, empty, or older.
    - The image runs as a non-root UID, and `/run/gateway` and `/run/gcp` are owned by that UID.
    - Also: `write-config` writes the text byte for byte, leaving `${...}` references for the gateway, and writes nothing when either variable is unset or empty; `refresh` keeps the current token when a call fails or returns nothing, never logs the token, refuses to start without `GCP_TOKEN_AUDIENCE`, and exits 0 within seconds on SIGTERM as process 1; the scripts have LF line endings in Git; and the `Dockerfile` installs no packages.
  - **Red:** the tests fail with no scripts.
  - Done November 27, 2026. The tests failed first with no base image tag, then, with the `Dockerfile` written, each script test failed for its own reason while the scripts were empty. After Green, eight deliberate mistakes in the scripts were each caught.
  - _Requirements: 5.3, 5.6, 5.7, 8.8_

- [x] 7.2 Write the token-refresher image
  - **Green:** a `Dockerfile` on `public.ecr.aws/aws-cli/aws-cli:<images.aws_cli_image_tag>`, the three scripts, and `build.ps1`. Choose a pinned 2.x tag that includes `sts get-web-identity-token` and record it in the settings file. `build.ps1` refuses to run while the tag is `null`, builds `linux/amd64`, pushes with a `<version>-<yyyymmdd>-<n>` tag, and prints the digest. The image installs no language packages; a comment in the `Dockerfile` says any future install goes through `sfw.dot.state.oh.us`.
  - **Refactor:** share the token path and intervals between scripts through one sourced file.
  - Done November 27, 2026. The tag is `2.41.1`, and the image runs as UID 65532, distroless's `nonroot` user, so a distroless gateway image matches; it's a build argument if Luke's image uses another. The scripts are installed as the commands `write-config`, `refresh`, and `healthcheck`, and share `common.sh`. `.gitattributes` keeps `*.sh` files LF in every checkout.
  - `build.ps1` also refuses any tag that isn't `2.<minor>.<patch>`, and checks the settings before it calls Docker or AWS; `images/token-refresher/build.tests.ps1` covers both refusals. The ECR password is too long for Windows Credential Manager, so `build.ps1` signs in and pushes with a temporary Docker config that has no credential store and no credential helper on PATH, and deletes it when the build ends (see `CHANGELOG.md`, November 27, 2026). It pushes one `linux/amd64` manifest with no provenance or SBOM attestations, so the digest ECS runs is the one Inspector scans. The next free `<n>` comes from `Get-NextImageTag` in `images/ImageTags.psm1` (tested by `images/ImageTags.tests.ps1`), which task 9's `prod-<yyyymmdd>-<n>` tags can reuse.
  - _Requirements: 8.8, 8.14, 13.4_

- [x] 7.3 Build and push the token-refresher image **(Operator)**
  - **Red:** `aws ecr describe-images --repository-name claude-gateway-token-refresher` lists nothing.
  - **Green:** run `build.ps1`, set the digest in `environments.dev.gateway.refresher_image_digest`, and run `config/validate.ps1`. Inspector shows a completed scan for the digest.
  - Done November 27, 2026: `2.41.1-20261127-1`, digest `sha256:edcf1004cedeabe0ddd1d030f6db029015dcde62bc4b3ea2720d1f957bb98b70`, one OCI image manifest. Inspector's coverage shows it `ACTIVE` (`SUCCESSFUL`), scanned 27 seconds after the push, with no findings.
  - _Requirements: 13.4_

- [ ] 8. Gateway image (`images/gateway`) **(8.3 blocked by G8: the pinned Claude Code version)**

- [x] 8.1 Tests for the gateway image
  - `images/gateway/image.tests.ps1` (Pester, using Docker) checks:
    - `claude --version` in the image equals `images.claude_code_version`, which is at least 2.1.295.
    - The image's user is non-root, and the binary runs with `--read-only` and a tmpfs `/tmp`.
    - `/etc/claude/rds-global-bundle.pem` exists and parses as PEM certificates.
    - No `gateway.yaml` exists anywhere in the image.
    - `build.ps1` stops when the release manifest's signature or the binary's checksum doesn't verify. The test uses a tampered checksum.
    - `build.ps1` refuses to run while `images.claude_code_version` is `null` or below 2.1.295.
  - **Red:** the tests fail with no image.
  - Written December 9, 2026, ahead of Luke's Dockerfile. `image.tests.ps1` builds the image with `build.ps1 -NoPush` and checks it with Docker; it's skipped while Docker isn't running or `images.claude_code_version` is `null`, and takes a version for a run before the pin (its header shows how). `build.tests.ps1` covers the version and verification checks with stub `docker` and `aws`, and the release from a file: URL. `Release.tests.ps1` checks the signature logic offline, on 2.1.332's real `manifest.json` and `manifest.json.sig` in `tests/fixture-release`. Each test failed first: the image tests with no image, the build tests on the empty script, and the module's on the missing module. The tampered-checksum test pairs the genuine signed manifest with a stand-in binary. A deliberate `COPY --chmod` on the RDS bundle failed the folder-mode test.
  - _Requirements: 3.2, 4.4, 8.8_

- [x] 8.2 Write the gateway image
  - **Green:** use Luke's `Dockerfile` if it meets the design's list; otherwise write one on a glibc base. `build.ps1` downloads the pinned `linux-x64` binary, verifies it against the GPG-signed `manifest.json`, downloads the RDS CA bundle fresh, builds `linux/amd64`, pushes, and prints the digest. Nothing environment-specific goes in the image, and no language packages are installed.
  - **Refactor:** share the push and tag logic with the token-refresher `build.ps1`.
  - Written December 9, 2026: the `Dockerfile` on `gcr.io/distroless/cc-debian12:nonroot`, `build.ps1`, `Release.psm1`, and Anthropic's key, `claude-code.asc` (design: Container images). Proved with a local `-NoPush` build of 2.1.332, the stable release that day, using a copy of the settings file; `config/settings.yaml` keeps `claude_code_version: null` until G8. All five image tests passed on it. The push and tag logic moved to `images/EcrPublish.psm1`, which both build scripts use; the token-refresher's tests passed unchanged. When Luke's Dockerfile arrives, compare it with the design's list.
  - _Requirements: 3.2, 4.4, 7.3, 8.14_

- [ ] 8.3 Build and push the gateway image **(Operator)**
  - **Red:** `aws ecr describe-images --repository-name claude-gateway` lists nothing.
  - **Green:** run `build.ps1`, set the digest in `environments.dev.gateway.gateway_image_digest`, and run `config/validate.ps1`. Inspector shows a completed scan.
  - **Timing:** push within 7 days before Development's apply (task 14), or build and push again then. Inspector monitors an image for 7 days after its push and 7 days after it last runs in ECS, and `promote.ps1` refuses a digest it no longer monitors (task 18).
  - _Requirements: 13.4_

- [x] 9. Promotion script (`images/promote.ps1`)

- [x] 9.1 Tests for the promotion script
  - `images/promote.tests.ps1` (Pester, with `aws` mocked) checks that the script:
    - stops when Inspector hasn't finished scanning the digest, or no longer monitors it (scan status not `ACTIVE`, for example `INACTIVE` with reason `EXPIRED`);
    - stops and lists the findings when the digest has active Critical or High findings;
    - continues when each finding is passed with `-AcceptFinding` and `CHANGELOG.md` has a matching exception with the finding ID, a reason, and an expiry date that hasn't passed;
    - stops when the exception is missing or expired;
    - on success, adds `prod-<yyyymmdd>-<n>` to the same digest with the next free `n`, and changes no other tag;
    - adds no second tag to a digest that already has a `prod-*` tag, but still checks it and still refuses it on a blocking finding.
  - **Red:** the tests fail with no script.
  - _Requirements: 8.13, 13.4_

- [x] 9.2 Write the promotion script
  - **Green:** write `promote.ps1`, and define the `CHANGELOG.md` exception line format it reads. The runbook (task 16) documents that format.
  - **Refactor:** separate the finding check from the tagging so each is tested on its own. The finding check is `images/Findings.psm1`, tested by `images/Findings.tests.ps1` with no AWS stub; the tagging is tested through the script with no findings.
  - _Requirements: 8.13_

### Phase 3: Environment module (Parallel; needs no AWS access)

- [x] 10. Gateway module (`infra/modules/gateway`) and environment roots
  - Each subtask adds a test file under `infra/modules/gateway/tests/` with a mock AWS provider and fixture inputs (one Production-like and one Development-like environment section, with Bedrock on and off). Write the test first and see it fail, write the module code, then refactor.
  - Each resource that supports tags also gets a `Name` tag (design: Tags), and its subtask's test checks it. The shared tags come from the root's `default_tags` (task 10.13).

- [x] 10.1 Inputs, settings, and refusing `null` values
  - **Red:** three tests:
    - With `oidc.client_id: null`, the plan fails on the task definition (`expect_failures`) with a message naming that setting.
    - With every GCP, IdP, model, and image digest value `null`, a plan limited to the network check's resources (`plan_options { target = [...] }` with the KMS key, log group, security groups, execution role, and ECS cluster) succeeds.
    - With valid inputs, the full plan succeeds.
  - **Green:** typed variables for the environment name, its settings section, the shared sections, and the network outputs. Their validation checks types and formats only, so a `null` passes through. Each resource that uses a setting refuses a `null` value with a `lifecycle` precondition that names the setting: the task definition for the OIDC, Vertex AI, model, and image digest values, and the task role for the Google audience. Add `database.credential_generation: 1` and `alerts.inspector_findings` (`true` for Production, `false` for Development) to the settings file, and teach `config/validate.ps1` to check them, with a case for each in `config/validate.tests.ps1`.
  - **Refactor:** keep all settings lookups in one `locals` block.
  - Done in `variables.tf`, `settings.tf` (the `locals` block), and `tests/inputs.tftest.hcl`. The targeted plan needs the network check's resources to exist, so this subtask adds each of them, the task definition, and the task role with only a name and required arguments; later subtasks fill them in. A test helper module, `tests/pending`, returns the fixture with every pending value `null`. The precondition messages can't be read by `terraform test`, so the tests check the lists of setting paths the messages print.
  - _Requirements: 10.2, 10.6, 13.6_

- [x] 10.2 KMS key
  - **Red:** a test expects `alias/claude-gateway-<env>`, automatic rotation, and a key policy with the account root as administrator, CloudWatch Logs limited by encryption context to the environment's log groups, and `cloudwatch.amazonaws.com` and `events.amazonaws.com` allowed `kms:GenerateDataKey*` and `kms:Decrypt`. With `use_customer_managed_key: false`, no key is created.
  - **Green:** `kms.tf`.
  - **Refactor:** name the log groups the policy refers to in `settings.tf`, so the policy and the resources use the same names. The policy is written with `jsonencode()`, as in the bootstrap and network stacks, not `aws_iam_policy_document`: the mock provider returns a random string for that data source's JSON, so no test could read the policy.
  - `events.rds.amazonaws.com` was added to the publishing statement later, for task 10.12's RDS event notifications, which SNS would otherwise drop.
  - _Requirements: 8.7, 8.4, 13.7_

- [x] 10.3 Security groups
  - **Red:** a test expects the three groups and only these rules: load balancer 443 in from `pl-0082be12f935f8c02` and 8080 out to the service group; service 8080 in from the load balancer group, 443 out to `0.0.0.0/0`, and 5432 out to the database group; database 5432 in from the service group and no outbound rules.
  - **Green:** `security_groups.tf`, using separate rule resources.
  - **Refactor:** none expected.
  - Done. `tests/security_groups.tftest.hcl` checks each rule's values. "Only these rules" can't be seen in a plan, so `tests/security_groups.tests.ps1` (Pester) reads the module's code: exactly the six rule resources, none with `count` or `for_each`, no `aws_security_group_rule`, no inline rules on the groups, and no prefix list ID typed into the code.
  - _Requirements: 8.1, 1.4, 4.2, 8.4, 13.7_

- [x] 10.4 Certificate
  - **Red:** a test expects an ACM certificate for exactly the environment's hostname, DNS validation, RSA 2048, a validation resource, and an `acm_validation_records` output.
  - **Green:** `acm.tf`.
  - _Requirements: 2.1, 2.7, 13.2_

- [x] 10.5 Load balancer and access logs
  - **Red:** a test expects:
    - an `internal`, `ipv4` ALB in the load balancer subnets, idle timeout 3600 s, `drop_invalid_header_fields`, and deletion protection on;
    - one HTTPS 443 listener with `ELBSecurityPolicy-TLS13-1-2-2021-06` and the environment's one certificate, and no port 80 listener;
    - an `ip` target group on HTTP 8080 with health check `GET /readyz`, matcher `200`, interval 15 s, healthy 2, unhealthy 3, and deregistration delay 30 s;
    - an access log bucket `claude-gateway-<env>-alb-logs-577881328002` with SSE-S3, public access blocked, a TLS-only policy that allows ELB log delivery, and expiry after `logs.retention_days`.
  - **Green:** `alb.tf` and `alb_logs.tf`.
  - **Refactor:** none expected.
  - Done. `tests/alb.tftest.hcl` checks the values. `tests/alb.tests.ps1` (Pester) checks what a plan can't show: no listener but `https`, the listener's certificate taken from the validation resource so it waits for ACM, the load balancer waiting for the bucket policy, and an empty lifecycle filter so the expiry covers every object.
  - _Requirements: 1.1, 1.3, 2.2, 2.3, 2.4, 3.4, 3.5, 3.6, 3.7, 9.6, 8.7, 10.5_

- [x] 10.6 Database
  - **Red:** a test expects:
    - PostgreSQL major version 18 from the settings, with the class, Multi-AZ setting, storage (gp3, 20 GiB, autoscaling to 100 GiB), backup retention, and maintenance window from the settings, a 05:00–06:00 UTC backup window, and automatic minor upgrades;
    - the data subnets, not publicly accessible, the environment's KMS key, deletion protection, a final snapshot, and `copy_tags_to_snapshot`;
    - a parameter group with `rds.force_ssl = 1` and `log_min_duration_statement = 1000`;
    - Database Insights Standard, `postgresql` and `upgrade` log exports, and Enhanced Monitoring at the settings' interval (off when it's 0);
    - master user `gateway`, database `claude_gateway`, and the password sent through `password_wo` with `credential_generation` as its version.
  - A second test expects the plan to fail when `(gateway.max_tasks × 2) × 5` connections exceed the instance class's approximate connection limit, using a lookup table of limits in the module.
  - **Green:** `rds.tf`.
  - **Refactor:** none expected.
  - Done. `rds.tf` also creates the two database log groups, before the instance so RDS doesn't create them without retention or key, and Enhanced Monitoring's role while the interval isn't 0. The ephemeral `random_password` it uses is the one task 10.7's database password secret shares. `tests/rds.tftest.hcl` checks the values. Write-only values are null in a plan, so `tests/rds.tests.ps1` (Pester) reads the code for where the password comes from, and for the log groups' order.
  - _Requirements: 4.1, 4.2, 4.3, 4.5, 4.6, 4.9, 4.10, 10.5_

- [x] 10.7 Secrets
  - **Red:** a test expects three secrets, `claude-gateway-<env>/jwt-secret`, `/oidc-client-secret`, and `/db-password`, each with the environment's KMS key and a 7-day recovery window. The JWT and database values are written with `secret_string_wo` from ephemeral `random_password` values, `secret_string` is never set, and the OIDC secret has no value.
  - **Green:** `secrets.tf`. The database password secret shares the RDS `password_wo` value and version.
  - **Refactor:** none expected.
  - Done. The three secrets are one `aws_secretsmanager_secret.this` keyed by `jwt-secret`, `oidc-client-secret`, and `db-password`, which tasks 10.8 and 10.10 refer to. The database password's value is written after the instance (`depends_on`). `tests/secrets.tftest.hcl` checks the values. Write-only values are null in a plan, so `tests/secrets.tests.ps1` (Pester) reads the code for where each value comes from, the OIDC secret's lack of one, the write order, and the absence of automatic rotation.
  - _Requirements: 7.1, 7.2, 7.3, 4.8_

- [x] 10.8 IAM roles
  - **Red:** a test expects:
    - execution role `claude-gateway-<env>-exec`: trust `ecs-tasks.amazonaws.com` with `aws:SourceAccount`; ECR pull on the two repositories, `ecr:GetAuthorizationToken` on `*`, log writes to the environment's log group only, `secretsmanager:GetSecretValue` on the environment's three secret ARNs only, and `kms:Decrypt` on its own key through Secrets Manager only;
    - task role `claude-gateway-<env>-task` with `sts:GetWebIdentityToken` under the design's audience, RS256, and 3600-second conditions;
    - with `bedrock.enabled: true`, the two Bedrock statements from the design; with `false`, no Bedrock action anywhere in the role.
  - **Green:** `iam.tf`.
  - **Refactor:** write the policies with `jsonencode()`, not `aws_iam_policy_document`, so the tests can read them (see task 10.2), and keep each statement next to a comment naming the design rule it implements.
  - Done. Each role's policies are inline: `aws_iam_role_policy.execution`, and for the task role `aws_iam_role_policy.task` (the token) and `aws_iam_role_policy.bedrock` (only while `bedrock.enabled` is `true`). `settings.tf` now builds the Google audience (`local.google_audience`, null while a value it needs is) and names the two shared repositories (`local.repositories`), which task 10.10 also uses. The network check's targeted plan in `tests/inputs.tftest.hcl` now includes the execution role's policy, and the plan's decision 2 and tasks 12, 13, and 17 say so. `tests/iam.tftest.hcl` checks the policies. A plan can't show that a role has no other policy, so `tests/iam.tests.ps1` (Pester) reads the code for every policy attached to either role.
  - _Requirements: 8.2, 8.3, 8.4, 5.14, 5.15, 13.7_

- [x] 10.9 `gateway.yaml` and Google credential templates
  - **Red:** a test renders both templates and checks the result with `yamldecode` and `jsondecode`:
    - `listen.public_url` is the environment's Public URL, `trusted_proxies` are the load balancer subnet CIDRs, and `access_control.allow_cidrs` are the state prefix list's entries;
    - `session.ttl_hours` is 1, and OIDC `scopes` include `offline_access` or the IdP's equivalent;
    - the store URL uses `sslmode=verify-full` with no `sslrootcert`, the password is `${GATEWAY_DB_PASSWORD}`, and `readiness_grace_seconds` is 300;
    - upstream `vertex-us` has `region: us`, never `global`; `bedrock-fallback` follows it with `bedrock.region` only when `bedrock.enabled` is `true`;
    - `auto_include_builtin_models` is `false`, and `models` is exactly `models.allowed`;
    - there's no `admin` block and no telemetry or OTLP block, and every secret is a `${...}` reference, not a value;
    - every managed policy carries the three `ANTHROPIC_DEFAULT_*_MODEL` values and the five `OTEL_LOG_*` variables set to `"0"`, and the `match: {}` policy sets `enforceAvailableModels: true`. A fixture managed-settings file stands in for the GCP build's until task 11;
    - the credential file has the design's audience, token URL, impersonation URL, and `credential_source.file` of `/run/gcp/token`.
  - **Green:** `templates/gateway.yaml.tftpl` and `templates/gcp-credentials.json.tftpl`, rendered with `templatefile()`.
  - **Refactor:** move the policy merging (defaults and `OTEL_LOG_*` into every policy) into one local.
  - Done. `ecs.tf` renders `local.gateway_yaml` and `local.gcp_credentials_json`, each `null` while a value it needs is, and merges the policies in `local.managed`. A policy's own `ANTHROPIC_DEFAULT_*_MODEL` value stays; the `OTEL_LOG_*` variables are always `"0"`. The variables go under the key the file uses (`code`, `cli`, or `settings`), and a file that uses more than one stops the task definition, as it would stop the gateway. `data.tf` reads the prefix list's entries. The four OIDC sign-in settings (decision 4) are new in `config/settings.yaml`, checked by `config/validate.ps1`, and `managed_settings` is a new module input, `null` until task 11; the task definition names each while it's `null`. `settings.tf` now builds the Google provider's name once, and the task role's audience from it. `tests/templates.tftest.hcl` checks the rendered files against `tests/fixture-managed-settings.yaml`.
  - _Requirements: 1.5, 2.5, 3.8, 4.4, 4.7, 5.1, 5.3, 5.9, 5.10, 5.12, 5.14, 5.15, 6.6, 6.7, 6.9, 7.4, 9.5, 9.7, 9.8, 12.4_

- [x] 10.10 ECS cluster, task definition, and service
  - **Red:** a test expects:
    - cluster `claude-gateway-<env>` with Container Insights on;
    - a task with 1024 CPU and 2048 MiB from the settings, `X86_64`, `awsvpc`, and the three ephemeral volumes;
    - images referenced as `repo@sha256:<digest>`;
    - `config-init`, `token-refresher`, and `gateway` with the design's commands, mounts, start order, and health check. With the fallback off, the refresher is essential and the gateway waits for it to be `HEALTHY`. With it on, the refresher is non-essential, has the design's restart policy, and the gateway waits only for `START`;
    - every container non-root with a read-only root filesystem; the gateway with `stopTimeout` 30, the design's environment variables, and the three secrets through `secrets`; `awslogs` to `/ecs/claude-gateway-<env>`;
    - the service on Fargate in the app subnets, no public IP, the service security group, `minimum_healthy_percent` 100, `maximum_percent` 200, circuit breaker with rollback, AZ rebalancing on, ECS Exec off, a 60-second health check grace period, propagated tags, and `desired_count` ignored after creation.
  - **Green:** `ecs.tf`.
  - **Refactor:** build the container definitions from one local per container.
  - Done. `ecs.tf` builds `local.config_init_container`, `local.token_refresher_container`, and `local.gateway_container` on shared user, filesystem, and log settings. The design gave no health check timings; the refresher's checks every 30 s with a 5 s timeout, 3 retries, and a 60 s start period. The gateway's entry point, `claude`, is named in the task definition, so it doesn't depend on the image's (task 8). `config-init` logs under the `token-refresher` prefix, its image's. The JWT and database secrets are taken from their secret versions, so no task starts before Terraform has written them. Image references are `null` while a digest is. `tests/ecs.tftest.hcl` checks the values. `tests/ecs.tests.ps1` (Pester) checks what a plan can't show: `desired_count` ignored after creation, and the service created after the listener, without which ECS refuses to register tasks with the target group. The service's `enable_ecs_managed_tags = true` (design: Tags) was added later, with its own check in `tests/ecs.tftest.hcl`.
  - _Requirements: 3.1, 3.2, 3.3, 3.9, 3.10, 3.12, 5.7, 5.16, 7.1, 8.6, 8.8, 9.1, 9.2_

- [x] 10.11 Autoscaling
  - **Red:** a test expects a scalable target between `gateway.min_tasks` and `gateway.max_tasks`, target tracking on average CPU 60% and memory 70%, a 300 s scale-in cooldown, and a 60 s scale-out cooldown.
  - **Green:** `autoscaling.tf`.
  - Done. `aws_appautoscaling_target.this` scales the service's desired count, and `aws_appautoscaling_policy.this`, keyed `cpu` and `memory`, holds the two target tracking policies. `tests/autoscaling.tftest.hcl` checks the values. The cluster and the service have the same name, so a plan can't show which one the target's `resource_id` is built from. `tests/autoscaling.tests.ps1` (Pester) reads the code for references to both, which make the target wait for the service.
  - _Requirements: 3.3, 3.11_

- [x] 10.12 Alarms, notifications, and dashboard
  - **Red:** a test expects:
    - the log group with `logs.retention_days` and the environment's key;
    - the critical and warning SNS topics with that key and one email subscription per address in `alerts`;
    - every alarm in the design's Observability table, with thresholds from the environment's task counts and instance class. The "Bedrock fallback used" alarm exists only when the fallback is on, treats missing data as not breaching, and notifies on OK as well. Its log pattern is a placeholder until task 15.3;
    - the RDS event subscription (failure to critical, the rest to warning), the ECS `SERVICE_DEPLOYMENT_FAILED` rule to critical, and the ACM rule to warning;
    - the Inspector Critical and High findings rule for `claude-gateway*` to warning, only when `alerts.inspector_findings` is `true`;
    - the `claude-gateway-<env>` dashboard.
  - **Green:** `monitoring.tf` and `dashboard.tf`.
  - **Refactor:** drive the alarms from one map of definitions.
  - Done, in four parts. `local.alarms` in `monitoring.tf` holds every alarm's definition and drives `aws_cloudwatch_metric_alarm.this` and, for the definitions with a pattern, `aws_cloudwatch_log_metric_filter.this`. `local.event_rules` drives `aws_cloudwatch_event_rule.this` and its targets, and `aws_db_event_subscription.this` holds the two RDS subscriptions. `dashboard.tf` uses the alarms' dimension locals. Three things the design hadn't settled were decided on December 1, 2026, and the design now records them:
    - SNS drops messages to a topic encrypted with a customer-managed key from any AWS service the key policy doesn't name, so `kms.tf` (task 10.2) now names RDS's `events.rds.amazonaws.com` too.
    - Each topic has a policy that lets only this environment's alarms, rules, and database publish, because SNS's default lets no AWS service publish.
    - The design's alarm table didn't say how its windows and missing data are read; "How the alarms read the table" under Observability now does. The token refresh filter covers the whole log group, because a metric filter can't be limited to a log stream.
  - `tests/monitoring.tftest.hcl` checks the log group, topics, subscriptions, alarms, metric filters, and event notifications, and `tests/dashboard.tftest.hcl` the dashboard. Whether AWS accepts the topics' encryption and policies shows only in AWS. Task 15.3 confirms alarm notifications arrive, task 15.2 an EventBridge rule's and Development's RDS events, and task 19.2 Production's RDS events.
  - Added December 9, 2026: one "No healthy task in a zone" warning alarm per load balancer zone, where `gateway.min_tasks` is 2 or more (Requirement 9.13), on `HealthyHostCount` with the `AvailabilityZone` dimension, below 1 for 15 one-minute periods, with missing data breaching. The zone names come from a `data.aws_subnet.alb` lookup of the load balancer subnets. It followed the finding that ELB removes a zone's node about 2 hours after the zone's last target is gone. Development's placeholder target on December 8 showed the metric counts targets by their own zone: its `UnHealthyHostCount` appeared only under us-east-2b, not under the us-east-2a node, although cross-zone load balancing is on. The alarms test was changed first and failed, and `development_alarms` failed when the alarm was deliberately left on in Development.
  - _Requirements: 9.1, 9.3, 9.4, 9.11, 9.13, 2.6, 5.7, 8.12_

- [x] 10.13 Environment roots (`infra/envs/dev`, `infra/envs/prod`)
  - **Red:** `infra/envs/roots.tests.ps1` (Pester) compares the two roots and fails if they differ in anything but the environment name and the state key. A `terraform test` in each root, with the network remote state overridden, expects default tags `project.tags` plus `Environment` and `TerraformStack = envs/<env>`, and expects the module to receive only that environment's section.
  - **Green:** `backend.tf` (keys `claude-gateway/dev.tfstate` and `claude-gateway/prod.tfstate`), `providers.tf`, and `main.tf`, which decodes the settings once and calls the module by relative path. It passes `config/managed-settings.yaml`, decoded, as `managed_settings`, or `null` while the file doesn't exist (task 11).
  - **Refactor:** none expected.
  - Done. The module now has the outputs the design lists, `alb_dns_name`, `task_role_arn`, and `oidc_secret_arn` as well as `acm_validation_records`, which no other task added and tasks 13, 14, and 17 need; each root's `outputs.tf` passes them on. `tests/root.tftest.hcl` is the same file in both roots: it takes the environment from the folder's name, so a root that names the other environment fails. It replaces the gateway module with fixed outputs (`override_module`) as well as the network state, because `config/settings.yaml` still has values that stop the module's plan. The comparison in `roots.tests.ps1` covers every file in each root, its tests and provider lock file included. Its per-root checks cover what a plan can't show: the backend, the provider block, every module input, the settings decoded once, the managed settings' `fileexists` guard, and the network state's key matching the network stack's backend.
  - _Requirements: 10.2, 13.1, 8.9_

- [ ] 11. Managed settings from the GCP build **(Blocked by G4 and G8)**
  - Copy the GCP build's `managed` policies into `config/managed-settings.yaml`. Keep the group rules unchanged. Replace each Claude model older than 4.7 with the newest enabled model of the same family, and add a `match: {}` catch-all if there's none, holding only the default models, `enforceAvailableModels: true`, and the content-logging settings.
  - **Red:** extend `config/validate.ps1` and its tests to read this file. It fails when any `availableModels`, `model`, or `ANTHROPIC_DEFAULT_*_MODEL` value is older than 4.7, when the catch-all is missing, or when an added catch-all sets other keys. Run it on the file as copied from the GCP build and see the failures it expects.
  - Written ahead of the file on December 8, 2026, in `config/validate/main.tf`, with sample files in `config/validate.tests.ps1` in the gateway's documented format. Besides the three failures above, it fails a catch-all that isn't the last policy, or isn't the only one, because the gateway uses the first policy a developer matches, and a catch-all without `enforceAvailableModels: true`. The aliases `opus`, `sonnet`, `haiku`, and `fable` pass, because each resolves to a default model that's checked itself; any other ID that isn't in Claude's ID form fails. To tell an added catch-all from the GCP build's own, the GCP build's managed block is kept, copied unchanged, as `config/managed-settings.gcp-build.yaml`, and `managed-settings.yaml` fails without it. The added catch-all may set only `enforceAvailableModels` and, in `env`, the `ANTHROPIC_DEFAULT_*_MODEL` and `OTEL_LOG_*` values; the module sets those env values in every policy anyway. Each of its nine checks failed first, and two deliberate mistakes were each caught: counting the GCP build's own catch-all as added, and allowing any `env` key. Until the file exists, `validate.ps1` lists it as pending and passes. Its failures now come from Terraform's JSON output, because the text output wrapped long messages and the script kept only the first line.
  - When the file arrives: copy the GCP build's `managed` block, unchanged, into `config/managed-settings.gcp-build.yaml` and into `config/managed-settings.yaml`. The Red check is `validate.ps1` failing on the second copy with the failures it expects.
  - **Green:** make the replacements and add the catch-all; the check and the module tests from task 10.9, now run against the real file, pass.
  - **Refactor:** none expected.
  - _Requirements: 5.8, 5.10, 5.11, 5.12, 5.13, 6.5_

### Phase 4: Development

- [ ] 12. Network check, verification step 1 **(Blocked by N3)**
  - `verify/network-check.ps1` first checks that the attachment is associated with a Transit Gateway route table, and stops without changing anything if it isn't. It then applies Development's KMS key, log group, security groups, the tasks' HTTPS egress rule (`service_https_out`), execution role and its policy, and ECS cluster with `-target`. The egress rule is needed because Terraform removes a new group's default egress rule, so the group alone would let the task reach nothing. It doesn't target the task role, which needs GCP values (see "Decisions this plan makes", item 2).
  - It runs one one-off Fargate task in each app subnet, so both AZs, with Development's token-refresher image and no task role. Each task runs `verify/network-check.sh`, which reaches every host in the design's Egress table over HTTPS (any HTTP status counts), resolves `sfw.dot.state.oh.us` to private addresses only, and records its public egress IP from `https://checkip.amazonaws.com`. It also listens on 443 as user 65532: the task definition lowers `net.ipv4.ip_unprivileged_port_start` to 443, so the container doesn't need root.
  - For inbound, a temporary security group admits TCP 443 from the state prefix list, and the workstation connects to each task on 443 and checks the banner, so a firewall answering in the task's place doesn't pass. DOT Netops may open only the load balancer subnets, so the workstation also connects on 443 to each of the project's load balancer nodes, found from the VPC's network interfaces. A load balancer subnet with no node fails, because nothing there can be tested.
  - Even when a step fails or the run is stopped with Ctrl+C, the script stops the tasks and deletes the temporary group and task definition. It then waits up to 25 minutes for the flow logs. Each task's own network interface must show TCP 443 in from the workstation, out to the internet, and replies back. A Transit Gateway interface logs its own address in place of the far end, so only the task's interface shows where its traffic went. Only public addresses count as the internet; DOT Netops' private addresses outside the VPC don't. The tasks get up to 10 minutes to start (`-TaskStartMinutes`), because ECS keeps retrying an image pull that times out. Each result names the N3 item it proves.
  - `verify/NetworkCheck.tests.ps1` tests the logic that needs no AWS call. Among other things, it checks that the target list matches the one `infra/modules/gateway/tests/inputs.tftest.hcl` plans with every pending setting null, and that the URLs match the design's Egress table. `verify/network-check-task.tests.ps1` runs `network-check.sh` in the image on a read-only root filesystem, with a stand-in web server (it needs Docker). `verify/network-check.tests.ps1` runs the script against stubbed `aws` and `terraform`.
  - **Red:** run it before Netops confirms routing; it fails when the tasks can't pull their image.
  - Written December 1, 2026. The Red check was seen the same day, after the targeted apply of Development's 12 resources. The attachment is associated with `tgw-rtb-034b936460031dc3e` (N3 item 1). Neither task started: each stayed PENDING for 6 minutes, pulling its image. Their own interfaces show HTTPS to `10.231.197.109` and `10.231.197.225` in a Netops VPC, with replies, but no reply from public addresses such as `3.16.115.162`, the account's ECR registry (N3 item 3). Nothing from the workstation's probes of `10.231.230.190` and `10.231.231.190` reached the VPC (N3 item 4). The temporary group and task definition were deleted. The run showed that the tasks needed longer than 5 minutes to fail, and that the Transit Gateway interfaces log their own address for the far end, so the script was changed to wait 10 minutes and read each task's own interface. A second run, on December 3, 2026 after both load balancers were created early, found the same internet failure: both tasks timed out pulling their image from `3.16.115.162`, and their interfaces show no reply from any public address, while Netops' private addresses `10.231.196.89`, `10.231.196.124`, and `10.231.197.109` answered. It showed two more faults in the script, now fixed: it counted those private replies as replies from the internet, and its probes of unused load balancer subnet addresses could never pass, because flow logs record nothing for an address no interface has. The probes now connect to the load balancer nodes instead. A third run, on December 8, 2026, found item 3 unchanged: both tasks timed out pulling their image from `3.16.115.162` and `3.17.19.141`, and their interfaces show HTTPS out to the internet with no reply in 25 minutes. Both us-east-2a load balancer nodes answered. The us-east-2b load balancer subnet had no node to test, because ELB had removed Development's about 2 hours after the placeholder target that created it was deregistered (requirements, Confirmed environment, Load balancers). The targeted apply changed nothing, and the temporary group and task definition were deleted.
  - **Green:** after Netops confirms, it passes. Record the egress IP in the requirements' confirmed environment, for G2 if VPC Service Controls turn up.
  - _Requirements: 11.8, 5.2, 6.3, 1.1_

- [ ] 13. Development federation spike, verification step 3 **(Blocked by G1, G2, G3, and N3)**
  - `verify/federation-spike.ps1 -Environment dev` adds `claude-gateway-dev-task` and its token policy to the resources task 12 applied, with `-target`, then runs the token-refresher image as a one-off task with that role. It gets a token, exchanges it at Google STS, impersonates Development's service account, and calls Vertex AI `count-tokens:rawPredict` on the `us` endpoint. The script also asks for a token with Production's audience and expects `AccessDenied`. Running `claude gateway` itself with the credential file against `region: us` moved to Development's first deployment (task 14) on December 9, 2026, because it needs the pushed gateway image and a database to boot.
  - Written December 9, 2026, ahead of G1–G3 and N3: `verify/federation-spike.ps1`, `verify/FederationSpike.psm1`, and `verify/federation-spike.sh`, which runs in the task. The script stops before any AWS call while a value it needs is null, and `-Model` stands in for `models.default_sonnet` (G4). The task uses Development's token-refresher image in both environments, runs as user 65532 on a read-only root filesystem, and prints the AWS token's `aud` and `sub` claims, which the GCP team's provider matches, but never a token. Each step's result names the requirement it proves. It reuses the network check's task definition builder, which gained `-ContainerName`, `-TaskRoleArn`, and `-ListenPort`, with defaults that keep the network check's unchanged. `verify/FederationSpike.tests.ps1` (7), `verify/federation-spike.tests.ps1` (8, stub `aws` and `terraform`), and `verify/federation-spike-task.tests.ps1` (6, Docker, with stand-ins for Google and AWS STS) each failed first, and five deliberate mistakes were each caught. Run against today's settings, both environments stop at the null values.
  - **Red:** run it before the GCP team creates the provider; the exchange fails.
  - **Green:** after G1–G3 are answered and set up, every call succeeds and the Production-audience request is refused.
  - _Requirements: 5.3, 5.5, 8.3, 5.1_

- [ ] 14. Deploy Development **(Blocked by G4, G8, and G9; needs tasks 8.3, 11, and 13)**
  - **Decided December 8, 2026: the risk is accepted** (design, Risks). Netskope re-signs AWS's API endpoints (requirements, Confirmed environment, TLS inspection), so the JWT keys and database password this apply sends from the workstation, and the OIDC client secret typed afterward, pass through it readable. The same path already carries the operator's IAM Identity Center sign-in and `AdministratorAccess` credentials, which can read every secret in the account, so an exception for Secrets Manager and RDS alone wouldn't help. If Netskope is found to keep request contents, ask for a do-not-decrypt exception for AWS's endpoints, then rotate all three secrets with the runbook's procedures. Raised December 7, 2026; no secret value had been sent when it was decided.
  - **Operator, before the apply:** invoke each model in `models.allowed` once on Bedrock from the workstation, so any Marketplace subscription completes. Done ahead of the list on December 8, 2026, for every Claude 4.7+ model Bedrock allows: Opus 4.7, 4.8, 5, and 5.5, Sonnet 5 and 5.5, and Haiku 5.5 each answered one request on its `us.anthropic.*` profile. Anthropic's use case form was already on file, and none needed a Marketplace agreement. An organization service control policy denies Fable 5, 5.1, and 5.2 (requirements, Confirmed environment, Amazon Bedrock in this account). Once `models.allowed` is known, invoke any model in it that isn't one of these seven. A model the organization blocks on Bedrock, such as Fable or, since December 9, Haiku 5.5, is U4, which must be closed before go-live (task 20).
    - The check is now `verify/bedrock-models.ps1 -Environment dev`, written December 9, 2026. It checks that invocation logging is off, finds each model's `us.anthropic.*` profile, and sends it "Reply with the single word OK." with at most 64 output tokens; `-Model` stands in for `models.allowed` while it's null. Its tests are `verify/BedrockModels.tests.ps1` (17) and `verify/bedrock-models.tests.ps1` (8, with a stub `aws`). Run that day on the seven models, six answered. Opus 5 first spent all 10 output tokens on reasoning and answered no text, so the limit is 64, and a served request passes even with no text. Haiku 5.5, which answered on December 8, was refused twice, 10 minutes apart, with "Model access is denied due to Not authorized to perform action due to private marketplace eligibility", and its Bedrock agreement now shows `NOT_AVAILABLE`, while Opus 5.5's shows `AVAILABLE`. Run on Fable 5, the check named the service control policy and U4.
  - **Operator, before the apply:** rebuild the token-refresher image with `images/token-refresher/build.ps1`, set the new digest in `environments.dev.gateway.refresher_image_digest`, and run `config/validate.ps1`. Production gets only a digest `promote.ps1` accepts (task 18), and it refuses one Inspector no longer monitors, so Development must verify a digest Inspector still monitors; once Development runs it, it stays monitored. The digest pushed November 27, 2026 is past that: on December 9, 2026 its Inspector coverage showed `INACTIVE` (`SCAN_ELIGIBILITY_EXPIRED`), because it hadn't run in ECS for 7 days, and `promote.ps1 -WhatIf` refused it. Rebuild the gateway image too if it was pushed (task 8.3) more than 7 days before the apply.
  - `docs/handoff-dns.md` was written December 3, 2026, with the four records, which copy of `dot.state.oh.us` each goes in (the public one on NS11 and NS12 for the validation records, the internal one on DOTADS06 for the hostnames), step-by-step DNS Manager and PowerShell instructions, and the checks. Each certificate can be requested early with `-target=module.gateway.aws_acm_certificate.this`, so its validation record is published before the full apply. Both certificates were requested that day. Records 1 and 2 were published on NS11 and NS12, and both certificates were issued at 10:24 AM. Both load balancers were then created early, with a targeted apply of the load balancer, its listener, its security group rule, and its access log bucket (the document lists the targets, and `infra/modules/gateway/tests/inputs.tftest.hcl` plans them with every pending setting null). So each certificate is attached and renews on its own, and records 3 and 4 are in the document for DOTADS06. The full apply adds the rest; it must show no change to these resources.
  - **Red:** `verify/verify-env.ps1 -Environment dev` fails. It runs verification steps 4–6: the hostname resolves only to RFC 1918 addresses with no AAAA record, discovery returns `issuer` equal to the Public URL with a trusted certificate, and `POST /oauth/device_authorization` returns a `user_code`. It also checks that Bedrock model invocation logging is off in us-east-2.
  - Written December 3, 2026, with `verify/VerifyEnv.psm1` for its logic and `verify/Verify.psm1` for what it shares with the network check. Beyond steps 4–6 and the Bedrock check, it checks three more things. The hostname must be a CNAME to the environment's own load balancer (Requirement 1.6). The certificate must be issued by Amazon, so one Netskope re-signed fails, and the script prints its SHA-256 fingerprint in the form Claude Code's `/login` prompt shows. The tasks and database must match the settings: at least `gateway.min_tasks` healthy tasks behind the load balancer, in every Availability Zone when the minimum is two or more, and the database Multi-AZ when `database.multi_az` says so. When the minimum is two or more, every address the hostname resolves to must also answer with a certificate Windows trusts for the hostname, with one in each Availability Zone's load balancer subnet (Requirement 1.7, added December 8, 2026). Its HTTPS requests use no proxy and follow no redirect, as Claude Code does. The Red check was seen the same day. DNS, the CNAME, the certificate, and Bedrock logging passed. Discovery and device sign-in got the load balancer's `503`, and the task and database checks failed, with nothing deployed yet (6 of 10 checks passed).
  - **Green:** apply `infra/envs/dev`. Publish the ACM validation CNAME in public DNS so the apply completes, and the state DNS CNAME to `alb_dns_name`. Set the OIDC client secret as `docs/runbook.md` does under OIDC client secret, typed at a hidden prompt and never saved to a file, then force a new deployment (`aws ecs update-service --force-new-deployment`): until the secret has a value no task can start, and the circuit breaker may have stopped the first deployment. Confirm both SNS subscriptions. `verify-env.ps1` passes, which also shows the gateway ran its migrations as the `gateway` user. This first deployment is also the check task 13 left to it: `claude gateway` starts with the file-sourced `external_account` credential through `auth: {}` against `region: us`, and the first model request (task 15.1) reaches Vertex AI. If the gateway rejects `us`, set the upstream's `base_url` to `https://aiplatform.us.rep.googleapis.com` and record the change in the design.
  - _Requirements: 1.2, 1.6, 2.7, 4.5, 6.3, 9.4, 9.12, 10.4, 11.1, 11.2, 11.3, 13.2_

- [ ] 15. Verify Development, steps 7–10

- [ ] 15.1 Sign-in, models, and content checks
  - **Red:** `verify/find-marker.ps1 -Environment dev -Marker <value>` searches the environment's ECS, RDS, and flow log groups and that day's ALB access logs. Run it with a marker that does appear in a log, to prove it finds one.
  - Written December 4, 2026, with `verify/FindMarker.psm1` for its logic. It also searches every other log group whose name contains `claude-gateway-<env>`, such as Container Insights', and fails an expected group that doesn't exist, because the marker can't be shown absent from it; until task 14, that's both RDS groups. It searches the access logs delivered since `-Since` (24 hours earlier by default), not only that day's. The load balancer delivers each node's log every 5 minutes, so the script first sends a control request, with its own marker in the path, to each load balancer node's address, and waits up to 15 minutes until every node's log has it; the wait also gives CloudWatch Logs time to take in the prompt's events. A match is reported by where it is (the log group, stream, and time, or the access log file and line), never by its text. The Red check was seen December 7, 2026, with two values known to be in Development's logs. A request with a new marker in its path, sent just before the search, was found in one access log file once the control request showed the logs had caught up, about 2 minutes later. The admin workstation's translated address, `10.226.90.193`, searched from December 3, was found in 3 access log files and in 42 flow log events on the load balancer's 2 interfaces. Both runs passed the ECS group and failed the two RDS groups, which don't exist yet. The first runs showed two faults, now fixed: the access log downloads failed, because the AWS CLI on Windows can't write a path longer than 259 characters, and `aws s3` commands' default transfer client doesn't trust Netskope's re-signed certificate.
  - **Green:** a tester runs `/login`, gets a model response, and runs the model checks from step 7: the first request in a new session and the session title succeed, `/model` lists only `models.allowed`, each default model answers, `claude-haiku-4-5` returns `400`, and `GET /managed/settings` carries the catch-all keys. The tester sends a prompt with a new random marker, and `find-marker.ps1` finds nothing.
  - _Requirements: 6.4, 11.4, 11.9, 9.7, 9.10_

- [ ] 15.2 Long stream, access control, rollback, and notifications
  - A prompt with more than 60 s between output tokens completes (step 8). A request from outside the state prefix list is refused (step 9; task 19.1 adds the cross-environment database check once Production exists). A deliberately bad configuration rolls back on its own, and the good revision is redeployed (step 10).
  - The rollback also sends the critical topic's failed-deployment email. That shows an EventBridge rule can publish to the encrypted topic, which the plan tests can't; the certificate and Inspector rules publish the same way.
  - Then show that RDS can publish too: stop the Development database (`aws rds stop-db-instance`), wait until it's stopped, and start it again. The warning topic's emails for RDS-EVENT-0087 ("DB instance stopped") and RDS-EVENT-0088 ("DB instance started") arrive. A reboot doesn't show it, because a reboot's events are in the `availability` category, which isn't subscribed. Tasks can't reach the database while it's stopped, so do this right after the rollback test, while Development is already disrupted. A stop longer than the gateway's 300-second readiness grace also fires the "No healthy targets" alarm, which is expected.
  - _Requirements: 3.6, 11.5, 1.4, 3.10, 9.4_

- [ ] 15.3 Bedrock fallback and token failure
  - **Red:** the "Bedrock fallback used" alarm still has its placeholder pattern, so it can't fire.
  - **Green:** deploy a test revision whose `vertex-us` names a GCP project the service account can't use. Requests still succeed, and the gateway log names `bedrock-fallback`. Copy that log line's pattern into the module, apply, and confirm the warning arrives, then arrives again as OK after the normal revision is redeployed. Confirm the normal deployment raised no fallback alarm. Then attach a temporary policy denying `sts:GetWebIdentityToken` to `claude-gateway-dev-task`. The critical "Token refresh failing" alarm fires, tasks stay healthy, and requests move to Bedrock once the Google token expires. Remove the policy, and the refresher recovers.
  - _Requirements: 11.10, 9.11, 5.7, 5.16_

### Phase 5: Operator and developer documents

- [ ] 16. Developer setup and runbook
  - `docs/developer-setup.md`: minimum Claude Code version, the managed settings file with `forceLoginGatewayUrl` for Production, the testers' own managed settings file with the Development URL, each environment's SHA-256 certificate fingerprint, `NO_PROXY` guidance, and the Netskope note.
  - `docs/runbook.md`:
    - releases, with the Development-first order, plan review, `promote.ps1`, its exception line format, and the Bedrock logging check at each release;
    - Production change control: `AdministratorAccess` from the workstation, after plan review and Development verification, with CloudTrail as the record;
    - gateway upgrades;
    - rotating the JWT secret (add the new key as `previous`, swap the two, wait `session.ttl_hours`, replace the old key, with a new deployment after each change), the OIDC client secret, and the database password (increment `credential_generation`, apply, force a new deployment);
    - certificate renewal and republishing the fingerprint;
    - scaling;
    - database replacement from a backup or with a new empty instance;
    - full environment rebuild and teardown, including the explicit override needed to delete the RDS instance and load balancer;
    - recovery: the 1-hour target, no data-loss target, us-east-2 only;
    - spend limits: none today, and turning them on means revisiting the recovery plan;
    - telemetry: none today, and any destination added later gets metadata only.
  - **Red:** `docs/docs.tests.ps1` (Pester) fails until both documents have a section for each item above.
  - **Green:** write the documents. Run the database password rotation once in Development and record the result.
  - Written December 3, 2026, except the rotation run, which waits for Development's full apply (task 14), and is marked "not run yet" in the runbook's Record of runs. The Red check failed first, on 29 of 39 tests. Besides the sections, `docs/docs.tests.ps1` checks that both managed settings files hold exactly the three keys with the right URL, that each fingerprint is one lowercase SHA-256 value with its first 16 characters shown, that the example exception line is one `images/Findings.psm1` reads, and that every module resource address, secret name, repository path, settings name, and Public URL the documents name exists. Ten deliberate mistakes were each caught. The fingerprints were read again from both load balancers the same day and matched those recorded earlier.
  - Two design changes came from writing them. Rotating the JWT secret without signing anyone out needs `session.jwt_secret` to be a list, so the secret now holds JSON with `current` and `previous` keys, which the task definition injects separately and `gateway.yaml` lists in that order. Its three tests failed first. And testers get their own managed settings file with the Development URL, because Claude Code ignores a gateway URL in user settings on a machine with managed settings.
  - _Requirements: 11.6, 7.5, 4.8, 8.5, 8.10, 13.5, 9.9, 12.4, 15.1, 15.2, 15.3, 15.4_

### Phase 6: Production

- [ ] 17. Production federation spike **(Blocked by G1, G2, G3, and G8)**
  - **Red:** `verify/federation-spike.ps1 -Environment prod`, after a targeted apply of Production's KMS key, log group, security groups, execution role and its policy, ECS cluster, and task role and its token policy, fails before the GCP team creates Production's provider. The script is task 13's; it runs on Development's token-refresher image, because Production's digest is set only at promotion (task 18).
  - **Green:** after they do, it passes, and a token with Development's audience is refused for `claude-gateway-prod-task`.
  - _Requirements: 5.5, 5.3_

- [ ] 18. Promote and deploy Production **(Operator)**
  - Run `promote.ps1` on the digests that passed in Development, set them in `environments.prod.gateway`, and copy the settings changes Development verified into Production's section. Run `config/validate.ps1`. Run `verify/bedrock-models.ps1 -Environment prod`, as in task 14.
  - **Red:** `verify/verify-env.ps1 -Environment prod` fails.
  - Written with task 14. In Production it also checks that the healthy tasks are in both Availability Zones, that the database is Multi-AZ, and that the load balancer answers HTTPS in both Availability Zones (Requirement 1.7). The Red check was seen December 3, 2026: 6 of 11 checks passed, the same ones as in Development. The load balancer check was added December 8, 2026, and its Red check was seen the same day: the hostname resolved only to the us-east-2a node, so it failed with "none in use2-az2" (6 of 12 checks passed).
  - **Green:** review the `terraform plan`, which must show no change outside `infra/envs/prod`, and apply. Production's load balancer and record 4 already exist (task 14). Set the OIDC client secret and force a new deployment, as in task 14, and confirm the SNS subscriptions. `verify-env.ps1` passes, with two healthy tasks in different AZs, a Multi-AZ database, and a load balancer node answering in each AZ. ELB is expected to add the us-east-2b node once a task registers there, as it did for Development on December 8, 2026 (requirements, Confirmed environment, Load balancers). If the node doesn't appear, open an AWS Support case.
  - _Requirements: 6.1, 8.10, 13.4, 13.5, 3.3, 4.1, 1.7, 11.1, 11.2, 11.3_

- [ ] 19. Verify Production

- [ ] 19.1 Smoke, content, and isolation checks
  - Run verification steps 4–9 against Production, including `find-marker.ps1` with a new marker and the cross-environment database check in both directions, `verify/database-isolation.ps1`.
  - `verify/database-isolation.ps1` was written December 9, 2026. It stops before any AWS call while either environment's refresher digest is null, and before running anything while either database doesn't exist. In each environment it runs one one-off task in the first app subnet, with that environment's service security group, execution role, and refresher image, and no task role, as the gateway's tasks run. The task runs `verify/database-isolation.sh`, which opens a TCP connection to its own database as the control, then expects no answer from the other environment's within 10 seconds. A connection or a refusal fails, because a security group drops what it doesn't allow, so either one means packets reached the other database. It sends nothing on a connection, so no database sees a login. The one-off task code it shares with the federation spike is `verify/OneOffTask.psm1`; the spike's tests passed unchanged. Its tests are `verify/database-isolation.tests.ps1` (6, with a stub `aws`) and `verify/database-isolation-task.tests.ps1` (6, Docker, on an internal network with a stand-in database). Each failed first, and two deliberate mistakes were each caught: a refusal counted as isolated, and the task aimed at its own database twice.
  - _Requirements: 11.4, 11.5, 11.9, 9.10, 8.4, 13.7_

- [ ] 19.2 Resilience tests
  - Stop one task while a developer streams on the other, force an RDS failover while a signed-in developer sends requests, and scale from 2 to 4 tasks and back (step 11). Record the results in the runbook.
  - The forced failover also sends Production's warning topic its RDS `failover` emails. Confirm they arrive, which shows Production's database can publish to its encrypted topic, as task 15.2 showed for Development's.
  - _Requirements: 11.7, 9.4_

- [ ] 19.3 Restore drill
  - Time both database replacements against the 1-hour target (step 12): Production's latest backup restored to a separate instance inside Production's boundary and booted with a one-off Production task off the load balancer, and Development's database replaced with a new empty one through `terraform apply -replace`. Record the times and exact steps in the runbook.
  - _Requirements: 15.1, 15.5_

- [ ] 20. Go-live checklist
  - Record in the requirements who Production's sign-in configuration allows, from Luke's configuration and the IdP owners' answer (G8).
  - Confirm the IdP issues refresh tokens. If it doesn't, revisit the 1-hour session length with the project owner before go-live.
  - Confirm Bedrock model invocation logging is still off, both SNS subscriptions are confirmed, and `docs/developer-setup.md` has Production's fingerprint. Update the README status table.
  - Confirm every model in Production's `models.allowed` answers one request on its `us.anthropic.*` profile from the workstation while the fallback is on: `verify/bedrock-models.ps1 -Environment prod` passes. If a model is refused by the organization's service control policy or Private Marketplace, U4 is still open: go-live waits until the organization's administrators unblock it (Requirement 5.14).
  - _Requirements: 6.8, 6.9, 9.12, 11.6, 5.14_

- [ ] 21. Review after two weeks of Production use
  - Compare task CPU and memory in Container Insights with the 1 vCPU and 2 GB size, and check whether the upstream-request-limit alarm fired before the scaling targets did. Compare the AWS bill with the design's cost estimate and its next-size-up table. Update the design and add a `CHANGELOG.md` entry for any change.
  - _Requirements: 3.9, 3.11, 12.1, 12.3_
