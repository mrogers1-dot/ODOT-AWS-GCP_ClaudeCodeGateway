# Changelog

This file records every notable change to this project, newest first. It's based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), with an extra **Decided** section for project decisions.

The project has no releases yet, so entries are grouped by date. Dates before November 23, 2026 come from file history. Work between November 9 and November 16 can't be dated more precisely, so it's grouped under November 16.

## 2026-11-24

### Infrastructure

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
