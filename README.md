# Claude Code Gateway on AWS (ODOT)

ODOT built a Claude Code gateway in Google Cloud, but OIT has no private network connection to Google Cloud yet. Claude Code only connects to a gateway whose address is private, so the gateway can't be opened to developers from there.

This project hosts the gateway in the ODOT AWS account **DOT-Web-Internal**, which reaches the state network through the DOT Netops Transit Gateway. The gateway is Anthropic's [Claude apps gateway](https://code.claude.com/docs/en/claude-apps-gateway). It keeps sending model requests to Claude on Google Cloud Vertex AI, over outbound HTTPS.

## Status

| Phase | Status |
| - | - |
| Requirements | Drafted and reviewed (November 23, 2026). The confirmed environment facts are updated as the build confirms them, most recently December 3, 2026. Open questions remain with the GCP team (G1–G4, G8, G9) and DOT Netops (N3) |
| Design | Drafted (November 23, 2026), and updated as the build settles details |
| Implementation tasks | Drafted (November 23, 2026): 21 tasks in [tasks.md](.kiro/specs/claude-gateway-aws/tasks.md), each written red/green/refactor, covering every acceptance criterion |
| Build | In progress. Done: tasks 1, 4, 5, 7, 9, and 10 (the repository and tests, the bootstrap and network stacks, the token-refresher image, the promotion script, and the gateway module with both environment roots), and tasks 8.1 and 8.2 (the gateway image and its build, written December 9, 2026 ahead of the GCP build's Dockerfile, and proved with a local build of Claude Code 2.1.332; pushing it, task 8.3, waits for the pinned version, G8). Partly done: task 2 (the GCP handoff was sent and its answers are awaited; the IdP handoff is written and goes out once the GCP team names the IdP administrators, G9), task 6 (DOT Netops request N3, see [Open items](#open-items)), task 12 (the network check is written and was run on December 1 and 3, 2026; it passes once N3 is finished), and task 14's DNS work (all four records exist, and both certificates and load balancers were created early) and its environment check (`verify/verify-env.ps1`, written and run against both environments on December 3, 2026; it passes once each is deployed), and task 16 (the developer setup guide and the runbook, written December 3, 2026; the one-time database password rotation in Development waits for Development's deployment), and task 15.1's marker search (`verify/find-marker.ps1`, written December 4 and run against Development on December 7, 2026, when it found markers that were in the logs; it passes once Development is deployed and a tester's prompt is in none of them), and task 11's managed-settings check (in `config/validate.ps1`, written December 8, 2026 ahead of the GCP build's file, which it checks once copied in), and the federation spike for tasks 13 and 17 (`verify/federation-spike.ps1`, written December 9, 2026; it runs once DOT Netops' routing works and the GCP team has set up the provider). Everything else waits for the GCP and IdP answers. See [What exists in AWS](#what-exists-in-aws) |
| Production go-live | Not scheduled |

Last updated December 9, 2026. Every change is recorded in [CHANGELOG.md](CHANGELOG.md).

### What exists in AWS

| Stack | Resources | Applied |
| - | - | - |
| `infra/bootstrap` | The state bucket `claude-gateway-tfstate-577881328002`, the ECR repositories `claude-gateway` (empty until task 8) and `claude-gateway-token-refresher`, Inspector scanning of both, and the outbound identity federation setting | November 24, 2026 |
| `infra/network` | The VPC `claude-gateway` (`vpc-0ddd1300bbf50e43d`), its 8 subnets and 4 route tables, the Transit Gateway attachment `tgw-attach-0f0dfd97dca1a604f`, the S3 gateway endpoint, the Resolver rule and Route 53 Profile associations, and flow logs | November 24, 2026 |
| `infra/envs/dev`, in part | The network check's resources: the KMS key, log group, 3 security groups, the tasks' HTTPS egress rule, the execution role and its policy, the ECS cluster, and 3 secrets, still empty. The certificate, and the load balancer `claude-gateway-dev-alb` with its HTTPS listener, target group, security group rule, and access log bucket | December 1 and 3, 2026 |
| `infra/envs/prod`, in part | The certificate, and the load balancer `claude-gateway-prod-alb` with its HTTPS listener, target group, security group and its rule, and access log bucket | December 3, 2026 |
| Images | `claude-gateway-token-refresher:2.41.1-20261127-1`, with no Inspector findings. Inspector stopped monitoring it about December 4, 2026, 7 days after it last ran, so task 14 rebuilds it before Development's apply | November 27, 2026 |

Not built yet: the gateway image, the databases, the task roles, the task definitions and ECS services, autoscaling, the alarms, alert topics, and dashboards. Each load balancer answers `503` until its environment's full apply adds the gateway tasks. What exists costs about $36 a month, mostly the two idle load balancers.

## Architecture at a glance

![Network topology](diagrams/network-topology-option1.png)

[PDF version](diagrams/network-topology-option1.pdf)

| Item | Value |
| - | - |
| AWS account | DOT-Web-Internal (`577881328002`), `us-east-2` |
| Environments | Production: `claude-gateway.internal.dot.state.oh.us`, for all developers<br>Development: `claude-gateway-dev.internal.dot.state.oh.us`, for the platform team and testers |
| Network | A new VPC, `claude-gateway` (`10.231.230.0/23`, two Availability Zones), attached to the Netops Transit Gateway `tgw-06ff2337c6cc6fb3e`. Internet traffic goes through the Netops shared services VPC |
| Entry point | One internal Application Load Balancer per environment, HTTPS with an ACM certificate, reachable only from the state network |
| DNS | Each hostname is a CNAME to its load balancer in the internal copy of `dot.state.oh.us`. Only the certificate validation records are in the public copy (see [`docs/handoff-dns.md`](docs/handoff-dns.md)) |
| Compute | ECS on Fargate. Production runs 2–4 tasks, Development 1–2 |
| Database | RDS for PostgreSQL 18. Production `db.t4g.small` Multi-AZ, Development `db.t4g.micro` |
| Model provider | Claude on Vertex AI, through the `us` multi-region endpoint. The gateway authenticates with AWS-signed tokens through Google Workload Identity Federation, so there are no service account keys. Amazon Bedrock in this account is a fallback when Vertex AI fails, and `bedrock.enabled` in the settings file turns it off |
| Developer sign-in | The state OIDC identity provider. Sessions last 1 hour and renew silently |
| Alerts | Email to `matthew.rogers@dot.ohio.gov` for critical and warning alerts in both environments (see [Alerts](#alerts)) |
| Infrastructure as code | Terraform |
| Estimated cost | About $275–293 per month for both environments and the shared network once both are deployed (Vertex AI usage is billed in GCP). About $36 a month today |

## Repository layout

```
.
├── README.md                          This file
├── CHANGELOG.md                       Dated record of every change and decision
├── GCP_SourceEmail_Document.txt       The original request
├── test.ps1                           Runs every test in the repository
├── .aws/config                        AWS CLI sign-in profile for this project (no credentials)
├── .tools/                            Pester, saved once per clone, and the Terraform tests' working files; not committed
├── config/
│   ├── settings.yaml                  Every non-secret setting, for all stacks and both environments
│   ├── managed-settings.yaml          Task 11, not yet: the GCP build's managed policies, with the model and catch-all changes
│   ├── managed-settings.gcp-build.yaml  Task 11, not yet: the GCP build's managed block, copied unchanged
│   ├── validate.ps1                   Checks settings.yaml and managed-settings.yaml, and lists values still pending
│   ├── validate.tests.ps1             Tests for validate.ps1
│   └── validate/main.tf               The Terraform checks validate.ps1 runs
├── infra/                             Terraform
│   ├── bootstrap/                     State bucket, ECR repositories, Inspector scanning, federation setting (applied)
│   ├── network/                       The shared VPC and its Transit Gateway attachment (applied)
│   ├── modules/gateway/               One environment's resources, with its tests
│   ├── envs/dev/, envs/prod/          Each environment's root, which differ only in its name and state key (partly applied)
│   └── tests/                         Checks across every stack (forbidden resources), shared Pester helpers, and test.ps1's Terraform test runner
├── .gitattributes                     Keeps shell scripts LF, which the Linux images need
├── images/                            Container builds and the promotion script
│   ├── ImageTags.psm1                 Numbers image tags for the build and promotion scripts
│   ├── EcrPublish.psm1                Builds and pushes an image to ECR, for both build scripts
│   ├── promote.ps1                    Checks a tested digest's Inspector scan and findings, then adds a prod-* tag
│   ├── Findings.psm1                  promote.ps1's finding check and the CHANGELOG.md exception format
│   ├── gateway/                       The gateway image: Dockerfile, build.ps1, Release.psm1 (checks a Claude Code release's signed manifest), Anthropic's signing key, and tests
│   └── token-refresher/               The token-refresher image, its build.ps1, and its tests
├── docs/
│   ├── handoff-gcp.md                 Questions and setup steps for Luke and the GCP team
│   ├── handoff-gcp-followup.md        Follow-up email to the GCP team: what each open answer unblocks
│   ├── handoff-idp.md                 Requests for the IdP administrators
│   ├── handoff-netops.md              DOT Netops routing request N3, with its status
│   ├── handoff-netops-followup.md     Follow-up email to DOT Netops on internet egress (N3 item 3)
│   ├── handoff-dns.md                 The four DNS records, with step-by-step instructions and checks
│   ├── handoffs.tests.ps1             Checks each handoff against the settings file and the requirements
│   ├── status-report.md               Plain-language status for management, ready to paste into an email
│   ├── developer-setup.md             Developer setup: managed settings files, certificate fingerprints, proxies, Netskope
│   ├── runbook.md                     Operations runbook: releases, rotation, scaling, recovery, rebuild, teardown
│   └── docs.tests.ps1                 Checks the setup guide and runbook against the settings file and the code
├── verify/
│   ├── Verify.psm1                    What every verify/ script shares: PASS and FAIL results, AWS calls, address ranges
│   ├── network-check.ps1              The network check, verification step 1 (task 12)
│   ├── network-check.sh               What the network check's one-off tasks run
│   ├── NetworkCheck.psm1              The network check's logic that needs no AWS call
│   ├── federation-spike.ps1           The federation spike, verification step 3 (tasks 13 and 17)
│   ├── federation-spike.sh            What the spike's one-off task runs: AWS token, Google STS, impersonation, Vertex AI
│   ├── FederationSpike.psm1           The federation spike's logic
│   ├── verify-env.ps1                 The environment check, verification steps 4–6 and more (tasks 14 and 18)
│   ├── VerifyEnv.psm1                 The environment check's logic
│   ├── find-marker.ps1                The marker search: no prompt text in any log (tasks 15.1 and 19.1)
│   ├── FindMarker.psm1                The marker search's logic
│   ├── bedrock-models.ps1             The Bedrock model check: every allowed model answers on Bedrock (tasks 14, 18, and 20)
│   ├── BedrockModels.psm1             The Bedrock model check's logic
│   ├── database-isolation.ps1         The database isolation check: neither environment reaches the other's database (task 19.1)
│   ├── database-isolation.sh          What the isolation check's one-off tasks run
│   ├── OneOffTask.psm1                Runs one one-off task and cleans up; shared by the federation spike and the isolation check
│   └── *.tests.ps1                    Their tests
├── .kiro/specs/claude-gateway-aws/
│   ├── requirements.md                Requirements, confirmed environment facts, open questions
│   ├── design.md                      Design, decisions D1–D11, costs, risks, verification
│   ├── tasks.md                       Implementation plan, in apply order, each task red/green/refactor
│   ├── check-ears.ps1                 Checks every acceptance criterion is in EARS form
│   ├── check-question-refs.ps1        Checks that open-question references point at open questions
│   └── check-task-coverage.ps1        Checks that every acceptance criterion has a task
└── diagrams/
    ├── network-topology-option1.mmd   Diagram source (Mermaid)
    ├── network-topology-option1.pdf   Exported diagram
    ├── network-topology-option1.png   Exported diagram
    └── export-pdf.ps1                 Regenerates the PDF and PNG
```

The files under `infra/`, `images/`, and `docs/` follow the design's layout.

## Key decisions

| Decision | Choice | Details |
| - | - | - |
| Hosting | ECS Fargate behind an internal ALB, published with a CNAME in state DNS | Design D1 |
| Certificates | ACM public certificates, validated by CNAME records in public DNS, renewed automatically | Design D2 |
| Google credentials | AWS IAM outbound identity federation and a token-refresher sidecar. No service account keys | Design D3 |
| Internet egress | Through the Transit Gateway to the Netops shared services VPC. No NAT gateway or internet gateway | Design D4 |
| Gateway configuration | `gateway.yaml` rendered by Terraform and written into each task at start | Design D5 |
| Availability | Production: at least 2 tasks across two AZs and a Multi-AZ database | Design D6 |
| Encryption | One customer-managed KMS key per environment | Design D7 |
| Web application firewall | None. The ALBs are private and allow only the state network | Design D8 |
| Environments | Production and Development, both in DOT-Web-Internal | Design D9 |
| Network | A VPC this project builds and attaches to the Transit Gateway | Design D10 |
| Vertex AI endpoint | The `us` multi-region endpoint in both environments, never `global`, so processing stays in the US | Requirements 5.1, 5.9 |
| Models | Claude 4.7 and later only, so `us` serves every request. The gateway refuses any other model, and older models in the GCP build's configuration are replaced with the newest of their family. A catch-all managed-settings policy gives every developer the default models and the content-logging settings | Requirements 5.8, 5.10–5.13 |
| Bedrock fallback | On in both environments, US inference profiles only, with a warning alert whenever it serves a request. While it's on, a Google token failure alerts but doesn't take tasks down. Set `bedrock.enabled: false` to turn it off | Design D11, Requirements 5.14–5.16, 9.11, 9.12 |
| Session length | 1 hour | Requirement 6.6 |
| Production change control | Operators with `AdministratorAccess`, after plan review and Development verification. A pipeline with approvals is deferred | Requirement 8.10 |
| Netskope on operators' workstations | Accepted. Netskope decrypts all AWS traffic from the workstation, including sign-in and the secret values an apply sends or an operator enters. Terraform state holds no secret value. If Netskope keeps request contents, ask for an exception and rotate the secrets | Design, Risks |
| Image security | Amazon Inspector continuous scanning, alerts on Critical and High findings, and a promotion block. Any future language-package installs go through the ODOT Socket Firewall | Requirements 8.11–8.14 |
| Recovery | Restore Production within 1 hour in us-east-2. A region-wide outage is out of scope | Requirement 15 |
| Spend limits | None. Vertex AI spend is reviewed from the monthly GCP bill | Requirement 12.4 |
| Content in logs | None. Logs and telemetry hold metadata only, and managed settings force Claude Code's content logging off | Requirements 9.7–9.10 |
| Production sign-in access | Same as the GCP build. Who that includes is recorded from Luke's configuration before go-live | Requirement 6.9 |
| Log retention | 30 days | Requirement 13.6 |
| Tags | `Project`, `Environment`, `Owner` (`odot-platform-team`), `ManagedBy`, and `TerraformStack`. No `CostCenter` tag | Requirement 8.9 |

## Open items

Full wording is in the [requirements' open questions](.kiro/specs/claude-gateway-aws/requirements.md#open-questions).

| Owner | Items |
| - | - |
| GCP team (with Luke) | G1–G4, G8, and G9: Workload Identity Federation setup, org policy and VPC Service Controls, service accounts, which Claude models are enabled, the GCP build files, and a Development OIDC registration. G5 and G6 were answered from Google's documentation, and G7 by assuming Google's published default quotas |
| DOT Netops | N3: one request, [`docs/handoff-netops.md`](docs/handoff-netops.md), sent on November 24, 2026, with a status section dated December 8, 2026. Done: the attachment is associated (item 1), and the state network reaches both load balancer subnets and gets replies (items 2 and 4 there; the us-east-2b subnet was first tested on December 8, 2026). Still open: internet egress from the app subnets, which gets no replies from public addresses (item 3; retested December 8, 2026, unchanged), and the source address translation to `10.226.90.193` that the load balancers see. The other Netops questions were answered from the RAM share and network tests |
| Project owner | Send the IdP handoff (task 2) once the GCP team names the IdP administrators (G9). The GCP handoff was sent. U4: if the GCP build's models include one the AWS organization blocks on Bedrock, ask its administrators to unblock it before go-live, so the fallback covers every model. Two blocks are known: the service control policy's deny on Fable, and the Private Marketplace, which since December 9, 2026 refuses Haiku 5.5. Nothing is needed otherwise. U1, U2, and U3 were answered: a project-owned VPC; `Owner` is `odot-platform-team` with no `CostCenter` tag; and Bedrock is the fallback |
| AWS | Production's load balancer has only a us-east-2a node. ELB creates a zone's node once a target is registered there, not when the zone is enabled, and removes it some time after the zone's last target is gone: on December 8, 2026 a placeholder target in us-east-2b gave Development's load balancer its us-east-2b node within a minute, and ELB deleted the node about 2 hours after the target was removed. Production must survive the loss of one zone (Requirement 1.7), so `verify/verify-env.ps1 -Environment prod` fails until Production's us-east-2b node answers, which should be once its tasks register (task 18). No AWS Support case is needed unless it doesn't appear |

## Configuration

All non-secret settings live in one file, [`config/settings.yaml`](config/settings.yaml): the account, network addresses, hostnames, task counts, database sizes, log retention, alert addresses, Google and identity provider IDs, and image digests. Every Terraform stack reads it, so a setting is changed in one place, not in Terraform code.

- **Secrets never go in it.** Passwords, client secrets, and the JWT signing key live only in AWS Secrets Manager.
- **`null` means not decided yet.** The comment next to it names the open question that decides it (`G` for the GCP team, `N` for DOT Netops, `U` for the project owner). Terraform won't apply a stack while a value it needs is `null`.
- **`""` means deliberately none.**
- **Development first.** Make a change in `environments.dev`, apply and verify it, then make the same change in `environments.prod`.

Check the file after every edit:

```powershell
.\config\validate.ps1
```

It fails on anything that looks like a secret and on invalid or inconsistent values, such as overlapping subnets, a malformed email address, or Production below 2 tasks. It also lists every value still `null`. On December 3, 2026 it passed, with 24 values pending. It needs Terraform installed and creates nothing in AWS.

## Alerts

CloudWatch alarms and AWS event notifications send email through SNS topics. Each environment has a critical topic, for service-down conditions, and a warning topic, for degraded conditions and notices. The full list of alarms is in the design's Observability section.

| Environment | Critical | Warning |
| - | - | - |
| Production | `matthew.rogers@dot.ohio.gov` | `matthew.rogers@dot.ohio.gov` |
| Development | `matthew.rogers@dot.ohio.gov` | `matthew.rogers@dot.ohio.gov` |

- When an environment is first deployed, AWS sends each address a "Subscription Confirmation" email. Alerts arrive only after the link in it is clicked.
- Inspector findings for Critical and High image vulnerabilities go to Production's warning topic.
- To change recipients, edit `alerts.critical_emails` and `alerts.warning_emails` under each environment in `config/settings.yaml`, run `.\config\validate.ps1`, and apply that environment.
- All alerts currently go to one person, which was an accepted decision. If that mailbox isn't watched, outage alerts go unseen, so a team distribution list is the planned replacement.

## Working in this repository

### AWS CLI sign-in

The AWS CLI profile lives in this repository's `.aws/config`, not in your user folder, so point the CLI at it first. The setting lasts until you close the terminal.

```powershell
$env:AWS_CONFIG_FILE = "$PWD\.aws\config"
aws sso login --profile dot-web-internal
aws sts get-caller-identity --profile dot-web-internal
```

The profile uses the `AdministratorAccess` permission set in `577881328002`. It has been used for read-only discovery, for turning on outbound identity federation on November 23, 2026, for applying the bootstrap and network stacks on November 24, 2026, and for the targeted applies in both environments on December 1 and 3, 2026. Terraform uses the same profile, so set `AWS_CONFIG_FILE` before running it too.

Netskope re-signs AWS's own endpoints too, with the certificate described under Git below. On the admin workstation the CLI trusts it because `REQUESTS_CA_BUNDLE` points at a bundle that includes Netskope's certificate. In AWS CLI 2.43, `aws s3` commands use the CRT transfer client by default, which ignores that variable and fails with `AWS_IO_TLS_ERROR_NEGOTIATION_FAILURE`. So the profile sets `s3.preferred_transfer_client = classic`, found on December 7, 2026.

### Git on state workstations

Netskope inspects HTTPS on state machines and re-signs certificates with `ca.stateofohio.goskope.com`. Windows trusts that certificate, but Git's default OpenSSL backend doesn't, and fails with `self-signed certificate in certificate chain`. Use the Windows certificate store instead:

```powershell
git -c http.sslBackend=schannel clone https://github.com/mrogers1-dot/ODOT-AWS-GCP_ClaudeCodeGateway.git
cd ODOT-AWS-GCP_ClaudeCodeGateway
git config http.sslBackend schannel
```

The last command saves the setting for this clone only.

### Running the tests

The tests use Pester 6.2.0, saved inside the repository rather than installed for your user, because Windows ships Pester 3.4.0 and state workstations keep the user module folder on a network share. Save it once per clone:

```powershell
Save-Module Pester -RequiredVersion 6.2.0 -Path .tools\Modules -Repository PSGallery
```

Then run every test:

```powershell
.\test.ps1
```

It runs `terraform test` in every folder with a `tests/` folder of `*.tftest.hcl` files, every `*.tests.ps1` file, and the three spec checks, and exits 1 if any fail. The Terraform tests use mock providers, so they need no AWS credentials, profile, or sign-in. Terraform's working files for the tests go in `.tools\terraform-test`, not the stacks' own `.terraform` folders, which record each applied stack's S3 backend; the first run downloads the AWS provider there. Run it after every change, along with `.\config\validate.ps1` when the settings change.

The image tests build the images and run their scripts in containers, so they need Docker Desktop running. Without it they're skipped, not failed, and `test.ps1` lists them under `SKIPPED`. Start Docker Desktop and run the tests again before committing a change under `images/`.

### Regenerating the diagram

Edit `diagrams/network-topology-option1.mmd`, then run:

```powershell
cd diagrams
.\export-pdf.ps1 -Source .\network-topology-option1.mmd -Title "<title>" -Subtitle "<subtitle with today's date>"
```

The script needs Microsoft Edge and internet access, because it loads Mermaid from the jsDelivr CDN. It writes the PDF and PNG next to the source, and stops with an error if either file isn't written.

### Kiro files

The specs are written with Kiro, which keeps them under `.kiro/specs/`. Only that folder is shared. Everything else under `.kiro/`, such as hooks, steering, and settings, stays on each person's machine, and `.gitignore` excludes it.

### Keeping the record current

- Add a [CHANGELOG.md](CHANGELOG.md) entry for every change to the spec, the diagrams, or the infrastructure, and for every decision.
- Update the Status table above when a phase changes.
- Never commit secrets. Passwords, client secrets, and the JWT signing key live only in AWS Secrets Manager, and `.gitignore` excludes Terraform state and AWS credential files.

## Source material

- [Claude apps gateway overview](https://code.claude.com/docs/en/claude-apps-gateway)
- [Deploy Claude apps gateway on AWS](https://code.claude.com/docs/en/claude-apps-gateway-on-aws)
- [Gateway deployment and operations](https://code.claude.com/docs/en/claude-apps-gateway-deploy)
- [Gateway configuration reference](https://code.claude.com/docs/en/claude-apps-gateway-config)
- [AWS IAM outbound identity federation](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_providers_outbound.html)
- [Google Workload Identity Federation with OIDC providers](https://docs.cloud.google.com/iam/docs/workload-identity-federation-with-other-providers)

Maintainer: Matt Rogers
