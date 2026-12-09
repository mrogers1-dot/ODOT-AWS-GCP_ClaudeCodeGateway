# Design Document

## Overview

The Claude apps gateway runs on ECS Fargate in DOT-Web-Internal (`577881328002`, `us-east-2`). The account has no VPC, so this project creates one, `claude-gateway` (`10.231.230.0/23`, two Availability Zones), and attaches it to the DOT Netops Transit Gateway. Two independent environments, built from the same Terraform module, share that VPC:

- **Production** (`prod`), at `claude-gateway.internal.dot.state.oh.us`, for all developers. It has no single point of failure inside this account: at least two tasks in different Availability Zones (AZs) and a Multi-AZ PostgreSQL database.
- **Development** (`dev`), at `claude-gateway-dev.internal.dot.state.oh.us`, for the platform team and named testers. It's smaller: one task and a single-AZ database. Every image and configuration change runs here before Production.

In each environment, an internal Application Load Balancer (ALB) terminates TLS. Developers on the state network reach the ALB through the DOT Netops Transit Gateway. The gateway stores its state in RDS PostgreSQL, calls Vertex AI over the central egress path, and authenticates to Google with AWS-signed tokens instead of a service account key.

This design follows Anthropic's [AWS worked example](https://code.claude.com/docs/en/claude-apps-gateway-on-aws) and changes five things:

1. The primary upstream is `provider: vertex`. Bedrock, the example's only upstream, is an optional fallback after it ([D11](#d11-amazon-bedrock-as-a-fallback-that-a-setting-turns-off)).
2. A token-refresher sidecar supplies Google Workload Identity Federation credentials, because Fargate has no EC2 metadata service.
3. Internet egress goes through the Transit Gateway to the DOT Netops shared services VPC, instead of a NAT gateway in this VPC.
4. `gateway.yaml` is rendered by Terraform and written into the task at start, instead of being baked into the image.
5. There are two environments, with images promoted from Development to Production by digest.

**Naming:** this document writes per-environment names with `<env>`, which is `prod` or `dev`. For example, `claude-gateway-<env>-task` means `claude-gateway-prod-task` and `claude-gateway-dev-task`. Names without `<env>` are shared by both environments.

### Requirement coverage

| Requirement | Where it's addressed |
| - | - |
| 1 Private reachability | [Network](#network), [DNS](#dns) |
| 2 HTTPS and certificate | [Certificate](#certificate), [Load balancer](#load-balancer) |
| 3 Container hosting | [ECS service and task](#ecs-service-and-task), [Container images](#container-images) |
| 4 PostgreSQL | [Database](#database) |
| 5 Vertex AI access and Bedrock fallback | [D3](#d3-google-credentials-aws-outbound-identity-federation-and-a-token-refresher-sidecar), [D6](#d6-production-availability-24-tasks-across-azs-multi-az-rds), [D11](#d11-amazon-bedrock-as-a-fallback-that-a-setting-turns-off), [gateway.yaml](#gatewayyaml), [IAM](#iam), [Egress](#egress) |
| 6 IdP sign-in | [gateway.yaml](#gatewayyaml), [Egress](#egress), [IdP owners](#idp-owners-docshandoff-idpmd) |
| 7 Secrets | [Secrets](#secrets) |
| 8 Least privilege | [IAM](#iam), [Network](#network), [D7](#d7-one-customer-managed-kms-key-per-environment) |
| 9 Observability | [Observability](#observability) |
| 10 Infrastructure as code | [Terraform layout](#terraform-layout) |
| 11 Verification and handoff | [Verification](#verification), [Handoffs](#handoffs-to-other-teams) |
| 12 Cost | [Cost estimate](#cost-estimate) |
| 13 Environments | [D9](#d9-two-environments-in-one-account), [Release process](#release-process) |
| 14 Network | [D10](#d10-a-project-owned-vpc-attached-to-the-transit-gateway), [Network](#network), [Terraform layout](#terraform-layout) |
| 15 Recovery | [Failure modes](#failure-modes), [Verification](#verification) step 12 |

## Architecture

One environment is shown. Production and Development each have their own copy of everything inside the dashed account box except ECR, which they share.

```mermaid
flowchart LR
  subgraph State["State network"]
    Dev["Developer laptop<br/>Claude Code ≥ v2.1.195"]
    SDNS["State DNS<br/>CNAME per environment"]
  end

  subgraph Netops["DOT Netops account 767397785173"]
    TGW["Transit Gateway<br/>tgw-06ff2337c6cc6fb3e"]
    EGR["Shared services VPC<br/>(internet egress)"]
  end

  subgraph Acct["DOT-Web-Internal 577881328002 · us-east-2 · VPC claude-gateway 10.231.230.0/23 (2 AZs)"]
    ALB["Internal ALB · IPv4 only<br/>HTTPS 443 · ACM certificate<br/>idle timeout 3600 s"]
    subgraph Task["ECS Fargate tasks · prod 2–4 / dev 1–2 · each 1 vCPU / 2 GB"]
      INIT["config-init<br/>(runs once)"]
      TR["token-refresher<br/>sidecar"]
      GW["gateway<br/>claude gateway :8080"]
    end
    RDS[("RDS PostgreSQL<br/>prod: db.t4g.small Multi-AZ<br/>dev: db.t4g.micro")]
    KMS["KMS key (per environment)"]
    S3L["S3 ALB access logs"]
    SM["Secrets Manager"]
    ECR["ECR (shared)"]
    CW["CloudWatch Logs,<br/>alarms → SNS"]
  end

  subgraph Internet
    STS["AWS STS us-east-2<br/>GetWebIdentityToken"]
    GSTS["Google STS +<br/>IAM Credentials"]
    VTX["Vertex AI<br/>Claude models"]
    IDP["OIDC IdP"]
  end

  Dev -- "HTTPS 443" --> TGW --> ALB -- "HTTP 8080" --> GW
  Dev -. "DNS lookup" .-> SDNS
  GW -- "5432 TLS" --> RDS
  TR --> TGW
  GW --> TGW
  TGW --> EGR
  EGR --> STS
  EGR --> GSTS
  EGR --> VTX
  EGR --> IDP
  SM -. "secrets at task start" .-> GW
  ECR -. "image pull" .-> Task
  ALB -. "access logs" .-> S3L
  KMS -. "encrypts" .-> RDS
  KMS -. "encrypts" .-> SM
  KMS -. "encrypts" .-> CW
```

### Inference and credential flow

```mermaid
sequenceDiagram
  participant TR as token-refresher
  participant AWS as AWS STS (us-east-2)
  participant F as /run/gcp/token
  participant GW as gateway
  participant G as Google STS + IAM Credentials
  participant V as Vertex AI
  participant D as Developer

  loop every 15 minutes
    TR->>AWS: GetWebIdentityToken(aud = this environment's WIF provider, RS256, 3600 s)
    AWS-->>TR: JWT (sub = arn:aws:iam::577881328002:role/claude-gateway-<env>-task)
    TR->>F: write token.tmp, then rename to token
  end
  D->>GW: POST /v1/messages (gateway bearer token)
  GW->>F: read JWT (only when the Google token needs refreshing)
  GW->>G: exchange JWT, then impersonate this environment's service account
  G-->>GW: Google access token (about 1 hour)
  GW->>V: :streamRawPredict
  V-->>GW: SSE stream
  GW-->>D: SSE stream (gateway adds a ping after 15 s of silence)
```

## Key decisions

### D1. Internal ALB with a CNAME, not an NLB with fixed IPs

You can create CNAME records, so state DNS points each environment's hostname at its ALB's DNS name (`internal-claude-gateway-<env>-<id>.us-east-2.elb.amazonaws.com`). That name resolves to the ALB's private IPs from anywhere, which passes Claude Code's private-address check.

DOT Netops already runs this pattern in production. `sfw.dot.state.oh.us` (Socket Firewall) is a state DNS CNAME to an internal ALB in the Netops VPC (`10.231.120.0/23`), with an ACM public certificate. From the admin workstation it resolves to private IPs, answers on 443, and keeps its own certificate even with Netskope running.

An NLB with fixed private IPs would only be needed for A records. It would add a second load balancer, or move TLS to the gateway with `listen.tls`, which brings certificate handling into the task. Not needed here.

### D2. Certificates: ACM public certificates for the exact hostnames

The `*.dot.state.oh.us` wildcard does not cover `claude-gateway.internal.dot.state.oh.us` or `claude-gateway-dev.internal.dot.state.oh.us`. A wildcard matches one label, so it covers `claude-gateway.dot.state.oh.us` but not names under `internal.dot.state.oh.us`.

| Option | Trusted by laptops | Renewal | Needs | Trade-off |
| - | - | - | - | - |
| **A. ACM public certificate per hostname** (chosen) | Yes (Amazon Trust Services roots) | Automatic | One DNS validation CNAME per hostname that public DNS can resolve | The hostnames appear in public Certificate Transparency logs. They reveal only that the names exist; they resolve to private IPs. |
| B. Import the wildcard and move the hostnames to `claude-gateway.dot.state.oh.us` and `claude-gateway-dev.dot.state.oh.us` | Yes | Manual re-import before expiry, in both environments | IdP redirect URI changes, new DNS records | The private key leaves your certificate store. The Production hostname differs from the GCP build. |
| C. State internal CA certificate, imported | Only on machines that trust the state CA | Manual | Internal CA issuance | Fails on any machine without the state root. |

You confirmed you can publish the validation CNAMEs in public DNS, so option A is final. Options B and C stay in the table only as a record of what was considered; Terraform implements A alone.

Every certificate change makes each developer accept Claude Code's trust prompt again ([Anthropic docs](https://code.claude.com/docs/en/claude-apps-gateway)). ACM renews on its own schedule, so an EventBridge rule notifies the operations team when ACM issues a renewal. They then republish the fingerprint. The validation CNAMEs must stay in public DNS permanently, because ACM checks them again at each renewal.

### D3. Google credentials: AWS outbound identity federation and a token-refresher sidecar

Google's built-in AWS credential source reads the EC2 instance metadata service, which Fargate does not provide. Instead:

1. The account turns on IAM outbound identity federation once (done on November 23, 2026). AWS then hosts an account-specific OIDC issuer, `https://a13f4a62-0824-49a9-9611-a9e1aeefcd79.tokens.sts.global.api.aws`, with public discovery and JWKS documents. Both environments share this issuer.
2. The GCP team creates a Workload Identity pool with one OIDC provider per environment. Each provider trusts the issuer and accepts only `sub == arn:aws:iam::577881328002:role/claude-gateway-<env>-task` for its environment.
3. The sidecar calls `sts:GetWebIdentityToken` every 15 minutes, asking for a 3600-second, RS256-signed token whose audience is its environment's provider. It writes the token to a shared task volume. RS256 is required because Google accepts only RS256 or ES256, and AWS offers ES384 or RS256.
4. The gateway uses `auth: {}`. `GOOGLE_APPLICATION_CREDENTIALS` points at an `external_account` credential file whose `credential_source.file` is the token path. The credential then impersonates the environment's Vertex AI service account.

This keeps the token's remaining lifetime at 45 minutes or more, well above the 5-minute margin the gateway docs require. Google's [OIDC provider guide](https://docs.cloud.google.com/iam/docs/workload-identity-federation-with-other-providers) names AWS outbound identity federation as a supported source.

Separate providers per environment mean a Development token can't be exchanged at Production's provider, and either provider can be disabled without touching the other. The service account bindings add a second check: each service account trusts only its own environment's task role.

Alternatives considered:

- **Service account key in Secrets Manager.** It works anywhere, but it's a long-lived key, which you ruled out.
- **Executable-sourced credentials** (`credential_source.executable`). This would need the AWS CLI inside the gateway image and `GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES=1`, and Anthropic doesn't document gateway support for it.
- **Google's AWS provider type with a signed `GetCallerIdentity` request written to a file.** It works without outbound federation, but the signed request expires after 15 minutes and the format is harder to debug.

Service account impersonation is used rather than granting Vertex AI roles to the federated principal directly. Production reuses the service account Luke already granted `roles/aiplatform.user`, and every Google API accepts impersonation.

### D4. Egress through the Transit Gateway to the shared services VPC

DOT Netops confirmed that the Transit Gateway provides internet access through their shared services VPC, and that nothing there blocks Google or the IdP. The app subnets send `0.0.0.0/0` to `tgw-06ff2337c6cc6fb3e`, so the tasks reach Google, the IdP, and AWS APIs (ECR, Secrets Manager, CloudWatch Logs, STS) on that one path. This design adds no NAT gateway, internet gateway, or interface endpoints.

The one exception is a free S3 gateway endpoint. Fargate downloads image layers from S3, and the endpoint keeps that traffic, the largest volume this project sends, off the Transit Gateway, where it would cost $0.02/GB.

Interface endpoints for ECR, Secrets Manager, CloudWatch Logs, and STS would let tasks start even if central egress was down, but they would cost about $73/month in two AZs. They aren't needed for function and can be added later.

### D5. Configuration written into the task at start

`gateway.yaml` depends on values Terraform knows: the RDS endpoint, the prefix-list CIDRs, the ALB subnet CIDRs, and the GCP identifiers. Terraform renders it with `templatefile()` and passes it to a short-lived `config-init` container as an environment variable. That container writes it, along with the Google credential file, to a task volume and exits. The gateway starts after `config-init` succeeds.

This means one gateway image per Claude Code version, used unchanged in both environments. A configuration change is only a new task definition revision. The file contains no secrets; they stay as `${VAR}` references that the gateway expands from ECS-injected secrets.

The alternative was Anthropic's approach of baking the file into the image. That would need a separate image per environment, which breaks promotion by digest.

### D6. Production availability: 2–4 tasks across AZs, Multi-AZ RDS

Inside this account, no single task, AZ, or database host can take Production down:

- **Compute:** at least 2 tasks at all times. The ECS scheduler spreads Fargate tasks across the two app subnets, and AZ rebalancing is turned on, so there's one task in each AZ at the minimum. Autoscaling adds up to 2 more tasks under load. If one task or one AZ fails, the remaining task keeps serving while ECS starts a replacement in the healthy AZ.
- **Load balancer:** the ALB runs in both load balancer subnets and only routes to healthy targets.
- **Database:** a Multi-AZ DB instance keeps a synchronous standby in a second AZ. RDS fails over automatically on host, storage, or AZ failure, usually in one to two minutes. The gateway's `store.readiness_grace_seconds: 300` keeps tasks in service during the failover. Developers who are already signed in keep working, because bearer tokens validate locally and session refreshes don't touch the store ([outage behavior](https://code.claude.com/docs/en/claude-apps-gateway-deploy)). New sign-ins wait until the failover finishes.
- **Upstream:** both environments use the Vertex AI `us` multi-region endpoint, which routes each request to an available US region, so losing one Google region needs no failover upstream. There's no second Vertex AI location to fail over to inside the US: Claude 4.7 and later are served only at `us`, `eu`, and `global`, and `global` isn't used (Requirement 5.9). Developers can use only Claude 4.7 and later (Requirement 5.8), so `us` serves every model. If the `us` endpoint itself fails, runs out of quota, or rejects the Google credential, requests move to Amazon Bedrock in this account ([D11](#d11-amazon-bedrock-as-a-fallback-that-a-setting-turns-off)) while it's enabled.

The **Multi-AZ DB cluster** (two readable standbys, failover in about 35 seconds) was not chosen. It needs at least an `m`- or `r`-class instance at about $250+/month per node, and its faster failover adds little here because the gateway already rides through a normal Multi-AZ failover.

**Instance class:** `db.t4g.small` (2 vCPUs, 2 GiB). It doubles the memory of `db.t4g.micro` for more connection and cache headroom, for about $24/month more in Multi-AZ form ($47.45 versus $23.36). The gateway's database load is light: device grants and rate-limit counters, plus a few queries per request if spend limits are turned on later. RDS runs T4g instances in unlimited CPU-credit mode, so a busy period costs extra credits instead of slowing down. If CPU stays above 40% for a sustained period, move to `db.m7g.large` (an in-place change with a Multi-AZ failover).

Development deliberately skips this: one task and a single-AZ `db.t4g.micro`. A Development outage of a few minutes affects only testers.

Dependencies outside this account remain: the DOT Netops Transit Gateway and central egress, the IdP, and Google. Those owners set their own availability.

### D7. One customer-managed KMS key per environment

State policy doesn't require customer-managed keys, so this is a design choice. Each environment has its own key, `alias/claude-gateway-<env>`, which encrypts that environment's RDS instance, secrets, CloudWatch log groups, and SNS topics. Compared with AWS-managed keys, it gives:

- A hard boundary between environments. Development's roles have no permission on Production's key, so even a mis-scoped policy elsewhere can't decrypt Production data.
- A key policy you control, so you can audit and revoke access to one environment's data in one place.
- Encrypted SNS alerts. CloudWatch alarms and EventBridge can't publish to a topic encrypted with the AWS-managed SNS key.

The two keys cost $1/month each plus requests. Automatic annual rotation is on. If you'd rather use AWS-managed keys, a module variable switches each environment back. The SNS topics would then be unencrypted.

Two things don't use these keys:

- **ECR repositories** use AES-256, because both environments pull from them and the images contain no secrets.
- **ALB access logs** use S3-managed encryption (SSE-S3), the only option Elastic Load Balancing supports for log delivery.

### D8. No AWS WAF on the ALBs

Each ALB is internal and accepts only the state network prefix list. The AWS Managed Rules core rule set includes `SizeRestrictions_BODY`, which blocks request bodies over 8 KB, and Claude Code routinely sends larger prompts. A WAF would need that rule removed and adds little behind a private, allowlisted listener. The gateway also rate-limits sign-in per client IP itself.

### D9. Two environments in one account

Everything this project builds lives in DOT-Web-Internal (confirmed). Both environments share the VPC and subnets from [D10](#d10-a-project-owned-vpc-attached-to-the-transit-gateway). Because there's no account boundary between them, the separation comes from these layers:

| Boundary | How |
| - | - |
| Network | Separate security groups. Each database admits only its own environment's task security group, and each task security group admits only its own ALB |
| IAM | Separate execution and task roles. Each policy names only its own environment's secrets, log group, and KMS key |
| Encryption | Separate KMS keys ([D7](#d7-one-customer-managed-kms-key-per-environment)) |
| Google | Separate workload identity providers and service accounts ([D3](#d3-google-credentials-aws-outbound-identity-federation-and-a-token-refresher-sidecar)) |
| Sign-in | Separate OIDC client registrations. Development's is assigned only to the platform team and testers |
| Terraform | Separate state files, so applying one environment can't change the other |

Anyone with `AdministratorAccess` in the account can reach both environments. You decided on November 23, 2026 to keep it that way for now (Requirement 8.10): Production changes rely on the [release process](#release-process), plan review, and CloudTrail rather than separate permissions. Two stronger controls were considered and deferred:

- **A GitHub Actions pipeline** that applies Production changes only after a reviewed pull request is approved in a protected `production` environment. Actions would use an AWS role scoped to this project, which it reaches through GitHub's OIDC sign-in.
- **Separate Identity Center permission sets:** a Production deployer set for named people, and the existing `ReadOnlyPlusLogs` set for everyone else. A set that denies actions on `claude-gateway-prod-*` resources and the Production KMS key would also limit operators to Development.

Both environments share the account's single outbound federation issuer. The GCP trust tells them apart by task role ARN.

Environment settings:

| Setting | Production | Development |
| - | - | - |
| Hostname | `claude-gateway.internal.dot.state.oh.us` | `claude-gateway-dev.internal.dot.state.oh.us` |
| Gateway tasks | min 2, max 4 | min 1, max 2 |
| RDS | `db.t4g.small`, Multi-AZ | `db.t4g.micro`, Single-AZ |
| Backups | 14 days | 7 days |
| RDS maintenance window | Sunday 07:00–08:00 UTC | Wednesday 07:00–08:00 UTC (before Production each week) |
| Enhanced Monitoring | 60 s | Off |
| Log retention (CloudWatch Logs and ALB access logs) | 30 days | 30 days |
| Alert recipients | `matthew.rogers@dot.ohio.gov` on critical and warning | `matthew.rogers@dot.ohio.gov` on critical and warning |
| Vertex AI upstream | `us` only (Requirement 5.1) | Same as Production |
| Models | Claude 4.7 and later only, from `models` in the settings file (Requirement 5.8) | Same as Production, so testers get the same models |
| Bedrock fallback ([D11](#d11-amazon-bedrock-as-a-fallback-that-a-setting-turns-off)) | On (`bedrock.enabled`) | On, so failover is tested here first |
| OIDC client | Existing registration from the GCP build | New registration (GCP question G9) |
| Google service account | Existing Vertex service account | Separate service account, if the GCP team agrees (G3) |

### D10. A project-owned VPC attached to the Transit Gateway

The account had no VPC, and you chose option 1: this project builds one rather than using subnets shared from a Netops VPC.

- **Address space:** `10.231.230.0/23`, assigned by DOT Netops, with `10.231.230.0/24` for AZ1 and `10.231.231.0/24` for AZ2. Subnets are placed by AZ ID (`use2-az1`, `use2-az2`) rather than AZ name, because AZ names map to different physical zones in each account. AZ1 and AZ2 are the two halves of Netops' allocation; which zones they go in is this design's choice (requirements assumption 8).
- **Two AZs:** you confirmed two are enough. They're the minimum for the ALB and for RDS Multi-AZ. At Production's minimum of 2 tasks, losing an AZ leaves one task serving until ECS starts a replacement in the other AZ, usually within a minute or two.
- **Four subnet tiers per AZ**, each with its own route table, so each tier reaches only what it needs:
  - **App:** gateway tasks for both environments. These are the only subnets with an internet route.
  - **Load balancer:** both ALBs. They reach only the state network, and holding nothing else means `listen.trusted_proxies` trusts only load balancer addresses.
  - **Data:** both RDS instances. No route leaves the VPC.
  - **Transit Gateway attachment:** only the attachment's network interfaces, as AWS recommends.
- **Generous sizing:** a /24 per AZ leaves room for growth. Each tier is far larger than the busiest case needs today (see [Network](#network)).
- **Separate Terraform stack** (`infra/network`), applied once after bootstrap. Netops must associate and propagate the attachment before either environment can work, and keeping the network in its own state file means an environment apply can never change routing.

The alternative, subnets shared from a Netops VPC, would avoid the $36.50/month attachment charge and the Netops routing work. It was not chosen because the gateway would share a VPC, route tables, and default security posture with Netops workloads, and changes to that VPC would depend on Netops.

### D11. Amazon Bedrock as a fallback that a setting turns off

Each environment lists a second upstream, Amazon Bedrock in this account, after Vertex AI (Requirement 5.14). The gateway moves a request to it when Vertex AI answers `5xx`, `429`, `401`, `403`, `404`, or times out. This covers what Google's `us` routing can't: the whole endpoint failing, quota running out, or the Google credential breaking.

- **Turned off by a setting:** `bedrock.enabled` in each environment's section of the settings file. It's `true` in both today. Setting it to `false` and applying removes the upstream and the task role's Bedrock permissions (Requirement 5.15). If Luke doesn't want the fallback, that's the only change.
- **US only:** `bedrock.region` is `us-east-2`, and the gateway's built-in model IDs for a US Bedrock region are the `us.anthropic.*` cross-region inference profiles, which run only in US regions. `global.anthropic.*` profiles aren't used, matching Requirement 5.9. Every Claude 4.7+ model has a `us.anthropic.*` profile in us-east-2.
- **No new credential:** the gateway signs Bedrock requests with the task role, through `auth: {}` and the ECS credential endpoint. That's simpler than the Google federation, and nothing needs rotating.
- **Model access:** before an environment first enables the fallback, an operator invokes each model in `models.allowed` once from the admin workstation. That completes any Marketplace subscription, so the task role needs no `aws-marketplace` permissions. On December 8, 2026 this was done for every Claude 4.7+ model except Fable: Opus 4.7, 4.8, 5, and 5.5, Sonnet 5 and 5.5, and Haiku 5.5 each answered, with Anthropic's use case form already on file and no Marketplace agreement needed. An organization service control policy denies Bedrock access to Fable 5, 5.1, and 5.2, so the fallback can't serve a Fable model while that deny stands. Requirement 5.14 needs every allowed model to be one Bedrock serves, so if `models.allowed` includes Fable, the deny has to be lifted before go-live (U4). On December 9, 2026 `verify/bedrock-models.ps1` found Haiku 5.5 refused too, because the organization's Private Marketplace doesn't allow its Marketplace subscription, so U4 covers that block as well.
- **Visible when used:** a warning alarm fires on the first request Bedrock serves (Requirement 9.11). The gateway also fails over on Vertex `429`, `401`, and `403`, so a quota shortfall or broken federation could otherwise move all traffic to Bedrock unnoticed.
- **Billing and terms:** Bedrock usage is billed to DOT-Web-Internal under AWS's terms, not the Google agreement. It costs nothing while Vertex AI works.
- **Logging:** Bedrock model invocation logging is off in this account, and must stay off, because it would store prompt and response content (Requirement 9.12).

## Components

All components below exist once per environment unless marked shared.

### Network

Shared by both environments. Created by the `infra/network` stack ([D10](#d10-a-project-owned-vpc-attached-to-the-transit-gateway)).

**VPC** `claude-gateway`: `10.231.230.0/23`, IPv4 only, DNS resolution and DNS hostnames on, default tenancy.

**Subnets** (AWS reserves 5 addresses in each):

| Tier | AZ1 `use2-az1` (`us-east-2a` here) | AZ2 `use2-az2` (`us-east-2b` here) | Usable each | Holds | Busiest case per AZ |
| - | - | - | - | - | - |
| App | `10.231.230.0/25` | `10.231.231.0/25` | 123 | Gateway tasks, both environments | About 6 (Production 4 + Development 2, during deployments) |
| Load balancer | `10.231.230.128/26` | `10.231.231.128/26` | 59 | Production and Development ALBs | About 16 (AWS asks for at least 8 free per ALB) |
| Data | `10.231.230.192/27` | `10.231.231.192/27` | 27 | Production RDS primary or standby, Development RDS | 2–3 |
| Transit Gateway | `10.231.230.224/28` | `10.231.231.224/28` | 11 | Attachment network interface | 1 |
| Unallocated | `10.231.230.240/28` | `10.231.231.240/28` | | Reserved for later | |

No subnet assigns public IP addresses. Subnets are named `claude-gateway-<tier>-az1` and `-az2`.

**Route tables:**

| Route table | Subnets | Routes |
| - | - | - |
| `claude-gateway-app` | App | Local; `0.0.0.0/0` → `tgw-06ff2337c6cc6fb3e`; S3 (`pl-` prefix list for `com.amazonaws.us-east-2.s3`) → S3 gateway endpoint |
| `claude-gateway-alb` | Load balancer | Local; `pl-0082be12f935f8c02` (state network) → `tgw-06ff2337c6cc6fb3e` |
| `claude-gateway-data` | Data | Local only |
| `claude-gateway-tgw` | Transit Gateway | Local only |

- The ALBs only answer developers, so their subnets route only the state network to the Transit Gateway. A route that references a prefix list counts as the list's max entries (10 here) against the 50-route quota.
- The app subnets' default route also covers the state network, which the tasks need if the IdP is on the state network.
- The data subnets have no route out. RDS backups, Enhanced Monitoring, and log export run on AWS's side and don't use the VPC. An administrator who needs `psql` access runs a one-off task in the app subnets.
- Traffic arriving from the Transit Gateway lands on the attachment's interface and follows the `claude-gateway-tgw` table's local route to the ALB. Return traffic follows the ALB table back to the Transit Gateway.

**Transit Gateway attachment** `claude-gateway`: the two Transit Gateway subnets, DNS support on, appliance mode off. The Transit Gateway accepts it automatically. Terraform leaves `transit_gateway_default_route_table_association` and `transit_gateway_default_route_table_propagation` unset, because the attachment owner can't set them on a Transit Gateway shared from another account. DOT Netops associates and propagates it ([handoff](#dot-netops-docshandoff-netopsmd)).

**S3 gateway endpoint** on the `claude-gateway-app` route table. Its policy allows only `s3:GetObject` on `arn:aws:s3:::prod-us-east-2-starport-layer-bucket/*`, the bucket ECR serves image layers from. Any other S3 request from the app subnets to us-east-2 is denied, which also blocks a compromised task from copying data to an S3 bucket in that region.

**DNS associations:**

- Resolver rule `rslvr-rr-bf8731d3e8a64c6f9` (`dot.state.oh.us` → state DNS `10.16.9.13`, `10.16.1.17`)
- Resolver rule `rslvr-rr-cb95102f13704e90a` (`proxyoit.ohio.gov`)
- Route 53 Profile `rp-6c18176043df4437` ("netops-dns", five Netops private hosted zones)

All other names resolve through the VPC's Amazon-provided resolver.

**Flow logs:** all accepted and rejected traffic, to CloudWatch Logs group `/vpc/claude-gateway/flow-logs`, retained 30 days, with CloudWatch Logs' default encryption. Flow logs belong to neither environment, so they don't use an environment key. VPC Flow Logs delivers them through the role `claude-gateway-flow-logs`, which only flow logs in this account can assume (`aws:SourceAccount`, `aws:SourceArn`) and which can write only to that log group. It also has `logs:DescribeLogGroups`, which can't be limited to one log group.

**Default security group:** managed by Terraform with no rules, so nothing that falls back to it can send or receive traffic. Default network ACLs stay at AWS defaults; security groups do the filtering.

**Outputs** read by both environment stacks through `terraform_remote_state`: `vpc_id`, `vpc_cidr`, `app_subnet_ids`, `alb_subnet_ids`, `alb_subnet_cidrs`, `data_subnet_ids`, `tgw_attachment_id`.

### Security groups

Per environment:

| Security group | Inbound | Outbound |
| - | - | - |
| `claude-gateway-<env>-alb` | TCP 443 from prefix list `pl-0082be12f935f8c02` | TCP 8080 to `claude-gateway-<env>-svc` |
| `claude-gateway-<env>-svc` | TCP 8080 from `claude-gateway-<env>-alb` | TCP 443 to `0.0.0.0/0` (Google, AWS APIs, IdP); TCP 5432 to `claude-gateway-<env>-db` |
| `claude-gateway-<env>-db` | TCP 5432 from `claude-gateway-<env>-svc` | None |

The prefix list rule counts as 10 rules (its max entries) against the 60-rules-per-group quota. `access_control.allow_cidrs` gets the same ranges from `data.aws_ec2_managed_prefix_list` on `pl-0082be12f935f8c02`.

`listen.trusted_proxies` is set to the two load balancer subnet CIDRs (`10.231.230.128/26`, `10.231.231.128/26`). Those subnets hold only the two ALBs. Production's tasks also trust Development's ALB addresses as proxies, but Development's ALB can't reach Production's tasks: `claude-gateway-prod-svc` admits only `claude-gateway-prod-alb`.

### DNS

| Record | Type | Value | Where |
| - | - | - | - |
| `claude-gateway.internal.dot.state.oh.us` | CNAME | Production ALB DNS name (output `alb_dns_name`) | State DNS, internal copy (DOTADS06 and the other domain controllers) |
| `claude-gateway-dev.internal.dot.state.oh.us` | CNAME | Development ALB DNS name | State DNS, internal copy (DOTADS06 and the other domain controllers) |
| `_<token>.claude-gateway.internal.dot.state.oh.us` | CNAME | Production ACM validation target (output `acm_validation_records`) | Public DNS, on NS11 and NS12. Keep permanently for renewals |
| `_<token>.claude-gateway-dev.internal.dot.state.oh.us` | CNAME | Development ACM validation target | Public DNS, on NS11 and NS12. Keep permanently for renewals |

No Route 53 hosted zone is created. The gateway doesn't need to resolve its own hostname. All four records were created on December 3, 2026; `docs/handoff-dns.md` has their values and how to rebuild them.

### Certificate

- `aws_acm_certificate` for the environment's hostname, `validation_method = "DNS"`, key algorithm RSA 2048 for the widest client support.
- `aws_acm_certificate_validation` waits until the validation CNAME exists. Terraform outputs the record, you create it, and the apply then completes.
- EventBridge rule on `aws.acm` events for this certificate's ARN (renewal, approaching expiration, renewal action required) → the environment's warning topic.

### Load balancer

| Setting | Value | Why |
| - | - | - |
| Scheme / IP type | `internal`, `ipv4` | Requirement 1.3 |
| Subnets | The two load balancer subnets | ALB minimum is two AZs |
| Idle timeout | 3600 s | Requirement 3.5, Anthropic example |
| `drop_invalid_header_fields` | `true` | Rejects malformed headers |
| Deletion protection | `true` | Requirement 10.5 |
| Access logs | S3 bucket `claude-gateway-<env>-alb-logs-577881328002`: SSE-S3, public access blocked, ACLs off (`BucketOwnerEnforced`), TLS-only bucket policy, log delivery allowed to `logdelivery.elasticloadbalancing.amazonaws.com` under `AWSLogs/577881328002/` only, no prefix, expiry of every object after the environment's `logs.retention_days` (30) | Requirement 9.6. Logs hold client IPs, paths, and status codes, not request bodies or auth headers |
| Cross-zone load balancing | On (ALB default) | Traffic spreads evenly across all healthy tasks, whichever AZ they're in |
| Listener | HTTPS 443, `ELBSecurityPolicy-TLS13-1-2-2021-06`, default action forward | Requirement 2.2. No port 80 listener, so no redirects (Requirement 2.4) |
| Target group | `ip` targets, HTTP 8080, health check `GET /readyz`, matcher `200`, interval 15 s, healthy 2, unhealthy 3 | Requirement 3.4 |
| Deregistration delay | 30 s | Longer than the gateway's 25-second drain (Requirement 3.7) |

An ALB streams responses without buffering, so SSE works without extra settings.

### ECS service and task

**Cluster:** `claude-gateway-<env>`, with Container Insights turned on.

**Service** `claude-gateway-<env>`:

| Setting | Value |
| - | - |
| Launch type / platform | Fargate, `LATEST` (1.4.0) |
| Desired count | `gateway.min_tasks` at creation; afterwards managed by autoscaling (Terraform ignores changes to `desired_count`) |
| Autoscaling | Application Auto Scaling between `gateway.min_tasks` and `gateway.max_tasks` from the settings file (prod 2–4, dev 1–2). Target tracking on average CPU 60% and average memory 70%, scale-in cooldown 300 s, scale-out cooldown 60 s |
| AZ placement | Fargate spreads tasks across the service's subnets; `availability_zone_rebalancing = "ENABLED"` moves tasks back after an AZ recovers |
| Deployment | `minimum_healthy_percent = 100`, `maximum_percent = 200`, circuit breaker with rollback. Capacity never drops below the running count during a deployment |
| Network | The two app subnets, `claude-gateway-<env>-svc`, `assign_public_ip = false` |
| Load balancer | target group, container `gateway`, port 8080 |
| Health check grace period | 60 s |
| `enable_execute_command` | `false` in both environments |

**Task definition** `claude-gateway-<env>`: 1024 CPU, 2048 MiB, `X86_64`/`LINUX`, `awsvpc`. Volumes `run-config`, `run-gcp`, and `tmp` are task-scoped and ephemeral.

| Container | Image | Essential | Starts after | Mounts | Purpose |
| - | - | - | - | - | - |
| `config-init` | token-refresher image, command `write-config` | No | None | `run-config` (rw), `run-gcp` (rw) | Writes `/run/gateway/gateway.yaml` from `GATEWAY_YAML` and `/run/gcp/credentials.json` from `GCP_CREDENTIALS_JSON`, then exits 0 |
| `token-refresher` | token-refresher image, command `refresh` | Yes while the Bedrock fallback is off; No while it's on | `config-init` SUCCESS | `run-gcp` (rw) | Writes a fresh JWT to `/run/gcp/token` every 15 min. Its health check fails if the token is missing or older than 30 min. While the fallback is on, a container restart policy restarts it if it exits |
| `gateway` | gateway image | Yes | `config-init` SUCCESS, then `token-refresher` HEALTHY while the fallback is off, or `token-refresher` START while it's on | `run-config` (ro), `run-gcp` (ro), `tmp` (rw) | Runs `claude gateway --config /run/gateway/gateway.yaml` on port 8080 |

How the token refresher affects the task depends on the Bedrock fallback (Requirements 5.7 and 5.16):

- **Fallback off:** the refresher is essential, and the gateway waits for it to report healthy. A refresher that can't get tokens for 30 minutes stops the task, and ECS replaces it. That fixes a hung refresher. It can't fix a policy or STS problem, but without the fallback nothing could serve requests anyway.
- **Fallback on:** the refresher is non-essential, and the gateway waits only for it to start. If AWS stops issuing tokens, the critical "Token refresh failing" alarm fires, the current Google token runs out within about an hour, Vertex AI answers `401`, and the gateway sends requests to Bedrock. Tasks keep serving, and new tasks still start. ECS doesn't restart a non-essential container on its own, so a restart policy (`restartPolicy: { enabled: true, ignoredExitCodes: [0], restartAttemptPeriod: 60 }`) restarts the refresher if it exits. `refresh-token.sh` runs each STS call under a 60-second timeout, so a hung call exits instead of stalling.
- **Starting order with the fallback on:** the refresher writes its first token as soon as it starts. The ALB sends a new task no requests until the gateway passes two health checks, which takes longer, so a normal deployment shouldn't touch Bedrock. Verification step 7 checks this.

Gateway container settings:

- Environment: `CLAUDE_CONFIG_DIR=/tmp/.claude`, `HOME=/tmp`, `NODE_EXTRA_CA_CERTS=/etc/claude/rds-global-bundle.pem`, `GOOGLE_APPLICATION_CREDENTIALS=/run/gcp/credentials.json`
- Secrets: `GATEWAY_JWT_SECRET` and `GATEWAY_JWT_SECRET_PREVIOUS` (the `current` and `previous` keys of the JWT secret), `OIDC_CLIENT_SECRET`, `GATEWAY_DB_PASSWORD`
- `readonlyRootFilesystem = true`, non-root `user`, `stopTimeout = 30`
- Entry point `claude`, named in the task definition so it doesn't depend on the image's, and command `gateway --config /run/gateway/gateway.yaml`
- Logs: `awslogs` driver to `/ecs/claude-gateway-<env>`, stream prefixes `gateway` and `token-refresher`, by image, so `config-init` logs under `token-refresher`
- The JWT and database secrets are named through the secret versions Terraform writes, so no task starts before they have values. Until the operator sets the OIDC client secret, no task can start; after setting it, the operator forces a new deployment, because the circuit breaker may have stopped the first one

Token-refresher health check: `CMD healthcheck` every 30 s, 5 s timeout, 3 retries, 60 s start period, which covers one failed first call and its retry.

All three containers run as the same non-root UID, 65532, distroless's `nonroot` user. On Fargate, a bind-mount volume takes the ownership of the matching directory in the first image that mounts it, so the token-refresher image creates `/run/gateway` and `/run/gcp` owned by that UID. The first spike task confirms this.

### Container images

Shared by both environments.

**Gateway image** (`images/gateway/`), based on Anthropic's [container image requirements](https://code.claude.com/docs/en/claude-apps-gateway-deploy):

- Base: `gcr.io/distroless/cc-debian12:nonroot`, a glibc image with no shell whose `nonroot` user is 65532, by tag, so each rebuild picks up the base's security fixes. Written December 9, 2026, ahead of Luke's Dockerfile. When his arrives, compare it with this list, and keep whichever meets it.
- `claude` binary: `linux-x64` from a pinned release, at least v2.1.295 (the newest feature this design uses), verified against the GPG-signed `manifest.json`. `build.ps1` downloads and verifies on the workstation, because a container in `docker build` doesn't trust Netskope's certificate. `Release.psm1` checks the signature with gpg (Git for Windows has it) in a throwaway keyring holding only Anthropic's key, `images/gateway/claude-code.asc`, which is committed. It accepts only that key's primary fingerprint, `31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE`, as Claude Code's setup docs publish it. The binary must then match the manifest's `linux-x64` SHA-256. A verified binary is kept in `.tools/claude-code/<version>/`, so each version downloads once (about 384 MB for 2.1.332).
- `/etc/claude/rds-global-bundle.pem`, downloaded fresh at each build.
- Non-root user. No `gateway.yaml` and nothing environment-specific in the image.
- `build.ps1` downloads the binary, verifies it, fetches the RDS bundle, builds `linux/amd64` from a folder holding only the Dockerfile, the binary, and the bundle, pushes to ECR, and prints the digest. `-NoPush` builds `claude-gateway:<version>-local` only. Both build scripts push through `images/EcrPublish.psm1`.
- The bundle is copied without `COPY --chmod`, because that would give `/etc/claude`, which the copy creates, the file's mode, without the execute bit user 65532 needs to open it. The image's `ENV` sets `CLAUDE_CONFIG_DIR`, `HOME`, and `NODE_EXTRA_CA_CERTS` as the task definition does, and its entry point is `/usr/local/bin/claude`.

**Token-refresher image** (`images/token-refresher/`):

- Base: `public.ecr.aws/aws-cli/aws-cli:<pinned 2.x>`, a version that includes `sts get-web-identity-token`.
- `write-config.sh`: writes the two files with mode 0640, then exits.
- `refresh-token.sh`: in a loop, runs `aws sts get-web-identity-token --region us-east-2 --endpoint-url https://sts.us-east-2.amazonaws.com --audience "$GCP_TOKEN_AUDIENCE" --signing-algorithm RS256 --duration-seconds 3600 --query WebIdentityToken --output text`. It writes to `token.tmp`, then renames it to `token` atomically. It sleeps 900 s after a success, retries after 60 s on failure, and logs `TOKEN_REFRESH_FAILED` on each failure.
- `healthcheck.sh`: exits 0 if `/run/gcp/token` is non-empty and less than 1800 s old.
- The image installs the scripts as the commands `write-config`, `refresh`, and `healthcheck`, which the task definition names, and they share their paths and intervals through `common.sh`. The base image's `aws` entrypoint is cleared, and the default command is `refresh`. `refresh` handles SIGTERM and exits 0, so ECS stops it at once and the restart policy doesn't restart it.

**ECR repositories** (shared, created by the bootstrap stack): `claude-gateway` and `claude-gateway-token-refresher`. Settings:

- Immutable tags and AES-256 encryption.
- **Scanning (Requirement 8.11):** the bootstrap stack turns on Amazon Inspector for ECR in this account (`aws_inspector2_enabler`, resource type `ECR`) and sets the registry scanning configuration (`aws_ecr_registry_scanning_configuration`) to `ENHANCED`. One rule applies `CONTINUOUS_SCAN` to repositories matching `claude-gateway*`. Inspector scans each image on push and rescans it whenever new vulnerability data affects it.
  - Rescanning uses Inspector's default for accounts activated after October 15, 2026, which this one was on November 24, 2026: an image is monitored for 7 days after it's pushed and for 7 days after it last ran in ECS (`rescanDuration: DAYS_7`, `pullDateRescanMode: LAST_IN_USE_AT`). Terraform has no resource for this setting, and it was left at the default rather than set to `LIFETIME`.
  - So the image each environment is running stays monitored, and a new Critical or High finding on it alerts. A stored image that hasn't run for 7 days, such as an older `prod-*` rollback image, stops being monitored and its findings close. Rolling back to one runs an image without a current scan, an accepted trade-off for a fast rollback. `promote.ps1` refuses an image whose scan has expired (Requirement 8.13), so an image that sat unused for over 7 days is rebuilt and tested before it's promoted.
  - Switching the registry to `ENHANCED` affects every ECR repository in the account. Repositories that don't match a rule aren't scanned at all. There are none today; any future repository needs its own rule.
  - No Inspector delegated administrator is set for the Organization today. If ODOT sets one later, that account may take over this setting.
- **Findings alerts (Requirement 8.12):** an EventBridge rule in the Production stack matches `aws.inspector2` "Inspector2 Finding" events with severity `CRITICAL` or `HIGH` and status `ACTIVE`, for repositories matching `claude-gateway*`, and sends them to `claude-gateway-prod-warning`. The rule lives in the Production stack because that topic and its KMS key do. The Development recipients, the platform team, are also on the Production warning list.
- **Language packages (Requirement 8.14):** neither image installs packages from a language registry. The gateway image takes a prebuilt, signature-checked binary, and the token-refresher image adds only shell scripts to the AWS CLI base image. Any future build step that does install them uses the ODOT Socket Firewall (`sfw.dot.state.oh.us`). Socket doesn't scan container images or operating system packages, so Inspector stays the image control.
- Build tags look like `<claude-version>-<yyyymmdd>-<n>`. Promotion adds a second tag, `prod-<yyyymmdd>-<n>`, to the same digest; immutable tags still allow adding a new tag to an existing image.
- Lifecycle rules:
  1. Keep the 10 most recent `prod-*` images.
  2. Keep the 20 most recent other images.

  ECR doesn't let a lower-priority rule expire an image that a higher-priority rule matched. So frequent Development builds can't push out the images Production needs for rollback.

Task definitions reference `repo@sha256:<digest>`.

### gateway.yaml

Template: `infra/modules/gateway/templates/gateway.yaml.tftpl`. Values in `<…>` come from Luke's GCP config. `$${…}` renders as a literal `${…}`, which the gateway expands at boot.

```yaml
listen:
  host: 0.0.0.0
  port: 8080
  public_url: ${public_url}           # this environment's https:// hostname
  trusted_proxies: ${jsonencode(alb_subnet_cidrs)}

access_control:
  allow_cidrs: ${jsonencode(state_cidrs)}

oidc:
  issuer: ${oidc_issuer}
  client_id: ${oidc_client_id}        # this environment's OIDC client
  client_secret: $${OIDC_CLIENT_SECRET}
  # scopes must include offline_access (or the IdP's equivalent) so the CLI can refresh
  # silently each hour (Requirement 6.7)
  # scopes, allowed_email_domains, groups_claim, userinfo_fallback: from the GCP build,
  # through the settings file's oidc section. One set to "" is left out, so the gateway's
  # default applies; the default scopes include offline_access

session:
  jwt_secret:                         # Requirement 7.5: the first signs, either verifies, so the key rotates without signing anyone out
    - $${GATEWAY_JWT_SECRET}
    - $${GATEWAY_JWT_SECRET_PREVIOUS}
  ttl_hours: 1                        # Requirement 6.6: removed users lose access within an hour

store:
  postgres_url: postgres://gateway@${db_host}:5432/claude_gateway?sslmode=verify-full
  password: $${GATEWAY_DB_PASSWORD}
  readiness_grace_seconds: 300

upstreams:
  - name: vertex-us
    provider: vertex
    region: ${vertex_region}          # us: the US multi-region endpoint (Requirements 5.1, 5.9)
    project_id: ${gcp_project_id}
    auth: {}                          # ADC → GOOGLE_APPLICATION_CREDENTIALS (external_account)
%{ if bedrock.enabled ~}
  - name: bedrock-fallback            # D11, Requirement 5.14: tried only when vertex-us fails
    provider: bedrock
    region: ${bedrock.region}         # us-east-2; built-in IDs map to us.anthropic.* profiles
    auth: {}                          # the task role, through the ECS credential endpoint
%{ endif ~}

# Requirements 5.8 and 5.10: only Claude 4.7 and later, which the us endpoint serves.
# Any other model gets 400 "not in the operator's model allowlist".
auto_include_builtin_models: false
models:
%{ for id in models.allowed ~}
  - id: ${id}                         # built-in IDs, so each upstream gets its provider's default ID. If boot
                                      # rejects an entry without upstream_model, map vertex-us to the same ID
%{ endfor ~}

${managed_block}                      # managed.policies etc., copied from the GCP build, with:
                                      # - any model older than 4.7 replaced (Requirement 5.11)
                                      # - a match: {} catch-all, added if the GCP build has none and then
                                      #   holding only these keys (Requirements 5.12, 5.13), with
                                      #   enforceAvailableModels: true (Requirement 5.10). No model key:
                                      #   every policy would inherit it, including one whose list leaves
                                      #   out Opus. Sessions start on ANTHROPIC_DEFAULT_OPUS_MODEL instead,
                                      #   or inside the policy's list when that excludes it
                                      # - in every policy's env: ANTHROPIC_DEFAULT_OPUS_MODEL,
                                      #   ANTHROPIC_DEFAULT_SONNET_MODEL, and ANTHROPIC_DEFAULT_HAIKU_MODEL
                                      #   from models.default_*, except where the policy sets its own,
                                      #   under the key the file uses (code, cli, or settings), and OTEL_LOG_USER_PROMPTS,
                                      #   OTEL_LOG_ASSISTANT_RESPONSES, OTEL_LOG_TOOL_DETAILS,
                                      #   OTEL_LOG_TOOL_CONTENT, and OTEL_LOG_RAW_API_BODIES set to "0"
                                      #   (Requirement 9.8)

# No admin: block, so the gateway enforces no spend limits (Requirement 12.4)
```

The password goes in `store.password`, not in the URL. Following Anthropic's note, no `sslrootcert` parameter is added to the URL; the RDS CA comes from `NODE_EXTRA_CA_CERTS`.

Google credential file, `infra/modules/gateway/templates/gcp-credentials.json.tftpl` (contains no secrets):

```json
{
  "universe_domain": "googleapis.com",
  "type": "external_account",
  "audience": "//iam.googleapis.com/projects/${gcp_project_number}/locations/global/workloadIdentityPools/${wif_pool_id}/providers/${wif_provider_id}",
  "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
  "token_url": "https://sts.googleapis.com/v1/token",
  "service_account_impersonation_url": "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/${gcp_service_account_email}:generateAccessToken",
  "credential_source": { "file": "/run/gcp/token", "format": { "type": "text" } }
}
```

The AWS token audience (`GCP_TOKEN_AUDIENCE`) defaults to `https://iam.googleapis.com/projects/<number>/locations/global/workloadIdentityPools/<pool>/providers/<provider>`, the form Google's docs give for the `aud` claim. The spike confirms Google accepts it.

### Database

| Setting | Value |
| - | - |
| Engine | RDS for PostgreSQL 18, the RDS default in us-east-2 (18.3 on November 23, 2026), parameter group family `postgres18`. Terraform pins the major version only, so minor upgrades apply in the maintenance window. Both `db.t4g.small` and `db.t4g.micro` are orderable with Multi-AZ and gp3 in all three AZs. Same version in both environments |
| Class / storage | Production `db.t4g.small` (see [D6](#d6-production-availability-24-tasks-across-azs-multi-az-rds)), Development `db.t4g.micro`. gp3 20 GiB, storage autoscaling to 100 GiB |
| Availability | Production: Multi-AZ DB instance, synchronous standby, automatic failover. Development: Single-AZ |
| Placement | Instance identifier `claude-gateway-<env>`, so its log groups are `/aws/rds/instance/claude-gateway-<env>/*`, which the key policy names. Subnet group `claude-gateway-<env>` from the two data subnets, `publicly_accessible = false` |
| Parameter group | `rds.force_ssl = 1`, `log_min_duration_statement = 1000` (log queries slower than 1 s) |
| Protection | `storage_encrypted` with the environment's KMS key, point-in-time recovery, backups 14 days (prod) or 7 days (dev), `deletion_protection = true`, final snapshot on delete, `copy_tags_to_snapshot` |
| Maintenance | `auto_minor_version_upgrade = true`. Windows from the [D9](#d9-two-environments-in-one-account) table, so Development gets maintenance first each week. Backup window 05:00–06:00 UTC. Multi-AZ applies most maintenance to the standby first, then fails over |
| Monitoring | Database Insights Standard mode (PostgreSQL has no instance-class restriction) in both, with its free 7 days of Performance Insights, encrypted with the environment's key. Enhanced Monitoring at 60 s in Production, through role `claude-gateway-<env>-rds-monitoring` (trusted only by `monitoring.rds.amazonaws.com` in this account, with `AmazonRDSEnhancedMonitoringRole`), which exists only while the interval isn't 0. `postgresql` and `upgrade` logs exported to CloudWatch Logs groups `/aws/rds/instance/claude-gateway-<env>/postgresql` and `/upgrade`, which Terraform creates before the instance, with `logs.retention_days` and the environment's key |
| Credentials | Master user `gateway`, database `claude_gateway`. Password from an ephemeral `random_password` (40 letters and digits, because `gateway.yaml` takes it from an environment variable), sent with `password_wo`, and written to Secrets Manager with `secret_string_wo`, so it never enters Terraform state. Rotate by incrementing `database.credential_generation` (runbook) |

The gateway uses the master user, as in Anthropic's example. It needs DDL rights, and each instance holds only this one database. A separate non-master role would need a Postgres provider with network access to RDS, which the admin workstation doesn't have.

Connection budget, with the default pool of 5 per task:

| Environment | Most tasks at once (maximum + deployment surge) | Connections needed | Available (approximate, from instance memory) |
| - | - | - | - |
| Production | 4 + 4 | 40 | about 180 (`db.t4g.small`) |
| Development | 2 + 2 | 20 | about 80 (`db.t4g.micro`) |

The module checks this budget before it plans the database. PostgreSQL's default `max_connections` is `LEAST(DBInstanceClassMemory/9531392, 5000)`, where `DBInstanceClassMemory` is the class's memory less what RDS reserves ([Quotas and constraints for Amazon RDS](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/CHAP_Limits.html#RDS_Limits.MaxConnections)). `rds.tf` holds conservative values for the classes this design names (`db.t4g.micro` 80, `db.t4g.small` 180, `db.t4g.medium` 400, `db.m7g.large` 800), and a plan fails when `(max_tasks × 2) × 5` exceeds the class's value, or the class isn't listed.

### Secrets

| Secret | Value source | Rotation |
| - | - | - |
| `claude-gateway-<env>/jwt-secret` | JSON with two keys, `current` and `previous`, each a separate ephemeral `random_password` (48 letters and digits, about 285 bits, for the same reason as the database password), written once with `secret_string_wo` at version 1. The task definition injects each key on its own, as `GATEWAY_JWT_SECRET` and `GATEWAY_JWT_SECRET_PREVIOUS`, and `gateway.yaml` lists them in that order: the gateway signs with the first and accepts either. Until the first rotation, `previous` signs nothing | Runbook: add the new key as `previous`, swap the two, wait `ttl_hours`, replace the old key in `previous`. A new deployment follows each change |
| `claude-gateway-<env>/oidc-client-secret` | Created empty by Terraform. The operator types it at a hidden prompt and sets it with `aws secretsmanager put-secret-value`, so it's never saved to a file (runbook: OIDC client secret) | When the IdP secret is rotated |
| `claude-gateway-<env>/db-password` | Same ephemeral value and version as the RDS `password_wo`, written after the instance, so a failed database apply can't leave the secret with a password the database never had | Runbook: bump the version, apply, force a new deployment |

All three use the environment's KMS key and a 7-day recovery window. Each environment generates its own values, so no secret is shared. Terraform state holds only ARNs.

### IAM

**Task execution role** `claude-gateway-<env>-exec`, trusted by `ecs-tasks.amazonaws.com` with `aws:SourceAccount = 577881328002`:

- `ecr:GetAuthorizationToken` on `*`, plus `ecr:BatchGetImage` and `ecr:GetDownloadUrlForLayer` on the two shared repository ARNs
- `logs:CreateLogStream` and `logs:PutLogEvents` on the environment's log group ARN and its streams (`<ARN>:*`)
- `secretsmanager:GetSecretValue` on the environment's three secret ARNs, taken from the secrets themselves, so each carries its own random suffix
- `kms:Decrypt` on the environment's KMS key, with the condition `kms:ViaService = secretsmanager.us-east-2.amazonaws.com`

**Task role** `claude-gateway-<env>-task` (fixed name, because the GCP trust condition uses its ARN), with the same trust plus `aws:SourceArn` like `arn:aws:ecs:us-east-2:577881328002:*`:

```json
{
  "Effect": "Allow",
  "Action": "sts:GetWebIdentityToken",
  "Resource": "*",
  "Condition": {
    "ForAllValues:StringEquals": { "sts:IdentityTokenAudience": "<this environment's GCP_TOKEN_AUDIENCE>" },
    "Null": { "sts:IdentityTokenAudience": "false" },
    "NumericLessThanEquals": { "sts:DurationSeconds": 3600 },
    "StringEquals": { "sts:SigningAlgorithm": "RS256" }
  }
}
```

**Task role, Bedrock fallback:** added only while the environment's `bedrock.enabled` is `true` (Requirements 5.14 and 5.15):

```json
[
  {
    "Effect": "Allow",
    "Action": ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"],
    "Resource": [
      "arn:aws:bedrock:us-east-2:577881328002:inference-profile/us.anthropic.*",
      "arn:aws:bedrock:us-*::foundation-model/anthropic.*"
    ]
  },
  {
    "Effect": "Allow",
    "Action": "bedrock:CountTokens",
    "Resource": "arn:aws:bedrock:us-*::foundation-model/anthropic.*"
  }
]
```

The inference-profile ARN is in `bedrock.region`, where the gateway calls Bedrock, which is `us-east-2` today. The foundation-model ARNs are limited to US regions, the ones a `us.anthropic.*` profile routes to. The gateway uses the free `CountTokens` call to count the input of a request the client abandoned. Without it, the gateway sends a one-token request instead.

**Account setting (shared):** outbound federation was turned on with the AWS CLI on November 23, 2026, so the GCP team could have the issuer URL early. The bootstrap stack adopts it rather than creating it:

```hcl
import {
  to = aws_iam_outbound_web_identity_federation.this
  id = "577881328002"
}

resource "aws_iam_outbound_web_identity_federation" "this" {
  lifecycle { prevent_destroy = true }   # destroying this resource turns federation off for the whole account
}
```

The first bootstrap plan must show an import and no changes. The issuer URL, the resource's `issuer_identifier`, is a bootstrap output.

**Audit trail:** the account's existing multi-region trail, `DASOIT-Cloudtrail`, logs all read and write management events to the Control Tower log bucket. It records every Terraform apply, deployment, and secret read for both environments (Requirement 8.5), so this project creates no trail.

**KMS key policy** (`alias/claude-gateway-<env>`): account root as key administrator (so IAM policies apply); the CloudWatch Logs service principal for `logs.us-east-2.amazonaws.com`, limited by encryption context (`kms:EncryptionContext:aws:logs:arn`) to the environment's log groups, `/ecs/claude-gateway-<env>` and `/aws/rds/instance/claude-gateway-<env>/*`; `cloudwatch.amazonaws.com`, `events.amazonaws.com`, and `events.rds.amazonaws.com` for `kms:GenerateDataKey*` and `kms:Decrypt`, so alarms, EventBridge rules, and RDS event subscriptions can publish to the environment's encrypted SNS topics ([SNS docs](https://docs.aws.amazon.com/sns/latest/dg/sns-key-management.html#compatibility-with-aws-services); without its principal, a service's messages to an encrypted topic are dropped). RDS and Secrets Manager use the key through grants they create.

### Egress

Destinations the tasks reach from the app subnets, the same for both environments. Everything except the S3 layer bucket goes through the Transit Gateway to the shared services VPC. DOT Netops confirmed nothing blocks Google or the IdP; the list is kept for troubleshooting and in case filtering is added later.

| Host | Port | Used by | When |
| - | - | - | - |
| `sts.us-east-2.amazonaws.com` | 443 | token-refresher | Every 15 min |
| `sts.googleapis.com` | 443 | gateway | About hourly (token exchange) |
| `iamcredentials.googleapis.com` | 443 | gateway | About hourly (service account impersonation) |
| `aiplatform.us.rep.googleapis.com` (the `us` endpoint) | 443 | gateway | Every inference request |
| `bedrock-runtime.us-east-2.amazonaws.com` | 443 | gateway | Only while Vertex AI fails, if the Bedrock fallback is on |
| IdP discovery, JWKS, token, and userinfo hosts (from `oidc.issuer`) | 443 | gateway | Boot and each sign-in or refresh |
| `api.ecr.us-east-2.amazonaws.com`, `577881328002.dkr.ecr.us-east-2.amazonaws.com` | 443 | Fargate agent | Task start |
| `prod-us-east-2-starport-layer-bucket.s3.us-east-2.amazonaws.com` | 443 | Fargate agent | Task start, through the S3 gateway endpoint (stays inside AWS) |
| `secretsmanager.us-east-2.amazonaws.com` | 443 | Fargate agent | Task start |
| `logs.us-east-2.amazonaws.com` | 443 | Fargate agent | Continuous |

Google sees requests from the shared services VPC's public IPs, which verification step 1 measures. If the GCP project uses VPC Service Controls, those IPs or the federated identities need an access level (G2).

### Observability

- Log groups `/ecs/claude-gateway-<env>` and the RDS log groups, retention from `logs.retention_days` in the settings file (30 days in both environments), encrypted with the environment's KMS key.
- SNS topics, encrypted with the environment's KMS key, with email subscriptions:
  - `claude-gateway-<env>-critical` (`alerts.critical_emails` in [`config/settings.yaml`](#settings-file)): service-down conditions.
  - `claude-gateway-<env>-warning` (`alerts.warning_emails`): degraded conditions and notices.
  - Each topic's access policy replaces SNS's default, which lets no AWS service publish. The account's IAM policies manage the topic, and only three services may publish to it, each only from this environment, in this account: CloudWatch alarms named `claude-gateway-<env>-*`, EventBridge rules named `claude-gateway-<env>-*`, and the database `claude-gateway-<env>` ([EventBridge](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-use-resource-based.html#eb-sns-permissions) and [RDS](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_Events.GrantingPermissions.html) docs). Every alarm and rule in the environment stack is named with that prefix.
  - Today every list in both environments is one address, `matthew.rogers@dot.ohio.gov` (decided November 23, 2026). AWS emails each new address a confirmation link, and alerts reach it only after the link is clicked. Changing recipients means editing the settings file and applying each environment.
- Alarms (both environments; thresholds that depend on task counts use the environment's values):

| Alarm | Metric | Threshold | Topic |
| - | - | - | - |
| No healthy targets | `AWS/ApplicationELB` `HealthyHostCount` (Minimum) | < 1 for 2 × 1 min | critical |
| Below minimum healthy | `HealthyHostCount` (Minimum) | < `gateway.min_tasks` for 5 min | warning |
| No healthy task in a zone (one per load balancer zone, only where `gateway.min_tasks` is 2 or more, Requirement 9.13) | `HealthyHostCount` (Minimum) with the `AvailabilityZone` dimension, which counts the targets in that zone even with cross-zone load balancing on (seen December 8, 2026) | < 1 for 15 min | warning. ELB removes a zone's load balancer node about 2 hours after the zone's last target is gone, and losing the other zone then stops the service (Requirement 1.7) |
| ALB 5xx | `HTTPCode_ELB_5XX_Count` (Sum) | ≥ 10 in 5 min | critical |
| Gateway 5xx | `HTTPCode_Target_5XX_Count` (Sum) | ≥ 20 in 5 min | warning |
| Tasks below minimum | `ECS/ContainerInsights` `RunningTaskCount` | < `gateway.min_tasks` for 5 min | warning |
| At scaling maximum | `RunningTaskCount` | = `gateway.max_tasks` for 30 min | warning (time to raise the maximum) |
| Upstream request limit reached | Metric filter for `client requests are open` | ≥ 1 in 5 min | warning |
| Token refresh failing | Metric filter `TOKEN_REFRESH_FAILED` on the log group. A metric filter can't be limited to a log stream, and only the token refresher logs this | ≥ 2 in 15 min | critical |
| Google token warning | Metric filter for `Google issued an access token that expires in` | ≥ 1 in 15 min | warning |
| Bedrock fallback used (only while it's enabled, Requirement 9.11) | Metric filter for requests the gateway's log attributes to upstream `bedrock-fallback`. The exact pattern is taken from the Development failover test | ≥ 1 in 5 min, missing data treated as not breaching | warning (Vertex AI is failing, and spend is on the AWS bill). The alarm also notifies the warning topic when it returns to OK, which means Vertex AI is serving again |
| RDS CPU | `CPUUtilization` | > 80% for 15 min | warning |
| RDS storage | `FreeStorageSpace` | < 5 GiB | warning |
| RDS connections | `DatabaseConnections` | > 60% of the instance's `max_connections` | warning |
| RDS memory | `FreeableMemory` | < 10% of instance memory for 15 min | warning |

- How the alarms read the table (decided December 1, 2026):
  - "For N min" is N one-minute periods, all breaching, so one dip doesn't fire. "≥ X in N min" is one N-minute sum. RDS storage and connections, which give no window, use 5 one-minute periods.
  - Missing data: the 5xx and log-based alarms treat it as not breaching, because those metrics are published only when there's something to count. The healthy-target, per-zone, and below-minimum task alarms treat it as breaching, because no data there means no service. The at-maximum alarm treats it as not breaching, and the RDS alarms use CloudWatch's default.
  - Only the Bedrock fallback alarm notifies when it returns to OK.
  - The connection and memory thresholds come from each instance class's approximate connections and memory, the table in `rds.tf` that the connection budget also uses.
  - The log-based alarms count into the metric namespace `claude-gateway/<env>`. Until task 15.3 takes the real pattern from the Development failover test, the Bedrock fallback alarm's pattern is the placeholder `{ $.upstream = "bedrock-fallback" }`, which matches only a JSON log line that names the upstream.

- Event notifications:
  - RDS event subscription for the instance's `failover`, `failure`, `low storage`, `maintenance`, and `notification` categories → warning (failure → critical).
  - EventBridge rule for ECS `SERVICE_DEPLOYMENT_FAILED` on the environment's service → critical.
  - Production only: EventBridge rule for Inspector Critical and High findings on the `claude-gateway*` repositories → warning ([Container images](#container-images)).
  - The ACM EventBridge rule from [Certificate](#certificate) → warning.
- A CloudWatch dashboard `claude-gateway-<env>` shows request count, 5xx, healthy targets, running tasks, CPU and memory, and RDS CPU, connections, and storage.
- **No content in logs (Requirements 9.7–9.10).** Nothing this project runs records prompt, response, or tool content:
  - The gateway's audit events carry identity and request metadata only. Successful sign-ins carry `sub`, `email`, and `client_ip`; `inference` events carry the upstream and the response status. Operational logs stay at the default `info` level. At `debug` they add claim names, never claim values.
  - ALB access logs record client IPs, paths, and status codes, never request bodies.
  - No OTLP telemetry destination is configured (Requirement 9.5). If one is added, it gets metrics and metadata only.
  - Every managed settings policy sets Claude Code's five content-logging variables to `"0"`. Managed settings take precedence over user and project settings, so a developer can't turn content capture on through their own settings files for sessions that go through the gateway.
  - These logs still contain each developer's email and IP address. They're kept 30 days, and anyone with `AdministratorAccess` or `ReadOnlyPlusLogs` can read them.

### Terraform layout

```
infra/
  bootstrap/                    # shared; applied once; local state, then migrated to S3
    backend.tf                  # added after the first apply; state key claude-gateway/bootstrap.tfstate
    versions.tf                 # terraform >= 1.11, aws ~> 6.x
    main.tf                     # S3 state bucket (versioned, SSE, public access block, TLS-only policy)
                                # ECR repos + lifecycle rules
                                # Inspector for ECR + enhanced continuous registry scanning
                                # aws_iam_outbound_web_identity_federation (imported, prevent_destroy)
    outputs.tf                  # state bucket, repo URLs, outbound_issuer_url
  network/                      # shared; applied once after bootstrap; state key claude-gateway/network.tfstate
    backend.tf  providers.tf  versions.tf  settings.tf      # settings.tf reads config/settings.yaml
    vpc.tf                      # VPC, subnets, route tables, default security group
    tgw.tf                      # Transit Gateway VPC attachment
    endpoints.tf                # S3 gateway endpoint and policy
    dns.tf                      # Resolver rule and Route 53 Profile associations
    flow_logs.tf  outputs.tf
  modules/
    gateway/                    # everything one environment needs
      variables.tf  outputs.tf  versions.tf
      settings.tf               # every settings lookup, and which null settings each resource refuses
      data.tf                   # prefix list, caller identity
      kms.tf  security_groups.tf  acm.tf  alb.tf  alb_logs.tf  rds.tf  secrets.tf
      iam.tf  ecs.tf  autoscaling.tf  monitoring.tf  dashboard.tf
      templates/gateway.yaml.tftpl  templates/gcp-credentials.json.tftpl
  envs/
    dev/   backend.tf  providers.tf  main.tf  outputs.tf   # state key claude-gateway/dev.tfstate; main.tf reads the network remote state
    prod/  backend.tf  providers.tf  main.tf  outputs.tf   # state key claude-gateway/prod.tfstate; outputs.tf passes on the module's outputs
config/
  settings.yaml     # every non-secret setting, for all stacks and both environments
  validate.ps1      # checks settings.yaml and lists values still pending
  validate/main.tf  # the Terraform checks validate.ps1 runs
images/
  gateway/          Dockerfile  build.ps1
  token-refresher/  Dockerfile  write-config.sh  refresh-token.sh  healthcheck.sh  common.sh  build.ps1
  promote.ps1       # checks Inspector findings, then adds the prod-* tag to a tested digest
docs/
  handoff-gcp.md  handoff-idp.md  handoff-dns.md  handoff-netops.md
  developer-setup.md  runbook.md
```

- Providers: `hashicorp/aws ~> 6.x` (for `aws_iam_outbound_web_identity_federation` and write-only arguments) and `hashicorp/random ~> 3.7` (ephemeral `random_password`). Terraform ≥ 1.11. The workstation has 1.17.3 (December 7, 2026).
- Runs from the admin workstation with an SSO profile for `577881328002` / `AdministratorAccess`.
- Apply order: `bootstrap` → `network` → DOT Netops routing → `envs/dev` → `envs/prod`.
- Every setting comes from [`config/settings.yaml`](#settings-file). There are no `.tfvars` files.
- The gateway module's inputs are the environment name, that environment's section of the settings file, the shared sections it needs (`project`, for its name, `aws`, `netops`, `gcp`, and `oidc`), and the network stack's outputs (`vpc_id`, `app_subnet_ids`, `alb_subnet_ids`, `alb_subnet_cidrs`, `data_subnet_ids`), which the environment root reads from the network stack's remote state. The root sets `project.tags` through the provider's `default_tags`, so the module doesn't take them. The module declares typed variables, so a wrong type or a missing key stops `terraform plan` with a clear message. A `null` value passes the types; each resource that needs one refuses it with a precondition that names the setting, so a targeted apply of resources that need no undecided value still works. The gateway's `managed` policy block, copied from the GCP build, will be a separate file next to the settings file when Luke shares it (G8): `config/managed-settings.yaml`. The root passes it decoded as the module's `managed_settings` input, `null` until the file exists, and the task definition refuses to plan while it's `null`.
- Module outputs: `alb_dns_name`, `acm_validation_records`, `task_role_arn`, `oidc_secret_arn`.
- Both environments use the module by relative path. Once the code is in a Git repository, Production can pin the module to a release tag so that a module change reaches Production only when its tag is bumped.

### Settings file

`config/settings.yaml` holds every non-secret setting the project uses, in one place (Requirement 10.6):

| Section | Contents | Read by |
| - | - | - |
| `project` | Name and the shared tags (`Project`, `Owner`, `ManagedBy`) | All stacks |
| `aws` | Account, region, SSO profile name, state bucket | All stacks |
| `netops` | Transit Gateway, state network prefix list, Resolver rules, Route 53 Profile (referenced, never changed) | `network`, environments |
| `network` | VPC CIDR, AZ IDs, subnet CIDRs per tier, flow log retention | `network` |
| `images` | Pinned Claude Code version and AWS CLI image tag | `build.ps1` scripts |
| `gcp`, `oidc` | Workload identity pool, pool project number, identity provider issuer, and the sign-in settings copied from the GCP build (`scopes`, `allowed_email_domains`, `groups_claim`, `userinfo_fallback`; `""` where it sets none) | Environments |
| `environments.prod`, `environments.dev` | Hostname, task counts and size, session length, image digests, database settings (including `credential_generation`, the password rotation count), log retention, alert addresses and whether Inspector findings alert (`alerts.inspector_findings`), OIDC client ID, Vertex AI project, provider, service account, and region, the allowed and default models, and the Bedrock fallback switch and region | That environment's stack only |

How it works:

- Each root stack decodes the file once, for example `local.settings = yamldecode(file("${path.root}/../../../config/settings.yaml"))` in `infra/envs/prod`, and passes only the sections it needs.
- An environment stack reads only its own section under `environments`, so editing Development's settings can't change Production's plan.
- `null` means "not decided yet", and the comment next to it names the open question that decides it. A stack refuses to apply while a value it needs is `null`. `""` means "deliberately none".
- No secrets go in the file. `config/validate.ps1` fails on any key that looks like one.
- `config/validate.ps1` checks the file with Terraform's YAML parser, the same one the stacks use. It confirms that CIDR blocks are valid, nested, and don't overlap; that there are exactly two AZ IDs; that hostnames and alert addresses are well formed; that the task counts, session length, and log retention are allowed values; that `database.credential_generation` is a whole number of at least 1 and `alerts.inspector_findings` is `true` or `false`; that Production keeps at least 2 tasks and a Multi-AZ database; that `vertex_region` is `us`, never `global`; that every model in `models` is Claude 4.7 or later, in a recognized ID form, and that each default model is in `models.allowed`; that `bedrock.enabled` is `true` or `false`, with a US `bedrock.region` when it's `true`; that each `oidc` sign-in setting is `null`, `""`, or well formed, with `scopes` including `openid` and `offline_access` and `allowed_email_domains` bare domains; that `project.tags` has exactly `Project`, `Owner`, and `ManagedBy`; and that image digests are `null` or `sha256:` digests. Once `config/managed-settings.yaml` exists (task 11), it also checks that every `availableModels`, `model`, and `ANTHROPIC_DEFAULT_*_MODEL` value in its policies is Claude 4.7 or later, or the alias `opus`, `sonnet`, `haiku`, or `fable`; that its last policy, and only that one, is a `match: {}` catch-all, because the gateway uses the first policy a developer matches; and that the catch-all sets `enforceAvailableModels: true`. `config/managed-settings.gcp-build.yaml` holds the GCP build's managed block, copied unchanged. When it has no catch-all, the added one may set only `enforceAvailableModels` and, in `env`, the `ANTHROPIC_DEFAULT_*_MODEL` and `OTEL_LOG_*` values (Requirement 5.13). It then lists every value still `null`, and `managed-settings.yaml` while it doesn't exist. Run it after every edit and before every `terraform plan`.

### Terraform state

No state bucket exists, so the bootstrap stack creates `claude-gateway-tfstate-577881328002`:

| Setting | Value |
| - | - |
| Versioning | On. Noncurrent state versions are kept 90 days, so an earlier state can be recovered after a bad apply |
| Encryption | SSE-S3 default encryption. State holds no secrets, because passwords use write-only arguments |
| Access | All four Block Public Access settings on; Object Ownership `BucketOwnerEnforced`; bucket policy denies requests without TLS (`aws:SecureTransport = false`) |
| Deletion | `prevent_destroy = true` in Terraform and no `force_destroy`, so the bucket can't be deleted by an apply |
| Locking | S3-native lock files (`use_lockfile = true`). No DynamoDB table is needed |
| State keys | `claude-gateway/bootstrap.tfstate`, `claude-gateway/network.tfstate`, `claude-gateway/dev.tfstate`, `claude-gateway/prod.tfstate` |

The bootstrap stack can't store its state in a bucket that doesn't exist yet. Its first apply uses local state; `terraform init -migrate-state` then moves that state into the new bucket, and the local copy is deleted.

### Tags

Every root stack (`bootstrap`, `network`, `envs/dev`, `envs/prod`) sets these through the AWS provider's `default_tags`, so every taggable resource gets them without per-resource code:

| Key | Value | Purpose |
| - | - | - |
| `Project` | `claude-gateway` | Groups all of this project's resources in the console and in cost reports |
| `Environment` | `prod`, `dev`, or `shared` (bootstrap and network resources) | Separates the environments in reports and searches |
| `Owner` | `odot-platform-team`, the value this account's other resources use | Who to contact about a resource |
| `ManagedBy` | `terraform` | Warns people not to change the resource in the console |
| `TerraformStack` | `bootstrap`, `network`, `envs/dev`, or `envs/prod` | Says which state file manages the resource |

- `Project`, `Owner`, and `ManagedBy` come from `project.tags` in the settings file, and `config/validate.ps1` rejects any other set of keys there. There's no `CostCenter` tag: no one bills AWS costs back, and `Project` already separates this project's costs.
- Resources also get a `Name` tag, for example `claude-gateway-prod-alb`.
- Tags reach places that don't inherit them automatically: the ECS service sets `propagate_tags = "SERVICE"` and `enable_ecs_managed_tags = true`, so running tasks carry the tags; RDS sets `copy_tags_to_snapshot`.
- To break costs down by these tags in Cost Explorer, someone with billing access activates `Project` and `Environment` as cost allocation tags. In an AWS Organization this is done in the management account.

## Release process

Every change reaches Development first (Requirement 13.4–13.5).

```mermaid
flowchart LR
  B["Build images<br/>build.ps1 → ECR<br/>(digest)"] --> D["Apply to Development<br/>settings.yaml dev digest ← digest"]
  D --> V["Verify in Development<br/>steps 4–10"]
  V -- pass --> P["Promote<br/>promote.ps1 checks findings, adds prod-* tag<br/>settings.yaml prod digest ← same digest"]
  P --> A["Apply to Production<br/>reviewed plan"]
  A --> S["Smoke test Production<br/>steps 4–7"]
  V -- fail --> F["Fix and rebuild"]
```

1. **Build:** run `build.ps1` for the changed image. It pushes with a build tag and prints the digest.
2. **Development:** set the digest in `environments.dev.gateway` in `config/settings.yaml`, run `config/validate.ps1`, then run `terraform plan` in `infra/envs/dev`, review it, and apply. If the new tasks don't become healthy, the circuit breaker rolls back.
3. **Verify:** run [verification](#verification) steps 4–10 against Development.
4. **Promote:** run `promote.ps1` with the tested digest. It first confirms that Inspector has finished scanning the image and is still monitoring it (scan status `ACTIVE`; an expired image's findings are closed, so it's refused and rebuilt), then lists its active Critical and High findings (`aws inspector2 list-findings`, filtered by image hash and severity). It stops if any remain, unless each finding ID is passed with `-AcceptFinding` and `CHANGELOG.md` has a matching exception entry with the reason and an expiry date (Requirement 8.13). Otherwise it adds the `prod-*` tag, unless the digest already has one. Then set the same digest in `environments.prod.gateway` in `config/settings.yaml` and run `config/validate.ps1`.
5. **Production:** run `terraform plan` and confirm it changes only the expected items, then apply. Deployments are rolling with no capacity drop.
6. **Smoke test:** run verification steps 4–7 against Production.
7. **Rollback:** set the previous digest in `environments.prod.gateway` and apply. Git history of `config/settings.yaml` shows every earlier digest. A failed deployment already rolls back on its own.

Settings-only changes (in `config/settings.yaml`) and module code changes follow steps 2–6 without a build. A settings change goes into the Development section first, then the same change into the Production section once Development passes.

## Handoffs to other teams

### GCP team (`docs/handoff-gcp.md`)

The handoff document carries the open GCP questions from the requirements (G1–G4, G8, and G9), the values below, and the commands. The issuer URL is `https://a13f4a62-0824-49a9-9611-a9e1aeefcd79.tokens.sts.global.api.aws`; it's fixed for this account and is also a bootstrap output.

| Value | Production | Development |
| - | - | - |
| AWS task role (federation subject) | `arn:aws:iam::577881328002:role/claude-gateway-prod-task` | `arn:aws:iam::577881328002:role/claude-gateway-dev-task` |
| Workload identity provider ID | `claude-gateway-prod` | `claude-gateway-dev` |
| Service account | Existing Vertex service account | New service account, for example `claude-gateway-dev@<project>.iam.gserviceaccount.com` (G3) |
| Vertex AI endpoint and models | `us` multi-region only, Claude 4.7 and later only (G4) | Same as Production |

Commands, run once per environment with `ENV`, `SA_EMAIL`, and `PROJECT_ID` set for that environment:

```bash
# Once: the pool (in the project that will hold the providers)
gcloud iam workload-identity-pools create aws-dot-web-internal \
  --project="$PROJECT_ID" --location=global --display-name="AWS DOT-Web-Internal"

# Per environment: ENV=prod or ENV=dev
gcloud iam workload-identity-pools providers create-oidc "claude-gateway-${ENV}" \
  --project="$PROJECT_ID" --location=global --workload-identity-pool=aws-dot-web-internal \
  --issuer-uri="https://a13f4a62-0824-49a9-9611-a9e1aeefcd79.tokens.sts.global.api.aws" \
  --attribute-mapping="google.subject=assertion.sub" \
  --attribute-condition="assertion.sub == 'arn:aws:iam::577881328002:role/claude-gateway-${ENV}-task'"

gcloud iam service-accounts add-iam-policy-binding "$SA_EMAIL" \
  --project="$PROJECT_ID" --role=roles/iam.workloadIdentityUser \
  --member="principal://iam.googleapis.com/projects/<PROJECT_NUMBER>/locations/global/workloadIdentityPools/aws-dot-web-internal/subject/arn:aws:iam::577881328002:role/claude-gateway-${ENV}-task"
```

The GCP team also needs to check:

- Each service account has `roles/aiplatform.user` on its Vertex AI project.
- The `sts.googleapis.com`, `iamcredentials.googleapis.com`, and `aiplatform.googleapis.com` APIs are enabled.
- If the org policy `constraints/iam.workloadIdentityPoolProviders` is set, it lists this account's exact issuer URL before the providers are created. `https://sts.amazonaws.com` doesn't cover it (G2).
- VPC Service Controls, if they're on, allow the shared services VPC's egress IPs (measured by verification step 1) or these identities (G2).
- The Claude models the gateway offers, all 4.7 or later, are enabled on the `us` endpoint (G4). The design assumes Google's published default quotas there.

### IdP owners (`docs/handoff-idp.md`)

- Production: confirm the existing registration's redirect URI is `https://claude-gateway.internal.dot.state.oh.us/oauth/callback`, and report which users and groups the registration is assigned to. Production keeps that assignment unchanged (Requirement 6.9), and the answer is recorded in the requirements before go-live.
- Development: a new OIDC web registration with redirect URI `https://claude-gateway-dev.internal.dot.state.oh.us/oauth/callback`, the same scopes and group claims as Production, assigned only to the platform team and named testers (G9).
- Both client secrets go directly into each environment's `oidc-client-secret` in Secrets Manager. They're never sent by email, chat, ticket, or file. The IdP administrators have no AWS access, and the secret exists only after the environment's first apply, so each one is handed over on an unrecorded call: the administrator generates the client secret and shows it once, and the operator enters it into Secrets Manager. Production gets a new client secret on its existing registration, so the GCP build's secret and the AWS gateway's can each be revoked without affecting the other. Development's registration is created without a secret, which is generated at handover.
- The GCP handoff asks who administers the registrations (G9), and this document goes to them once the GCP team names them.

### DNS (`docs/handoff-dns.md`)

`dot.state.oh.us` has an internal copy, on the AD DNS servers such as DOTADS06, and a separate public copy, on NS11 and NS12 (`ns1` and `ns12.dot.state.oh.us`). The two validation records from [DNS](#dns) go in the public copy, because ACM checks them from the internet, and the two hostname CNAMEs go in the internal copy only. The document gives step-by-step instructions for each, plus how to check them: `nslookup <hostname>` from a state machine returns only `10.x`, `172.16–31.x`, or `192.168.x` addresses, and Google's public DNS over HTTPS returns each validation record, because the workstation can't query NS11 or NS12 directly. Each certificate can be requested early, with a targeted apply of only `aws_acm_certificate.this`, so its validation record is published before the environment is deployed. ACM renews only certificates attached to a service, and public certificates last 198 days, so each load balancer can also be created early, with a targeted apply that needs no GCP or IdP value. That attaches its certificate and gives its hostname CNAME a value. Both were created this way on December 3, 2026.

### DOT Netops (`docs/handoff-netops.md`)

Netops request N3 from the requirements, sent after the network stack is applied. It's the only thing this project needs from Netops; the other questions were answered from the RAM share and network tests.

| Item | Value |
| - | - |
| Attachment | `claude-gateway`, ID from network output `tgw_attachment_id`, account `577881328002`, VPC `10.231.230.0/23` |
| Attachment subnets | `10.231.230.224/28` (`use2-az1`), `10.231.231.224/28` (`use2-az2`) |
| Association | The Transit Gateway route table Netops uses for spoke VPCs (N3) |
| Propagation | `10.231.230.0/23` into the route tables that carry state network traffic and shared services VPC return traffic (N3) |
| Default route | Confirm the spoke route table sends `0.0.0.0/0` to the shared services VPC |
| State side | Any firewall or on-premises route changes so `10.0.0.0/8` and `192.168.0.0/16` reach `10.231.230.0/23` on TCP 443 (N3) |
| Our routes | App subnets: `0.0.0.0/0` → Transit Gateway. Load balancer subnets: `pl-0082be12f935f8c02` → Transit Gateway. Data and attachment subnets: local only |

Netops replies when routing is done; the network check in [Verification](#verification) step 1 then runs. The [Egress](#egress) table goes with the request for reference.

### Developers (`docs/developer-setup.md`)

- Claude Code v2.1.195 or later. v2.1.295 or later to use user-level settings.
- A managed settings file, `C:\Program Files\ClaudeCode\managed-settings.json` on Windows, with `forceLoginMethod: "gateway"`, `forceLoginGatewayUrl: "https://claude-gateway.internal.dot.state.oh.us"`, and `parentSettingsBehavior: "merge"`. How ODOT delivers it isn't decided. A file is the plan, because any tool ODOT uses can place it and developers can't change it without admin rights. If ODOT later uses a registry policy (`HKLM\SOFTWARE\Policies\ClaudeCode`) instead, the same JSON goes there, and a machine never gets both, because Claude Code then ignores the file's login keys.
- Testers' machines get their own managed settings file, with the Development URL. Claude Code ignores a gateway URL in user settings on any machine with managed settings, so testers can't switch to Development in their own settings while Production's file is on the machine. A machine with no managed settings can set the two `forceLogin` keys in `~/.claude/settings.json` instead, with Claude Code v2.1.295 or later.
- The published SHA-256 certificate fingerprint for each environment, to compare at the first-connect prompt.
- If the machine uses an HTTPS proxy, add both hostnames to `NO_PROXY`, so certificate pin checks aren't skipped.
- State machines run Netskope, which re-signs internet HTTPS with `ca.stateofohio.goskope.com`. In testing it left the internal Netops ALB's own certificate alone, so no exception is expected for the gateway. If verification step 5 shows a Netskope certificate on either gateway hostname, ask the Netskope administrators for a do-not-decrypt exception for both. Otherwise the trust prompt shows Netskope's certificate, and sign-in can fail with a certificate-mismatch error.

## Failure modes

| Failure | Effect | Detection | Recovery |
| - | - | - | - |
| Task crash or OOM | Production: streams on that task drop and developers retry; the other task keeps serving. Development: about 1 min outage | Below-minimum-healthy alarm | ECS replaces the task in about a minute |
| AZ outage | Production's task in that AZ stops; the ALB routes to the other AZ, where one task serves until ECS starts a second there. RDS fails over if the primary was in that AZ. Development may be down until the AZ returns, if its task or database was there | Below-minimum-healthy alarm, the "No healthy task in a zone" alarm for that AZ, RDS failover event | ECS starts replacements in the healthy AZ and rebalances when the AZ returns. Its first task back registers there, and ELB restores that zone's load balancer node within a minute |
| Load spike | Requests queue inside a task at its 256-request limit | Upstream-request-limit and at-maximum alarms | Autoscaling adds tasks up to the maximum. Raise `gateway.max_tasks` in the settings file if the at-maximum alarm fires |
| Bad release | Caught in Development before promotion. If it reaches Production, new tasks fail boot (the gateway fails closed on config, Postgres, OIDC) and old tasks keep serving | Development verification; circuit breaker and deployment-failed event | Fix and rebuild; automatic rollback in Production |
| RDS Multi-AZ failover or maintenance (Production) | About 1–2 min. `/readyz` keeps passing for up to 300 s, signed-in developers keep working, new sign-ins fail meanwhile | RDS failover event | Automatic |
| Production database lost or unusable (both Multi-AZ copies, or corruption) | Signed-in developers keep working for the 300-second readiness grace period. After that, every task fails `/readyz`, the ALB has no healthy targets, and the whole service is down until the database is replaced | No-healthy-targets alarm, RDS failure event | Within 1 hour (Requirement 15): restore the latest backup with point-in-time recovery, or let Terraform create a new empty instance. Then restart the tasks so they run migrations and reconnect. Developers whose sign-in was in progress sign in again |
| One Google region serving the `us` endpoint fails | Google routes `us` requests to another US region | None needed | Automatic, inside Google |
| The whole `us` endpoint errors, a model family's quota runs out, or Google rejects the credential | With the Bedrock fallback on: requests continue through Bedrock, and spend moves to the AWS bill. With it off: inference returns `5xx`, `429`, or `401`/`403` | Bedrock fallback alarm (warning); gateway 5xx alarm if Bedrock also fails | Find the Vertex AI cause in the gateway log: wait for Google, ask the GCP team for a quota increase, or fix the federation binding. Traffic returns to Vertex AI on its own once it recovers |
| Bedrock also fails, or throttles | Inference returns the last error, as with no fallback | Gateway 5xx alarm | Same as above. Bedrock quotas are per account and region; request an increase in Service Quotas if it throttles during a long Vertex AI outage |
| `GetWebIdentityToken` denied (SCP, policy) or STS unreachable | Current Google token keeps working up to about 1 hour. Then, with the Bedrock fallback on, requests move to Bedrock and tasks keep serving. With it off, inference returns 502, and the refresher health check stops the task after 30 min | `TOKEN_REFRESH_FAILED` alarm (critical); Bedrock fallback alarm (warning) | Fix the policy or egress. The task restarts on its own |
| Google rejects the token (pool, condition, or binding changed) | Inference returns 502/401 from the upstream | Gateway 5xx alarm, gateway logs | GCP team fixes the binding |
| Transit Gateway attachment not associated or propagated, or a Netops route change | No traffic in or out: developers can't connect, tasks can't pull images or reach Google | Verification step 1; in operation, no-healthy-targets and deployment-failed alarms | DOT Netops fixes the route tables |
| Shared services VPC egress outage, or filtering added later | Running tasks keep serving signed-in developers until their Google token expires (up to about 1 hour), then inference fails. New tasks can't start, because ECR, Secrets Manager, and CloudWatch Logs are unreachable | Token refresh and 5xx alarms, deployment-failed event | DOT Netops restores egress. Interface endpoints ([D4](#d4-egress-through-the-transit-gateway-to-the-shared-services-vpc)) would let tasks start during such an outage |
| Certificate renewed | Every developer using that environment sees the trust prompt again | ACM EventBridge notification | Republish the fingerprint |
| State DNS resolver drops private answers for public names (DNS rebinding protection) | `/login` can't resolve the gateway | Verification step 4. Checked December 3, 2026: four internal resolvers returned both hostnames' private load balancer addresses | Exempt `elb.amazonaws.com` on the resolver, or switch to an NLB with A records |

## Verification

These map to Requirement 11. Step 1 runs once, after Netops routing; step 2 runs on every change. Run the other applicable steps in Development first, then in Production.

1. **Network (once, before either environment, Requirement 11.8):** after Netops confirms routing, run a one-off Fargate task in each app subnet, so both AZs, with Development's token-refresher image, which is the AWS CLI image plus scripts. Each must reach every host in the [Egress](#egress) table over 443, and resolve a known `dot.state.oh.us` name to a private address through the shared Resolver rule. `sfw.dot.state.oh.us` works for this: it should return `10.231.120.232` and `10.231.121.57`. The task also records its public egress IP from `https://checkip.amazonaws.com`, which GCP needs only if G2 finds VPC Service Controls. From a state network machine, a TCP connection to each task on 443, against a temporary listener, confirms that inbound routing works. Netops may open only the load balancer subnets, so the same machine also connects on 443 to each load balancer node in them. Flow logs can't show traffic to an unused address, because they record nothing for an address no interface has. The Transit Gateway attachment must show `available` and associated, and flow logs must show accepted traffic to and from the Transit Gateway subnets. `verify/network-check.ps1` runs all of this (task 12).
2. **Static checks (every change):** `terraform fmt -check`, `terraform validate`, and a reviewed `terraform plan` per stack. An environment plan must show no changes to the network stack or the other environment, and a network plan must show no changes to Netops resources.
3. **Federation spike (once per environment, before its full stack):** run the token-refresher image as a one-off Fargate task with `claude-gateway-<env>-task`. It gets a token, exchanges it at Google STS, impersonates the environment's service account, and calls Vertex AI `count-tokens:rawPredict`. This confirms the SCPs, the RS256 audience form, the Google bindings, egress, and volume permissions. In each environment, also confirm that a token for the other environment's audience is refused, which shows the IAM condition works. `verify/federation-spike.ps1 -Environment <env>` runs it (tasks 13 and 17), with `verify/federation-spike.sh` in the task. Starting `claude gateway` itself with the credential file against `us` is left to Development's first deployment (task 14), which needs the gateway image and a database anyway.
4. **DNS:** from a state machine, `Resolve-DnsName <hostname>` returns only RFC 1918 addresses and no AAAA records. In Production, the addresses include one load balancer node in each AZ's load balancer subnet, and each answers HTTPS with the trusted certificate (Requirement 1.7). Enabling a zone doesn't create its node: ELB creates it once a target registers in that zone, and removes it some time after the zone's last target is gone, which Development showed on December 8, 2026 (about 2 hours later).
5. **Discovery:** `curl https://<hostname>/.well-known/oauth-authorization-server` returns `issuer` equal to the environment's Public URL, with a trusted certificate.
6. **Store:** `curl -X POST https://<hostname>/oauth/device_authorization` returns a `user_code` and `verification_uri`.
7. **End to end:** a developer runs `/login`, signs in, and gets a model response. CloudWatch shows the request, and GCP shows Vertex AI usage from the environment's service account.
   - **Models (Requirement 11.9):** in a new session, without picking a model, the first request succeeds, and the session title appears, which shows a background task succeeded. `/model` lists only the `models.allowed` entries, and a request on each default model succeeds. A direct request with `"model": "claude-haiku-4-5"` returns `400` naming the operator's model allowlist, and the gateway log shows no `404` from `vertex-us`. The tester's `GET /managed/settings` response includes `enforceAvailableModels: true`, the three `ANTHROPIC_DEFAULT_*_MODEL` values, and the five `OTEL_LOG_*` values from the catch-all (Requirement 5.12).
   - **Bedrock fallback (Development, Requirement 11.10):** deploy a test revision whose `vertex-us` upstream names a GCP project the service account can't use, so Vertex AI answers `403`. Requests still succeed, the gateway log names `bedrock-fallback`, and the "Bedrock fallback used" warning arrives. Then redeploy the normal revision and confirm requests return to `vertex-us`. Also confirm that this normal deployment raised no "Bedrock fallback used" alarm.
   - **Token failure with the fallback on (Development, Requirement 5.16):** attach a temporary inline policy to `claude-gateway-dev-task` that denies `sts:GetWebIdentityToken`. The "Token refresh failing" alarm fires, tasks stay running and healthy behind the ALB, and once the Google token expires (up to about an hour), requests continue through Bedrock. Remove the policy, and the refresher recovers on its next cycle.
   - **Bedrock invocation logging (Requirement 9.12):** `aws bedrock get-model-invocation-logging-configuration --region us-east-2` returns no configuration.
   - **No content in logs (Requirement 9.10):** the developer sends a prompt containing a unique marker, for example `marker-<random 16 characters>`. `verify/find-marker.ps1` finds it nowhere: not in one CloudWatch Logs Insights search across the environment's ECS, RDS, and flow log groups and every other group whose name contains `claude-gateway-<env>`, such as Container Insights', and not in the ALB access logs in S3 delivered since the search began (24 hours earlier by default). The load balancer delivers each node's log every 5 minutes, so the script first sends a control request, with its own marker in the path, to each load balancer node, and searches only once every node's log has it. An expected log group that doesn't exist fails the check. A match is reported by where it is, never by its text. The task definition's `GATEWAY_YAML` value, which `terraform plan` and the ECS console both show, sets the five `OTEL_LOG_*` variables to `"0"` in every managed settings policy.
8. **Long stream:** a prompt that causes extended thinking with more than 60 s between output tokens completes without a dropped-stream error.
9. **Access control:** a request from outside the state prefix list is refused (security group), and an inbound check from the internet fails. A Development task can't connect to Production's database endpoint on 5432.
10. **Rollback:** deploying a deliberately bad config in Development rolls back automatically, then the good revision is redeployed.
11. **Resilience (Production, before go-live, Requirement 11.7):**
    - Stop one task with `aws ecs stop-task` while a developer streams on the other. Only requests on the stopped task drop, and the service returns to 2 healthy tasks.
    - Run `aws rds reboot-db-instance --force-failover` while a signed-in developer sends requests. Their inference keeps working, and new sign-ins resume after the failover.
    - Raise the minimum to 4, confirm 4 healthy targets across AZs, then return it to 2. No errors occur.
12. **Restore drill (before Production go-live, Requirement 15.5):** time two database replacements against the 1-hour target. Neither touches live Production, and neither crosses between environments (Requirement 13.7):
    - **Backup restore, inside Production's boundary:** restore Production's latest automated backup to a separate instance in the data subnets, with Production's database security group and KMS key. Start a one-off task from Production's task definition, with its roles and security group, not attached to the load balancer, pointed at the restored instance. Confirm it boots, then delete the task and the instance.
    - **New empty database, in Development:** use `terraform apply -replace` on Development's RDS instance. Confirm the gateway creates its schema at boot and a tester can sign in.

    The runbook records both times and the exact steps.

## Cost estimate

us-east-2 on-demand prices from the AWS Price List (read in November 2026), at 730 hours per month. Vertex AI inference is billed in GCP and doesn't change.

| Item | Rate | Production | Development |
| - | - | - | - |
| Fargate tasks, 1 vCPU + 2 GB, x86 | $0.04048/vCPU-h + $0.004445/GB-h | 2 tasks: $72.08 | 1 task: $36.04 |
| ALB hourly | $0.0225/h | $16.43 | $16.43 |
| ALB capacity units (estimate) | $0.008/LCU-h | ~$3–4 | ~$1–2 |
| RDS instance | `db.t4g.small` Multi-AZ $0.065/h; `db.t4g.micro` Single-AZ $0.016/h | $47.45 | $11.68 |
| RDS gp3 storage, 20 GiB | Multi-AZ $0.23/GB-month; Single-AZ $0.115/GB-month | $4.60 | $2.30 |
| RDS backups (free up to the provisioned storage size) | | ~$0 | ~$0 |
| KMS customer-managed key | $1/key + requests | ~$1–2 | ~$1 |
| Secrets Manager, 3 secrets | $0.40 each | $1.20 | $1.20 |
| CloudWatch Logs, Container Insights, alarms, dashboard (and Enhanced Monitoring in Production) | usage-based | ~$10–15 | ~$5–8 |
| S3 ALB access logs, Transit Gateway data processing ($0.02/GB) | usage-based | ~$1–2 | ~$1 |
| ACM public certificate, Database Insights Standard | free | $0 | $0 |
| Bedrock fallback ([D11](#d11-amazon-bedrock-as-a-fallback-that-a-setting-turns-off)) | Per token, at Bedrock's rates, only while Vertex AI fails | $0 normally | $0 normally |
| **Total per environment** | | **≈ $158–166** | **≈ $76–81** |

Shared by both environments:

| Item | Rate | Monthly |
| - | - | - |
| Transit Gateway VPC attachment (billed to this account, the VPC owner) | $0.05/h | $36.50 |
| VPC flow logs to CloudWatch Logs (estimate) | $0.50/GB ingested | ~$1–3 |
| S3 gateway endpoint | free | $0 |
| ECR storage (about 2 GB) and the S3 state bucket | usage-based | ~$1 |
| Amazon Inspector image scanning (estimate: about 20 pushes and up to 30 stored images rescanned a few times each month) | $0.09 per initial scan, $0.01 per rescan | ~$2–5 |
| **Shared total** | | **≈ $40–46** |

**Both environments and the shared network together: about $275–293 per month.**

Autoscaling adds $36.04 per extra task per month while it runs, so a full month at Production's maximum of 4 tasks would add $72.08.

Next sizes up and other options for Production:

| Change | Monthly difference |
| - | - |
| RDS `db.t4g.medium` Multi-AZ ($0.129/h) | +$46.72 |
| RDS `db.m7g.large` Multi-AZ ($0.337/h), for sustained database load | +$198.56 |
| Raise the task minimum from 2 to 4 (2 per AZ), so losing an AZ still leaves 2 tasks serving | +$72.08 |
| Graviton (ARM64) tasks instead of x86 | −$7.20 per task, in either environment. Needs `linux-arm64` builds of both images |
| AWS-managed keys instead of customer-managed keys | −$1 per environment |
| Interface endpoints for ECR (2), Secrets Manager, CloudWatch Logs, and STS in both AZs, so tasks can start during an egress outage | about +$73 (shared) |

Egress costs in the shared services VPC (NAT processing, internet data transfer) land in the DOT Netops account and are small at this volume.

## Risks and how the plan handles them

| Risk | Likelihood | Handling |
| - | - | - |
| An Organization policy blocks `sts:GetWebIdentityToken` | Low. An IAM policy simulation on November 23, 2026 found it allowed by IAM and SCPs; it doesn't cover resource control policies. `iam:EnableOutboundWebIdentityFederation` is confirmed: turning federation on succeeded the same day | The Development federation spike runs first and confirms it for real. Escalate to the Organization admins (management account `538276462496`) if denied |
| The gateway doesn't accept a file-sourced `external_account` credential through `auth: {}` | Low. Anthropic's troubleshooting docs describe `external_account` files | The federation spike checks the credential file's path by hand, with a Vertex `count-tokens` call, and Development's first deployment (task 14) runs `claude gateway` with the file before Production's rollout |
| Egress or DNS filtering blocks Google or the IdP | Low. Netops confirmed nothing blocks them | The network check (verification step 1) and the federation spike confirm it before any environment is deployed |
| Netops routing for the new attachment is delayed | Medium | The network stack and Netops handoff go first. Image builds and GCP federation setup proceed in parallel; only environment deployment waits |


| An ACM validation CNAME is removed from public DNS | Low | ACM renewal fails, and the certificate eventually expires. ACM's "renewal action required" event alerts the warning topic well before expiry, and the DNS handoff marks the records as permanent |
| A change reaches Production before Development | Medium. Accepted for now (Requirement 8.10) | Release process, separate state files, plan review, and CloudTrail. Pin Production to module release tags in Git. A pipeline with required approvals ([D9](#d9-two-environments-in-one-account)) would enforce the order |
| A mistake in one environment's policies exposes the other (shared account and VPC) | Low | Per-environment security groups, IAM policies, and KMS keys; verification step 9 tests database isolation. Both environments stay in one account by decision, so these layers are the boundary |
| Transit Gateway, central egress, IdP, or Google outage | Outside this account | Covered by their owners' availability. The runbook lists contacts, and alarms show which dependency failed |
| The gateway rejects `region: us` | Low. Claude Code itself accepts `us` and uses `aiplatform.us.rep.googleapis.com`, and the gateway is the same program, but the gateway docs show only `global` and single regions | The federation spike (verification step 3) calls Vertex AI on `us` by hand, and Development's first deployment (task 14) runs `claude gateway` against `us` before Production. If it fails, set the upstream's `base_url` to `https://aiplatform.us.rep.googleapis.com` and test again |
| A whole Vertex AI `us` outage, or exhausted quota | Low to medium | Google's multi-region routing covers one region failing. The Bedrock fallback ([D11](#d11-amazon-bedrock-as-a-fallback-that-a-setting-turns-off)) covers the rest while it's enabled. With it turned off, inference stops until Vertex AI recovers |
| The Bedrock fallback quietly carries traffic for a long time | Medium. The gateway also fails over on Vertex `429` and `401`/`403`, so a quota shortfall or a broken federation binding sends every request to Bedrock | The Bedrock fallback alarm warns on the first request Bedrock serves. Spend moves to the AWS bill under AWS's terms instead of Google's, so the cause should be fixed rather than left in place |
| Someone turns on Bedrock model invocation logging for the account | Low. It's off today, but it's an account-wide setting another project could turn on | It would store developers' prompts and responses (Requirement 9.12). Verification checks it before go-live, and the runbook's release checklist checks it again |
| Netskope decrypts developer traffic to the gateway | Low. It re-signs internet HTTPS such as GitHub, but left the internal Netops ALB's certificate alone when tested on November 23, 2026, and both gateway load balancers' certificates alone on December 3, 2026 | Verification step 5 (trusted certificate) and step 7 (sign-in) confirm it from a developer laptop. If Netskope does decrypt, request a do-not-decrypt exception for both hostnames |
| Netskope keeps the contents of operators' AWS requests, including secret values | Unknown. It decrypts every AWS endpoint tested from the admin workstation on December 8, 2026, including IAM Identity Center sign-in, STS, the console, Secrets Manager, and RDS. Accepted on December 8, 2026 | The JWT keys and database password an environment's apply sends, and the OIDC client secret an operator enters, pass through it readable. So do the operator's IAM Identity Center token and `AdministratorAccess` credentials, which can read every secret in the account, so an exception for Secrets Manager and RDS alone wouldn't remove the exposure, and none is asked for. Terraform state holds no secret value (Requirement 7.3). If Netskope is found to keep request contents, ask its administrators for a do-not-decrypt exception for AWS's endpoints, then rotate all three secrets with the runbook's procedures |
| Production sign-in is open to more people than intended | Unknown until G8. Production copies the GCP build's access rule (Requirement 6.9) | Record who the rule allows before go-live. If it admits everyone in the email domain, assigning the Production registration to one IdP group in the IdP narrows it without a code change |
| One developer or a runaway agent runs up Vertex AI cost | Medium. Accepted on November 23, 2026 (Requirement 12.4) | No limit stops it. It shows up on the monthly GCP bill, which carries all usage under the one shared credential. The gateway's per-developer spend limits can be turned on later: add an `admin` block and an admin key in Secrets Manager, and revisit Requirement 15.2, because spend counters would live in the database |
| All alerts go to one person's mailbox | Medium. Accepted on November 23, 2026 | If that person is out, no one sees a Production outage alert. Move to team distribution lists, and add the incident system's inbound address if one exists, by editing `alerts` in the settings file and applying |
| Frequent Inspector findings on base images block promotion or flood the warning topic | Medium. The AWS CLI base image carries an operating system with regular security updates | Rebuild on the newest pinned base image before each release. Use changelog exceptions with expiry dates for findings without a fix, and review exceptions at each release |
| Vertex AI quota too low for the developer count | Low. The design assumes Google's published `us` defaults, 1,000 to 1,500 requests per minute per model family, by decision on November 23, 2026. A project's quota can be lower than the default | Claude Code retries `429` responses, which absorbs short bursts. A lasting shortfall moves requests to Bedrock, and the fallback alarm fires. Then ask the GCP team to check the project's quota and request an increase |
