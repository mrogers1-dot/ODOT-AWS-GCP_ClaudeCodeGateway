# Requirements Document

## Introduction

The team (Luke and colleagues) built a Claude Code gateway in GCP but cannot open it to developers because the State of Ohio network (OIT) has no private connectivity to Google Cloud. Claude Code only connects to a gateway whose hostname resolves to private IP addresses, so the gateway must run somewhere the state network can already reach privately.

This spec covers hosting the gateway in the ODOT AWS account **DOT-Web-Internal**. The account had no VPC, so on November 24, 2026 this project created one in the address block DOT Netops assigned and attached it to the DOT Netops Transit Gateway, which connects it to the state network and to the internet once Netops routes the attachment (request N3). The gateway keeps using Google Cloud Vertex AI ("Google Cloud's Agent Platform" in current Anthropic docs) as its model provider, reached over outbound HTTPS. Amazon Bedrock in this same account is a fallback for when Vertex AI fails, and a setting turns it off.

The service is built as two environments from the same code: **Production**, which all developers use, and **Development**, where gateway upgrades and configuration changes are tested first.

The request asks for four things:

- **Container hosting**: a small serverless container (ECS on Fargate).
- **Database**: a small managed PostgreSQL database (Amazon RDS).
- **DNS / IP**: a private address on a connected subnet for `claude-gateway.internal.dot.state.oh.us`.
- **Outbound access**: HTTPS (TCP 443) from the container to Google Cloud's Vertex AI APIs.

### Source material

- Request email: `GCP_SourceEmail_Document.txt`
- [Claude apps gateway overview and prerequisites](https://code.claude.com/docs/en/claude-apps-gateway)
- [Deploy Claude apps gateway on AWS](https://code.claude.com/docs/en/claude-apps-gateway-on-aws) (Anthropic's worked example: ECS Fargate, RDS, Secrets Manager, internal ALB)
- [Gateway deployment and operations](https://code.claude.com/docs/en/claude-apps-gateway-deploy)
- [Gateway configuration reference](https://code.claude.com/docs/en/claude-apps-gateway-config)
- [AWS IAM outbound identity federation](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_providers_outbound.html)
- [Google Workload Identity Federation with OIDC providers](https://docs.cloud.google.com/iam/docs/workload-identity-federation-with-other-providers), which names AWS outbound identity federation as a supported source

### Confirmed environment

| Item | Value | Source |
| - | - | - |
| AWS account | DOT-Web-Internal, `577881328002` | User |
| Access | IAM Identity Center, `https://identitycenter.amazonaws.com/ssoins-6684fd954e663537`, `AdministratorAccess` permission set | User, screenshot |
| Region | `us-east-2` (Ohio) | User |
| Network share | RAM share "DOT Netops Resources" (`arn:aws:ram:us-east-2:767397785173:resource-share/3486659e-17ef-41a1-9113-6234914cbabc`) from the DOT Netops account `767397785173`. It's the only share this account receives, in us-east-2 or us-east-1. Re-read on November 23, 2026: eight resources, unchanged (four prefix lists, two Resolver rules, the Transit Gateway, and the Route 53 Profile). None of them relates to Google Cloud | Screenshot, AWS CLI (November 23, 2026) |
| Transit Gateway | `tgw-06ff2337c6cc6fb3e`, owned by `767397785173`. It carries both state network traffic and internet egress. It auto-accepts shared attachments, but default route table association and propagation are off, so DOT Netops must associate and propagate each new attachment by hand | Screenshot, user, AWS CLI (November 16, 2026) |
| Existing VPCs | Before this project, no VPC existed in us-east-2 in this account, and there was no Transit Gateway attachment. The only other VPC in any region is an unused default VPC in ap-southeast-1. On November 24, 2026 the network stack created the VPC `claude-gateway` (`vpc-0ddd1300bbf50e43d`) and its Transit Gateway attachment `claude-gateway` (`tgw-attach-0f0dfd97dca1a604f`), which is `available`. DOT Netops associated it with Transit Gateway route table `tgw-rtb-034b936460031dc3e` by December 1, 2026, which this account can't read (request N3, item 1) | AWS CLI, network stack output (November 24 and December 1, 2026) |
| Network approach | Option 1: this project creates its own VPC and attaches it to the Transit Gateway | User |
| VPC address block | `10.231.230.0/23`, assigned by DOT Netops: `10.231.230.0/24` for AZ1 and `10.231.231.0/24` for AZ2 | DOT Netops, via user |
| Availability Zones | Two | User |
| Internet egress | Through the Transit Gateway to the DOT Netops "shared services" VPC. The new VPC sends `0.0.0.0/0` to the Transit Gateway and needs no NAT gateway, internet gateway, or VPC interface endpoints | DOT Netops, via user |
| Egress filtering | Nothing blocks access to Google or the IdP (answers N2) | DOT Netops, via user |
| VPC standard | DOT Netops has no standard spoke VPC layout to follow (answers N4) | DOT Netops, via user |
| Prefix list: state network | `pl-0082be12f935f8c02` "odot-corp-subnets-pl": `10.0.0.0/8` (private subnets), `192.168.0.0/16` (edge subnets). Max 10 entries | AWS CLI |
| Prefix list: route entries | `pl-0bd2aa85f3a91ee09` "odot-pf-rtb-entries": five Netops and security hosts and networks in `10.16.0.0/16`, plus `66.145.237.1/32` (proxyoit.ohio.gov). Max 25 entries | AWS CLI |
| Prefix lists: Netops VPCs | `pl-0cc9f625d8d2b3f3f` "odot-netops-prod-priv-subnets-pl": `10.231.120.0/24`, `10.231.121.0/24`. `pl-01582017af7f53205` "odot-netops-test-priv-subnets-pl": `10.231.124.0/24`, `10.231.125.0/24` | AWS CLI |
| Netops reference service | ODOT's Socket Firewall, `sfw.dot.state.oh.us`, already runs the same pattern this design uses. State DNS has a CNAME to an internal ALB, `internal-netops-platform-alb-prod-…us-east-2.elb.amazonaws.com`, which has private IPs `10.231.120.232` and `10.231.121.57`, one in each subnet of `pl-0cc9f625d8d2b3f3f`. The ALB serves an ACM public certificate (issuer Amazon ECDSA 256 M01), and its `/health` endpoint returns HTTP 200 from the admin workstation (`10.115.140.139`) | Workstation tests (November 23, 2026) |
| Netops VPC layout | Netops' production VPC uses `10.231.120.0/24` and `10.231.121.0/24`, one per AZ. Its test VPC uses `10.231.124.0/24` and `10.231.125.0/24`. This project's `/23`, split into `10.231.230.0/24` (AZ1) and `10.231.231.0/24` (AZ2), follows the same layout | AWS CLI, Netops allocation |
| State network routing | A traceroute from the workstation to the Netops VPC (`10.231.121.57`) and one to this project's block (`10.231.230.10`) take the same path to `10.16.7.130`. From there, the Netops traffic continues into AWS, and traffic for this project's block goes to `10.16.3.2` and stops. On December 1, 2026 DOT Netops reported this project's routes in the core, and both traceroutes then took the same path past `10.16.7.130`. On December 3, 2026 HTTPS from the workstation reached both load balancers in the us-east-2a load balancer subnet and got their answer, with the source translated to `10.226.90.193` on the way. On December 8, 2026 it also reached Development's new node in the us-east-2b load balancer subnet, the same way. Internet egress from the app subnets still gets no replies from public addresses, while DOT Netops' private addresses `10.231.196.89`, `10.231.196.124`, and `10.231.197.109` answer (request N3, item 3). The network check's third run, on December 8, 2026, found it unchanged | Workstation traceroute (November 23 and December 1, 2026), HTTPS test and network check flow logs (December 1, 3, and 8, 2026) |
| Egress public IPs | Can't be read from this account, because the NAT is in the Netops account. Once routing works, the network check measures them by calling `https://checkip.amazonaws.com` from a test task (design verification step 1). Not measured yet: in the runs on December 1 and 3, 2026 no test task could reach the internet. They're needed only if GCP question G2 finds a VPC Service Controls perimeter (answers N1) | Design decision (November 23, 2026) |
| Availability Zones | AZ1 = `use2-az1` (`us-east-2a` here), AZ2 = `use2-az2` (`us-east-2b` here). This is a design decision; see assumption 8 | Design decision (November 23, 2026) |
| Route 53 Resolver rules | `rslvr-rr-bf8731d3e8a64c6f9` "DotDNSServers" forwards `dot.state.oh.us` to `10.16.9.13`, `10.16.1.17`. `rslvr-rr-cb95102f13704e90a` "OitProxy" forwards `proxyoit.ohio.gov` to `10.16.10.73`, `10.16.1.17`. The network stack associated both with the VPC `claude-gateway` on November 24, 2026 | AWS CLI |
| Route 53 Profile | `rp-6c18176043df4437` "netops-dns": five private hosted zones owned by Netops (their names aren't visible from this account). The network stack associated it with the VPC `claude-gateway` on November 24, 2026 | AWS CLI |
| Outbound identity federation | On since November 23, 2026, when the user turned it on with the AWS CLI (`JwtVendingEnabled: true`). This project's first change in AWS. The account's issuer is `https://a13f4a62-0824-49a9-9611-a9e1aeefcd79.tokens.sts.global.api.aws`. Its discovery document and key set are public, and offer RS256 (key `RSA_0`) and ES384 signing. The bootstrap stack adopts the setting with an `import` block. The account has no IAM OIDC providers and no roles, secrets, or buckets from the GCP build | User, AWS CLI, web check (November 23, 2026) |
| Vertex AI endpoints for Claude | Claude models from version 4.7 on (Opus 4.7, 4.8, 5, and 5.5; Sonnet 5 and 5.5; Haiku 5.5; Fable 5, 5.1, and 5.2) are served only at the `us` and `eu` multi-region endpoints and the `global` endpoint, not in single regions. Older models (Sonnet 4.5 and 4.6, Opus 4.5 and 4.6, Haiku 4.5) are served at `us-east5`, `europe-west1`, `asia-southeast1`, and `global`, so `us-east5` is their only US region. The `us` endpoint, `aiplatform.us.rep.googleapis.com`, routes each request to an available US region. This answers G5: no second US location needs enabling | [Google model cards](https://docs.cloud.google.com/vertex-ai/generative-ai/docs/partner-models/claude), [endpoint types](https://docs.cloud.google.com/gemini-enterprise-agent-platform/models/partner-models/use-partner-models.md.txt) (November 23, 2026) |
| Models offered | Only Claude 4.7 and later, in both environments, so the `us` endpoint serves every request and no second Vertex AI upstream is needed. Any older model in the GCP build's configuration is replaced with the newest enabled model of its family (Requirements 5.8, 5.10, 5.11) | User (November 23, 2026) |
| Model allowlist enforcement | With `auto_include_builtin_models: false`, the gateway refuses any model outside its `models:` list with `400`. A policy's `availableModels` is also checked at `/v1/messages`. Sessions start on Claude Code's default Opus model unless `enforceAvailableModels: true` is set and the default is in the list | [Gateway configuration](https://code.claude.com/docs/en/claude-apps-gateway-config) (November 23, 2026) |
| Amazon Bedrock fallback | Wanted in both environments, with a setting to turn it off if Luke doesn't want it (answers U3; Requirements 5.14, 5.15) | User (November 23, 2026) |
| Amazon Bedrock in this account | US cross-region inference profiles exist in us-east-2 for every Claude 4.7+ model (Opus 4.7, 4.8, 5, and 5.5; Sonnet 5 and 5.5; Haiku 5.5; Fable 5, 5.1, and 5.2). For Opus 4.8, Sonnet 5.5, and Haiku 5.5, model access is `AUTHORIZED` and available in the region. Model invocation logging is off. A policy simulation found `bedrock:InvokeModel`, `bedrock:InvokeModelWithResponseStream`, `bedrock:CountTokens`, and `aws-marketplace:Subscribe` allowed by IAM and SCPs. On December 8, 2026 Anthropic's one-time use case form was already on file for the account, and one request from the admin workstation succeeded on each US inference profile for Opus 4.7, 4.8, 5, and 5.5, Sonnet 5 and 5.5, and Haiku 5.5. None needed a Marketplace agreement. On December 9, 2026 `verify/bedrock-models.ps1` found the same six answering, but Haiku 5.5 refused twice, 10 minutes apart, with "Model access is denied due to Not authorized to perform action due to private marketplace eligibility", and `get-foundation-model-availability` showing its agreement `NOT_AVAILABLE` (Opus 5.5's is `AVAILABLE`). So the organization's Private Marketplace now blocks Haiku 5.5's Marketplace subscription. Fable 5, 5.1, and 5.2 are refused, with an explicit deny in the organization's service control policy `p-5ohq3ei8`, which the management account `538276462496` owns and this account can't read | AWS CLI (November 23 and December 8, 2026) |
| Existing tags | Other resources in this account (the `ODOTWebHosting` project) use `Project`, `Environment`, `Owner`, `Application`, and `Name`, with `Owner: odot-platform-team`. No resource carries a `CostCenter` tag, and the Organization has no tag policy | AWS CLI (November 23, 2026) |
| Data residency | Requests to US regions and to the `us` multi-region endpoint are processed in the US. Requests to `global` can be processed in any region the model supports, including Europe and Asia. Both environments use `us` and never `global` (Requirements 5.1 and 5.9), which answers G6 without a data-residency ruling | Google docs, user (November 23, 2026) |
| Vertex AI default quotas | Published defaults on the `us` endpoint, per model family: Opus 1,000 requests, 10 million input tokens, and 1 million output tokens per minute; Sonnet 1,250, 12.5 million, and 1.25 million; Haiku 1,500, 15 million, and 1.5 million. Input quota counts only uncached and cache-write tokens. Models from late May 2026 on share one quota per family (`anthropic-claude-opus`, `-sonnet`, `-haiku`). The design assumes these defaults, which answers G7 without asking the GCP team. Google notes a project's quota can be lower than the default. If it is, Vertex AI answers `429`, requests move to Bedrock, and the fallback alarm fires (Requirements 5.14 and 9.11) | [Claude quotas](https://docs.cloud.google.com/gemini-enterprise-agent-platform/models/partner-models/claude/quotas.md.txt), user (November 23, 2026) |
| Federation org policy | If `constraints/iam.workloadIdentityPoolProviders` is set, it must list this account's outbound issuer URL exactly. The `https://sts.amazonaws.com` value Google shows for AWS covers only Google's AWS provider type, and this design uses an OIDC provider. The constraint is checked only when a provider is created or updated. G2 asks whether it's set | [Google docs](https://docs.cloud.google.com/iam/docs/manage-workload-identity-pools-providers) (November 23, 2026) |
| AZ mapping in this account | `us-east-2a` = `use2-az1`, `us-east-2b` = `use2-az2`, `us-east-2c` = `use2-az3` | AWS CLI (November 23, 2026) |
| Organization | Member of AWS Organization `o-ixc0lqn4jr` (all features), management account `538276462496`. CloudTrail logs go to an AWS Control Tower log bucket | AWS CLI |
| Permission checks | An IAM policy simulation of the `AdministratorAccess` role found every key action this project needs allowed by both IAM and the Organization's SCPs, including `iam:EnableOutboundWebIdentityFederation`, `sts:GetWebIdentityToken`, `ec2:CreateTransitGatewayVpcAttachment`, and the Resolver and Route 53 Profile associations. The simulation doesn't cover resource control policies; the federation spike confirms the result for real. `iam:EnableOutboundWebIdentityFederation` is now confirmed, because turning federation on succeeded on November 23, 2026 | AWS CLI |
| Audit logging | Existing multi-region trail `DASOIT-Cloudtrail` is logging all read and write management events. This project creates no trail of its own | AWS CLI |
| Service quotas (us-east-2) | Fargate On-Demand vCPUs 4,000; VPCs 5; Application Load Balancers 50; RDS instances 40. All far above this project's needs | AWS CLI |
| Session length | `session.ttl_hours` = 1 hour in both environments | User (November 23, 2026) |
| Alert recipients | `matthew.rogers@dot.ohio.gov` for critical and warning alerts in both environments. Individual address chosen over distribution lists | User (November 23, 2026) |
| Spend limits | None. No gateway spend limits and no GCP budget alert; Vertex AI spend is reviewed from the monthly GCP bill (Requirement 12.4) | User (November 23, 2026) |
| Content in logs | Banned in both environments. Logs and telemetry hold metadata only, and managed settings force Claude Code's content-logging settings off (Requirements 9.7–9.10) | User (November 23, 2026) |
| Production sign-in access | Same as the GCP build, carried over unchanged. Who that allows is recorded once Luke's configuration arrives (Requirement 6.9, G8) | User (November 23, 2026) |
| Settings file | All non-secret settings live in `config/settings.yaml`, checked by `config/validate.ps1` (Requirement 10.6) | User (November 23, 2026) |
| Production change control | Operators with `AdministratorAccess` apply from their workstations, after plan review and Development verification. A pipeline with required approvals is deferred (Requirement 8.10) | User (November 23, 2026) |
| Image scanning | Amazon Inspector was off in this account, and ECR used basic scanning. The bootstrap stack turned on Inspector for ECR on November 24, 2026, with `ENHANCED` continuous scanning of the `claude-gateway*` repositories (Requirement 8.11). Inspector's ECR rescan setting is its default: 7 days after an image is pushed or last runs | User, AWS CLI (November 23 and 24, 2026) |
| Socket Firewall | ODOT runs Socket Firewall at `sfw.dot.state.oh.us` for language package registries. It doesn't scan container images, operating system packages, prebuilt binaries, or Terraform providers. Required for any future build step that installs language packages (Requirement 8.14) | [ODOT standard](https://devdocs.dot.state.oh.us/standards/socket-package-manager-configuration/), user |
| Recovery target | Restore Production within 1 hour in us-east-2. No data-loss target. A region-wide outage is out of scope (Requirement 15) | User (November 23, 2026) |
| TLS inspection | The Netskope client (`stAgentSvc`) runs on the admin workstation. It re-signs internet HTTPS, such as GitHub, with `ca.stateofohio.goskope.com` (Ohio Department of Administrative Services). Tools that use the Windows certificate store work; tools with their own CA bundle, such as Git's default OpenSSL backend, reject the certificates. It does **not** re-sign the internal Netops ALB at `sfw.dot.state.oh.us`, which presented its own Amazon-issued certificate with the Netskope client running. So the gateway's internal ALB, reached the same way, should keep its own certificate, and Claude Code's certificate pinning should work. On December 3, 2026 both gateway load balancers presented their own Amazon-issued certificates to the workstation with Netskope running, and Windows trusted them. Verification step 5 confirms it from a developer laptop (answers N6). It does re-sign AWS's own API endpoints, such as STS, CloudWatch Logs, and S3. The AWS CLI trusts them through `REQUESTS_CA_BUNDLE`, which on the admin workstation points at a bundle that includes Netskope's certificate. In AWS CLI 2.43, `aws s3` commands use the CRT transfer client by default, which ignores that variable and fails, so the project's `.aws/config` sets the classic client. On December 8, 2026 it also re-signed IAM Identity Center sign-in (`portal.sso.us-east-2.amazonaws.com` and `oidc.us-east-2.amazonaws.com`), `signin.aws.amazon.com`, the console, Secrets Manager, and RDS. So operators' sign-in tokens and credentials, and the secret values they send, pass through it readable; the design's Risks accept this | Workstation checks (November 23, December 3, December 7, and December 8, 2026) |
| RDS | Default PostgreSQL version is 18.3 (parameter group family `postgres18`). `db.t4g.small` and `db.t4g.micro` support Multi-AZ and gp3 storage in all three AZs | AWS CLI |
| DNS | The user can create records in both copies of `dot.state.oh.us`: the internal one on the AD DNS servers (DOTADS06 and the other domain controllers), and the public one on NS11 and NS12 (`ns1.dot.state.oh.us` and `ns12.dot.state.oh.us`). On December 3, 2026 the user created the two certificate validation CNAMEs on NS11 and NS12, and the two hostname CNAMEs on DOTADS06. The internal resolvers return each hostname's load balancer and only private addresses; public DNS has no answer for either hostname (`docs/handoff-dns.md`) | User, DNS checks (December 3, 2026) |
| Certificate | ACM public certificates for the exact hostnames. The user can publish the ACM validation CNAMEs in public DNS. (A `*.dot.state.oh.us` wildcard exists but doesn't cover these hostnames.) Both were requested and issued on December 3, 2026, and each load balancer has used its certificate since then, so ACM renews them | User, AWS CLI (December 3, 2026) |
| Load balancers | Both environments' load balancers were created on December 3, 2026, before the rest of each environment, so the hostname CNAMEs could be published: `claude-gateway-dev-alb` (`internal-claude-gateway-dev-alb-1225553812.us-east-2.elb.amazonaws.com`) and `claude-gateway-prod-alb` (`internal-claude-gateway-prod-alb-1026447074.us-east-2.elb.amazonaws.com`). Each is enabled in both Availability Zones, but each had only a us-east-2a node at first, although AWS documents one per enabled zone. ELB appears to create a zone's node once a target is registered: on December 8, 2026 it created Development's us-east-2b node (`10.231.231.162`) within a minute of a placeholder target being registered in that zone, and deleted it about 2 hours 10 minutes after the target was removed (CloudTrail, `DeleteNetworkInterface` at 2:34 PM Eastern). So a zone has a node only while it has a registered target, or for a while after its last one is gone. Production's load balancer should get its us-east-2b node when its tasks register (task 18) | AWS CLI and CloudTrail (December 3 and 8, 2026) |
| Log retention | 30 days | User |
| Tags | `Project`, `Environment`, `Owner`, `ManagedBy`, and `TerraformStack`. `Owner` is `odot-platform-team`, matching this account's other resources. There's no `CostCenter` tag, because no one bills AWS costs back and `Project` already separates this project's costs (answers U2) | User (November 23, 2026) |
| Terraform state | No existing state bucket; this project creates one | User |
| Google credentials | Federated (no service account keys) | User |
| Environments | Production and Development | User |
| Account boundary | Everything this project builds, in both environments, lives in DOT-Web-Internal. No other AWS account is used | User |
| Development hostname | `claude-gateway-dev.internal.dot.state.oh.us` | User |
| Production standard | No single point of failure inside this account | User |
| Encryption keys | State policy doesn't require customer-managed KMS keys (to the user's knowledge). There is no existing key to reuse | User |
| Infrastructure as code | Terraform (proposed default, not objected to). Terraform v1.17.3, AWS CLI v2.43.2, and Docker 29.9.3 are installed on the admin workstation. On December 1 they were Terraform v1.17.2 and AWS CLI v2.41.1 | Workstation checks (December 1 and 7, 2026) |

### Scope

In scope:

- The network both environments share: the VPC, subnets, route tables, the Transit Gateway VPC attachment, an S3 gateway endpoint, associations with the shared Resolver rules and Route 53 Profile, and VPC flow logs.
- AWS resources for each environment: ECS cluster and Fargate service, internal Application Load Balancer, ACM certificate, RDS PostgreSQL, Secrets Manager secrets, IAM roles, security groups, KMS key, CloudWatch logs and alarms, and SNS notifications.
- Resources shared by both environments: ECR repositories, the Terraform state bucket, and the account-level outbound identity federation setting.
- The gateway container image, a token-refresh sidecar image, and the `gateway.yaml` changes needed to run in AWS.
- A release process that moves changes from Development to Production.
- Handoff documents with exact values for the teams that make changes outside this account: GCP (federation and Vertex AI), DNS (records), the IdP owners (OIDC clients), and DOT Netops (Transit Gateway routing for the new VPC).
- Verification steps and an operations runbook.

Out of scope:

- Changing the Transit Gateway, its route tables (including associating and propagating this project's attachment), the shared prefix lists, the shared services VPC, or state network firewalls. DOT Netops owns these; this spec documents what they need to do.
- Changes to the gateway software itself.
- Making the GCP-side or IdP-side changes. Those teams own them; this spec documents what they need to do.
- Moving the gateway back to GCP once OIT has private connectivity to Google Cloud.
- Recovery from a region-wide us-east-2 outage (Requirement 15.4).

### Assumptions (to confirm)

1. The "Claude Code Gateway" is Anthropic's **Claude apps gateway** (the `claude gateway` subcommand of the native Claude Code binary). Its documented requirements match the email: a private-address check at sign-in and a PostgreSQL store. The binary is built on a JavaScript runtime, which fits the email's "Node.js gateway" description.
2. The gateway has not served production traffic in GCP. The PostgreSQL store holds only device grants and rate-limit counters, so both AWS environments start with empty databases and no data migration.
3. The existing OIDC client registration, `gateway.yaml`, and image build from the GCP work can be reused for Production. If the Production hostname stays `claude-gateway.internal.dot.state.oh.us`, its OIDC redirect URI does not change.
4. **Resolved:** discovery showed the account has no VPC, so this project creates one (Requirement 14).
5. **Confirmed:** `pl-0082be12f935f8c02` ("odot-corp-subnets-pl", `10.0.0.0/8` and `192.168.0.0/16`) holds the state network ranges that developer machines connect from.
6. **Confirmed:** both environments share the one VPC this project creates and its subnets. They're separated by naming, security groups, IAM roles, encryption keys, and Terraform state.
7. The user base is tens to low hundreds of developers, so two to four Production tasks and a small RDS instance class handle the load. Availability, not load, sets the minimum size.
8. **Decided, not assumed:** "AZ1" and "AZ2" in Netops' allocation are labels for the two halves of the `/23`, one `/24` per Availability Zone. That's the same layout Netops uses for its own VPC (`10.231.120.0/24` and `10.231.121.0/24`). Which zones they go in is this project's design choice: AZ1 is `use2-az1` and AZ2 is `use2-az2`, which are `us-east-2a` and `us-east-2b` in this account. Subnets are placed by AZ ID. Routing works whichever zones the Netops VPCs use. The Transit Gateway delivers traffic to any zone in an attached VPC, and the path to the shared services VPC stays symmetric because the return traffic follows the same attachment.

## Glossary

- **Gateway**: the Claude apps gateway process running in a container.
- **Environment**: one complete, independent deployment of the gateway. There are two: Production (`prod`) and Development (`dev`).
- **State network**: the State of Ohio internal network that developer machines are on.
- **Connected VPC**: the VPC `claude-gateway` (`10.231.230.0/23`) that this project creates in DOT-Web-Internal and attaches to `tgw-06ff2337c6cc6fb3e`.
- **Central egress**: the internet path through the Transit Gateway to the DOT Netops shared services VPC.
- **Upstream**: the model provider the gateway forwards requests to (Vertex AI in GCP).
- **IdP**: the OIDC identity provider developers sign in with.
- **Public URL**: an environment's `listen.public_url`. Production: `https://claude-gateway.internal.dot.state.oh.us`. Development: `https://claude-gateway-dev.internal.dot.state.oh.us`.
- **Token refresher**: the sidecar container that gets short-lived AWS-signed tokens for Google federation.
- **Promotion**: deploying to Production an image digest and configuration that already passed verification in Development.

## Requirements

Requirements 1–12 apply to both environments unless a criterion names one. Requirement 13 sets the differences between them. Requirement 14 covers the network both environments share. Requirement 15 sets Production's recovery target.

### Requirement 1: Private network reachability

**User Story:** As a developer on the state network, I want to reach the gateway over a private path, so that Claude Code accepts the gateway and my traffic does not cross the public internet.

#### Acceptance Criteria

1. THE load balancer and gateway tasks SHALL be deployed into the Connected VPC's load balancer and app subnets in both of its Availability Zones, whose route tables send state network traffic to `tgw-06ff2337c6cc6fb3e` (Requirement 14).
2. WHEN a machine on the state network resolves an environment's hostname THEN every returned address SHALL be a private IPv4 address (RFC 1918), and no public A or AAAA records SHALL be returned.
3. THE load balancer SHALL be internal and IPv4-only, with no public IP address and no inbound path from the internet. A dual-stack load balancer is not allowed, because its AAAA records fail Claude Code's private-address check.
4. THE endpoint SHALL accept inbound traffic only on TCP 443, and only from the state network ranges in the DOT Netops shared prefix list.
5. THE gateway SHALL set `access_control.allow_cidrs` to the same state network ranges.
6. THE DNS record for each hostname SHALL be a CNAME in state DNS pointing to its environment's load balancer DNS name, not an A record pointing at load balancer IP addresses, because an Application Load Balancer's IP addresses change.
7. WHERE the environment is Production, THE hostname SHALL resolve to a load balancer node in each of the Connected VPC's two Availability Zones, and each node SHALL answer HTTPS from the state network with the environment's trusted certificate, so that losing one Availability Zone does not stop the service (Requirement 3.3). Enabling a zone on the load balancer does not create its node; ELB creates it once a target is registered in that zone, and removes it some time after the zone's last target is gone.

### Requirement 2: HTTPS and certificate

**User Story:** As a developer, I want the gateway to present a certificate my machine already trusts, so that `/login` completes without certificate errors.

#### Acceptance Criteria

1. THE endpoint SHALL serve HTTPS with a certificate whose subject alternative names include the exact gateway hostname and that chains to a CA in developer machines' operating system trust store. A `*.dot.state.oh.us` wildcard certificate does not cover `claude-gateway.internal.dot.state.oh.us`, because a wildcard matches only one DNS label.
2. THE HTTPS listener SHALL require TLS 1.2 or later, using `ELBSecurityPolicy-TLS13-1-2-2021-06` or a stricter policy.
3. THE endpoint SHALL present the same certificate on every request regardless of which task serves it, because Claude Code pins the certificate fingerprint during sign-in.
4. THE endpoint SHALL NOT redirect requests to the gateway's device-authorization or token endpoints, because Claude Code does not follow redirects on those requests.
5. THE gateway SHALL set `listen.public_url` to its environment's Public URL.
6. WHEN a certificate is renewed or replaced THEN the operations team SHALL be notified, because every developer sees Claude Code's certificate trust prompt again after a rotation.
7. THE certificate for each hostname SHALL be an ACM public certificate validated by a DNS CNAME record in public DNS, so ACM renews it automatically.

### Requirement 3: Container hosting

**User Story:** As the platform team, I want the gateway to run as a small managed container service, so that we do not manage servers and the service recovers from failures on its own.

#### Acceptance Criteria

1. THE gateway SHALL run on Amazon ECS with AWS Fargate, in the Connected VPC's app subnets, with no public IP assigned to tasks.
2. THE container image SHALL be built from a pinned Claude Code release (native Linux glibc binary), verified against the release's signed manifest, and stored in a private Amazon ECR repository with immutable tags and Amazon Inspector scanning (Requirement 8.11). Task definitions SHALL reference images by digest.
3. WHERE the environment is Production, THE ECS service SHALL keep at least two healthy tasks running at all times, spread across both Availability Zones, so that losing one task or one Availability Zone does not stop the service. THE ECS service SHALL NOT scale to zero in either environment, because the gateway runs OIDC discovery at boot.
4. WHEN a task fails the `GET /readyz` health check THEN the load balancer SHALL stop sending it traffic and ECS SHALL replace it.
5. THE load balancer idle timeout SHALL be longer than the gateway's 15-second stream keepalive. Anthropic's AWS example uses 3600 seconds.
6. THE load balancer SHALL relay streaming (server-sent events) responses without buffering them.
7. WHEN ECS stops a task during a deployment or scale-in THEN the load balancer deregistration delay SHALL be at least the gateway's 25-second drain window, so in-flight streams can finish.
8. THE gateway SHALL set `listen.trusted_proxies` to the load balancer's subnet ranges, so per-IP rate limits and audit logs record the real client IP.
9. THE task SHALL start at Anthropic's reference size of 1 vCPU and 2 GB, and SHALL be reviewed against Container Insights data after two weeks of Production use.
10. WHEN a new task definition fails to become healthy THEN ECS SHALL roll back to the previous task definition.
11. THE ECS service SHALL scale on CPU and memory use between the minimum and maximum task counts in Requirement 13. The scaling targets SHALL sit below the levels where a task reaches the gateway's limit on concurrent upstream requests, because a task at that limit queues requests without using more CPU.
12. WHEN an Availability Zone becomes unavailable and later recovers THEN ECS SHALL rebalance tasks across Availability Zones.

### Requirement 4: PostgreSQL database

**User Story:** As the platform team, I want a small managed PostgreSQL database for the gateway's state, so that sign-in and rate limiting work without us running a database server.

#### Acceptance Criteria

1. THE database SHALL be Amazon RDS for PostgreSQL, on a currently supported major version (the gateway needs 11 or later). IN Production, it SHALL be a Multi-AZ DB instance with a synchronous standby in a second Availability Zone.
2. THE database SHALL be in the Connected VPC's data subnets, not publicly accessible, and accept TCP 5432 only from its own environment's gateway tasks.
3. THE database SHALL have storage encryption, automated backups with point-in-time recovery (retention per Requirement 13), deletion protection, a final snapshot on deletion, and a parameter group that forces TLS (`rds.force_ssl=1`).
4. THE gateway SHALL connect with `sslmode=verify-full`, and the image SHALL include the AWS RDS CA bundle, downloaded fresh at each build.
5. THE gateway's database role SHALL have rights to create and alter tables in its schema, because the gateway runs its own migrations at boot.
6. THE maximum number of running tasks, plus tasks started during a rolling deployment, multiplied by `store.max_connections`, SHALL NOT exceed the connections available on the database.
7. WHEN the database fails over to its standby or is briefly unavailable THEN tasks SHALL keep passing health checks for a grace period (`store.readiness_grace_seconds`) longer than a Multi-AZ failover, so signed-in developers keep working.
8. THE database password SHALL NOT rotate automatically, because the gateway reads it only at boot. Rotation SHALL be a runbook procedure that restarts the tasks.
9. THE database SHALL have CloudWatch Database Insights (Standard mode) turned on and SHALL export PostgreSQL logs to CloudWatch Logs.
10. THE database SHALL apply minor engine upgrades automatically during a weekly maintenance window outside state business hours, with Development's window before Production's, so an upgrade reaches Development first.

### Requirement 5: Upstream access to Vertex AI

**User Story:** As the platform team, I want the gateway to reach Claude models on Vertex AI in our GCP project, so that we keep our current model provider and billing.

#### Acceptance Criteria

1. THE gateway SHALL use a `provider: vertex` upstream with `region: us`, the Vertex AI US multi-region endpoint, in its environment's GCP project.
2. THE gateway tasks SHALL reach the Google endpoints the upstream needs over TCP 443 through the central egress. DOT Netops confirmed nothing blocks them today. The design document SHALL list each hostname, for troubleshooting and in case egress filtering is added later.
3. THE gateway SHALL authenticate to Google Cloud through Workload Identity Federation, using AWS-signed tokens from AWS IAM outbound identity federation (`sts:GetWebIdentityToken`, RS256). No Google service account key SHALL be stored anywhere.
4. THE Google identity each environment uses SHALL have only `roles/aiplatform.user`, or a custom role with `aiplatform.endpoints.predict`, on its Vertex AI project.
5. THE Google federation trust SHALL accept tokens only from this account's issuer, and each environment's trust SHALL accept only that environment's task role ARN.
6. THE token refresher SHALL replace the token file more than 5 minutes before the current token expires.
7. IF the token refresher cannot get a token THEN a critical alarm SHALL fire, and, while the Bedrock fallback is off, the task SHALL be reported unhealthy so that ECS replaces it.
8. THE models developers can use in each environment SHALL all be Claude models at version 4.7 or later, so that the `us` endpoint serves every request. These models are every entry in the `gateway.yaml` `models:` list and, in every managed settings policy, the `availableModels` list, the `model` setting, and the `ANTHROPIC_DEFAULT_OPUS_MODEL`, `ANTHROPIC_DEFAULT_SONNET_MODEL`, and `ANTHROPIC_DEFAULT_HAIKU_MODEL` values. An alias such as `sonnet` counts as the model its default resolves to.
9. THE gateway SHALL NOT send requests to the Vertex AI `global` endpoint, so that model requests are processed in the United States. Using `global` would first need confirmation that state data-residency rules allow it.
10. THE gateway SHALL set `auto_include_builtin_models: false`, so that it refuses with `400` any model outside its `models:` list, and every managed settings policy SHALL set `enforceAvailableModels: true` through the `match: {}` catch-all (Requirement 5.12). Each default model in Requirement 5.8 SHALL be in the `models:` list, so new sessions and background tasks start on an allowed model.
11. IF the GCP build's configuration names a Claude model older than version 4.7 THEN that entry SHALL be replaced with the newest model of the same family (Opus, Sonnet, or Haiku) at version 4.7 or later that's enabled in the project, so that no group loses access to a model family.
12. THE managed settings in each environment SHALL include a `match: {}` catch-all policy, so that every signed-in developer, including one who matches no other policy, receives the default models, `enforceAvailableModels: true`, and the content-logging settings in Requirement 9.8.
13. IF the GCP build's managed settings have no catch-all policy THEN the one added for Requirement 5.12 SHALL set only those keys, so that it grants no tool permissions or models beyond the other policies. Who can sign in stays controlled by the IdP registration and `oidc.allowed_email_domains`.
14. WHERE an environment's `bedrock.enabled` setting is `true`, THE gateway SHALL list an Amazon Bedrock upstream in this account after the Vertex AI upstream, in a US region and using only US cross-region inference profiles (`us.anthropic.*`), so that requests move to Bedrock when Vertex AI fails and model processing stays in the United States. Every model in Requirement 5.8 SHALL have a `us.anthropic.*` profile that this account is allowed to invoke, so that a request on any allowed model can move to Bedrock. The AWS organization blocks some models today: its service control policy denies the Fable models, and its Private Marketplace doesn't allow Haiku 5.5's subscription (U4).
15. WHERE an environment's `bedrock.enabled` setting is `false`, THE environment SHALL have no Bedrock upstream, and its task role SHALL have no Bedrock permissions.
16. WHERE an environment's Bedrock fallback is on, THE token refresher SHALL NOT be an essential container, the gateway SHALL start without waiting for it to report healthy, and ECS SHALL restart the token refresher if it exits, so that a failure to get AWS-signed tokens leaves tasks serving through Bedrock instead of taking the service down.

### Requirement 6: Developer sign-in through the IdP

**User Story:** As a developer, I want to sign in to the gateway with my state identity, so that I don't handle API keys or cloud credentials.

#### Acceptance Criteria

1. WHERE the environment is Production, THE gateway SHALL use the existing OIDC client registration with redirect URI `https://claude-gateway.internal.dot.state.oh.us/oauth/callback`.
2. WHERE the environment is Development, THE gateway SHALL use its own OIDC client registration with redirect URI `<Development Public URL>/oauth/callback`, assigned only to the platform team and named testers.
3. THE gateway tasks SHALL be able to reach the IdP's discovery, JWKS, token, and userinfo endpoints, whether the IdP is on the internet or on the state network.
4. WHEN a developer runs `/login` in Claude Code v2.1.195 or later THEN the device sign-in flow SHALL complete and later inference requests SHALL succeed through the gateway.
5. THE group-to-model access rules and managed settings from the GCP build SHALL carry over unchanged, except for the model and catch-all changes Requirements 5.8 and 5.10–5.13 require, unless the team requests other changes.
6. THE gateway SHALL set `session.ttl_hours` to 1 in both environments, so a developer removed from the IdP loses gateway access within one hour.
7. THE OIDC configuration SHALL request refresh tokens (the `offline_access` scope or the IdP's equivalent), so Claude Code renews sessions without asking developers to sign in again each hour.
8. IF the IdP cannot issue refresh tokens THEN the platform team SHALL revisit the session length before Production go-live, because developers would otherwise sign in every hour.
9. WHERE the environment is Production, THE gateway SHALL allow sign-in for the same users the GCP build allows, carried over unchanged: the users and groups its IdP registration is assigned to, its `oidc.allowed_email_domains` setting, and its group rules. WHEN Luke shares the GCP build configuration (G8) THEN, before Production go-live, this document SHALL record who that configuration allows to sign in.

### Requirement 7: Secrets and configuration

**User Story:** As a security reviewer, I want every gateway secret kept in a managed secret store, so that no credential appears in images, source control, Terraform state, or logs.

#### Acceptance Criteria

1. THE deployment SHALL store each environment's JWT signing secret (at least 32 bytes of entropy), OIDC client secret, and database password in AWS Secrets Manager, and SHALL inject them into that environment's tasks through the ECS task definition `secrets` field.
2. THE deployment SHALL NOT share any secret value between environments.
3. THE container images, `gateway.yaml`, Terraform code, Terraform state, and logs SHALL NOT contain secret values.
4. THE `gateway.yaml` template SHALL be kept in version control and deployed only through Terraform.
5. THE runbook SHALL document how to rotate the JWT secret (add the new secret first, wait `session.ttl_hours`, remove the old one), the OIDC client secret, and the database password.

### Requirement 8: Security and least privilege

**User Story:** As a security reviewer, I want the deployment to grant only the access each part needs, because the gateway pushes managed settings that can run commands on developer machines.

#### Acceptance Criteria

1. THE network path of each environment SHALL use three security groups: the load balancer accepts 443 from the state network prefix list, the tasks accept 8080 only from that environment's load balancer, and the database accepts 5432 only from that environment's tasks.
2. THE ECS task execution role SHALL have only ECR pull for the gateway's repositories, CloudWatch Logs write to its environment's log group, and read access to its environment's secrets.
3. THE ECS task role SHALL have only `sts:GetWebIdentityToken`, limited to its environment's Google audience, RS256 signing, and a maximum token lifetime of 3600 seconds.
4. THE IAM roles, security groups, and key policies SHALL NOT give one environment access to the other environment's database, secrets, keys, or logs.
5. THE task definitions, images, and gateway configuration SHALL be changed only through Terraform, and CloudTrail SHALL record each change.
6. WHERE the environment is Production, THE ECS service SHALL have ECS Exec turned off.
7. THE deployment SHALL encrypt each environment's logs, database, secrets, and alert topics at rest with that environment's own customer-managed KMS key, with automatic rotation turned on. THE ECR repositories SHALL use AES-256 encryption, because they're shared between environments and the images contain no secrets. THE load balancer access logs SHALL use S3-managed encryption, the only option Elastic Load Balancing supports for log delivery. State policy doesn't require customer-managed keys; they're a design choice (see the design document).
8. THE containers SHALL run as a non-root user with a read-only root filesystem where the image supports it.
9. THE deployment SHALL tag every resource that supports tags with the tag set in the design document (`Project`, `Environment`, `Owner`, `ManagedBy`, `TerraformStack`), applied through Terraform provider default tags so no resource can be created without them.
10. WHEN an operator applies a change to Production THEN they SHALL apply it with the `AdministratorAccess` permission set from their workstation, only after reviewing the `terraform plan` output and only after the same change passed verification in Development (Requirement 13.4–13.5). Nothing in AWS enforces this order; the release process, plan review, and CloudTrail are the controls. A deployment pipeline with required approvals, or a dedicated Production deployer permission set, is deferred.
11. THE project's ECR repositories (`claude-gateway*`) SHALL use Amazon Inspector enhanced scanning with continuous rescanning, so that each image is checked again when new vulnerabilities are published while Inspector monitors it: for 7 days after it's pushed and for 7 days after it last runs in ECS, Inspector's default. An image running in either environment stays monitored; a stored image that hasn't run for 7 days doesn't.
12. WHEN Inspector reports an active Critical or High finding on an image in the project's repositories THEN a notification SHALL go to Production's warning topic.
13. WHEN an operator promotes an image to Production THEN the promotion SHALL be refused while Inspector reports an active Critical or High finding for that image digest, unless `CHANGELOG.md` records an exception that names the finding ID, the reason, and an expiry date. The promotion SHALL also be refused while Inspector's scan of that digest isn't active, including after its monitoring has expired, because Inspector closes an expired image's findings; such an image is rebuilt instead.
14. WHERE a build step installs packages from a language package registry (npm, PyPI, Maven, Gradle, Cargo, Go, RubyGems, or NuGet), THE build SHALL install them through the ODOT Socket Firewall (`sfw.dot.state.oh.us`), following the ODOT Socket package manager standard. No build step does this today.

### Requirement 9: Observability

**User Story:** As the operations team, I want logs, metrics, and alerts for the gateway, so that we find problems before developers report them.

#### Acceptance Criteria

1. THE gateway and token refresher logs SHALL go to CloudWatch Logs, with retention per Requirement 13.
2. THE ECS cluster SHALL have Container Insights turned on.
3. THE deployment SHALL alarm on: no healthy load balancer targets, fewer healthy targets than the minimum, elevated 5xx responses, fewer running tasks than the minimum, token refresh failures, and RDS CPU, free storage, memory, and connection count thresholds.
4. WHEN an alarm fires, a certificate is renewed, an ECS deployment fails, or RDS reports a failover, failure, or low-storage event THEN a notification SHALL go to that environment's critical or warning SNS topic. Each topic's email recipients SHALL be set in `config/settings.yaml`. Today every topic in both environments sends to `matthew.rogers@dot.ohio.gov`.
5. THE first release SHALL NOT forward gateway telemetry over OTLP unless the project owner requests it.
6. THE load balancer SHALL write access logs to a dedicated S3 bucket with public access blocked and a retention period matching the log retention policy.
7. THE logs and telemetry destinations in both environments SHALL NOT record prompt, response, or tool content, and SHALL hold only metadata: who, when, model, upstream, token counts, latency, and status.
8. THE managed settings the gateway delivers SHALL set `OTEL_LOG_USER_PROMPTS`, `OTEL_LOG_ASSISTANT_RESPONSES`, `OTEL_LOG_TOOL_DETAILS`, `OTEL_LOG_TOOL_CONTENT`, and `OTEL_LOG_RAW_API_BODIES` to `0`, and SHALL NOT turn any of them on.
9. IF a telemetry destination is added later (criterion 5) THEN it SHALL receive only the metadata in criterion 7.
10. THE verification SHALL confirm that a prompt containing a unique marker string, sent through each environment, appears in none of that environment's log groups or load balancer access logs.
11. WHERE the Bedrock fallback is enabled, THE environment SHALL send a warning alert within 5 minutes of Bedrock starting to serve requests, and again when Vertex AI takes them back, so that operators know Vertex AI is failing and that model spend is landing on the AWS bill.
12. THE account's Amazon Bedrock model invocation logging SHALL stay off in the fallback's region, because it would record prompt and response content (criterion 7). The verification SHALL confirm it's off before each environment goes live.
13. WHERE an environment's `gateway.min_tasks` is 2 or more, THE environment SHALL send a warning alert when one of the load balancer's Availability Zones has had no healthy gateway task for 15 minutes, so that operators know before ELB removes that zone's load balancer node, which it does about 2 hours after the zone's last target is gone (Requirement 1.7).

### Requirement 10: Infrastructure as code

**User Story:** As the platform team, I want the whole deployment defined as code, so that we can review, repeat, and remove it.

#### Acceptance Criteria

1. THE project SHALL define every AWS resource this spec creates in Terraform. Because no state bucket exists yet, THE project SHALL create one in DOT-Web-Internal: versioned, encrypted, public access blocked, TLS-only, and protected from deletion, with S3-native state locking.
2. THE Terraform code SHALL build both environments from one shared module. The environments SHALL differ only in their sections of `config/settings.yaml` (Requirement 10.6) and, once the code is tagged in Git, in the module version Production pins. Each SHALL have its own Terraform state file.
3. The Transit Gateway, prefix lists, Resolver rules, and Route 53 Profile belong to DOT Netops. This code SHALL reference them by ID and SHALL NOT modify them. The Connected VPC SHALL be created by this project's network stack (Requirement 14).
4. WHEN the code is applied with the required inputs THEN it SHALL produce a working environment without manual console steps, except steps that need other teams (Transit Gateway routing, DNS records, GCP federation, IdP registrations) and entering the OIDC client secret.
5. WHEN an environment is destroyed THEN Terraform SHALL remove only the resources that environment's code created, and SHALL require an explicit override to delete the RDS instance and load balancer.
6. THE project's non-secret settings for every stack and both environments SHALL live in one file, `config/settings.yaml`, which each Terraform stack reads. A value not yet decided SHALL be `null`, and a stack SHALL refuse to apply while a value it needs is `null`. WHEN the file is edited THEN `config/validate.ps1` SHALL be run, and it SHALL fail on secret-like keys and on invalid or inconsistent values, and list the values still pending.

### Requirement 11: Verification and handoff

**User Story:** As the requesting team, I want clear proof that each environment works end to end and instructions for developers, so that we can open the service to users.

#### Acceptance Criteria

1. THE verification SHALL confirm that each hostname resolves only to private addresses from a state network machine.
2. THE verification SHALL confirm that `GET /.well-known/oauth-authorization-server` returns an `issuer` equal to the environment's Public URL.
3. THE verification SHALL confirm that `POST /oauth/device_authorization` succeeds, which shows PostgreSQL is reachable and writable.
4. THE verification SHALL confirm that a developer completes `/login` and gets a model response through Vertex AI.
5. THE verification SHALL confirm that a streaming response with a silent period longer than 60 seconds completes without being dropped by the load balancer.
6. THE handoff SHALL include developer setup instructions (minimum Claude Code version, the gateway URL settings, the certificate fingerprint, and `NO_PROXY` guidance) and a runbook covering releases, upgrades, secret rotation, certificate renewal, scaling, database replacement (from a backup or with a new empty instance), full environment rebuild, and teardown.
7. THE resilience tests SHALL confirm, before Production go-live, that: stopping one task does not interrupt service beyond requests in flight on that task; a forced RDS Multi-AZ failover (reboot with failover) does not fail signed-in developers' inference requests; and a scale-out from 2 to 4 tasks and back completes without errors.
8. WHEN DOT Netops reports the Transit Gateway routing complete THEN, before either environment is deployed, verification SHALL confirm that a test task in the app subnets reaches the internet over TCP 443 and resolves a `dot.state.oh.us` name through the shared Resolver rule.
9. THE verification SHALL confirm, in each environment, that a request for a Claude model older than 4.7 is refused with `400`, and that a new session's first request, a background task, and a request on each default model succeed without a model error.
10. WHERE the Bedrock fallback is enabled, THE verification SHALL confirm in Development that requests succeed through Bedrock while the Vertex AI upstream is made to fail, and that the warning alert in Requirement 9.11 arrives.

### Requirement 12: Size and cost

**User Story:** As the budget owner, I want each environment sized to its purpose, so that we pay for what the service needs and nothing more.

#### Acceptance Criteria

1. THE design document SHALL include an itemized monthly cost estimate for each environment and a combined total.
2. THE deployment SHALL reuse the shared DOT Netops resources (Transit Gateway, central egress, prefix lists, Resolver rules, Route 53 Profile). It SHALL NOT create a NAT gateway, internet gateway, or VPC interface endpoints, and its only Transit Gateway resource SHALL be the one VPC attachment.
3. THE design SHALL state the chosen availability settings and the cost of the next size up for Production compute and database.
4. THE gateway SHALL run without spend limits (no `admin` block in `gateway.yaml`), and this project SHALL NOT set up a GCP budget alert. Vertex AI spend is reviewed from the monthly GCP bill, and Bedrock fallback spend from the monthly AWS bill. IF spend limits are turned on later THEN Requirement 15.3 SHALL apply.

### Requirement 13: Production and Development environments

**User Story:** As the platform team, I want a Development environment that matches Production in structure, so that we can test gateway upgrades and configuration changes before developers depend on them.

#### Acceptance Criteria

1. THE deployment SHALL consist of two independent environments, Production and Development, both in DOT-Web-Internal (`577881328002`). Each SHALL have its own ECS cluster and service, load balancer, certificate, hostname, RDS instance, secrets, IAM roles, security groups, KMS key, log groups, alarms, SNS topics, and Terraform state.
2. THE environments SHALL use these hostnames: Production `claude-gateway.internal.dot.state.oh.us`, Development `claude-gateway-dev.internal.dot.state.oh.us`.
3. THE deployment SHALL give each environment its own OIDC client registration and its own Google federation trust (task role ARN, workload identity provider, and service account).
4. THE build SHALL create each container image once, push it to the shared ECR repositories, and deploy it to Development by digest. WHERE the environment is Production, THE ECS service SHALL run only image digests that passed verification in Development.
5. WHEN a Terraform module or configuration change is made THEN the operator SHALL apply it to Development and verify it there before applying it to Production.
6. THE environments SHALL use these sizes and settings:

| Setting | Production | Development |
| - | - | - |
| Gateway tasks | Minimum 2, maximum 4 | Minimum 1, maximum 2 |
| RDS | `db.t4g.small`, Multi-AZ | `db.t4g.micro`, Single-AZ |
| Backup retention | 14 days | 7 days |
| Log retention (CloudWatch Logs and ALB access logs) | 30 days | 30 days |
| Enhanced Monitoring (RDS) | On, 60 seconds | Off |
| Alert recipients (critical and warning) | `matthew.rogers@dot.ohio.gov` | `matthew.rogers@dot.ohio.gov` |
| Vertex AI upstream | `us` only (Requirement 5.1) | Same as Production |
| Models | Claude 4.7 and later only (Requirement 5.8) | Same as Production |
| Bedrock fallback | On (`bedrock.enabled: true`), can be turned off (Requirements 5.14, 5.15) | On, so failover is tested here first |
| Users | All developers | Platform team and named testers |
| Resilience tests (Requirement 11.7) | Required before go-live | Not required |

7. THE network and IAM boundaries SHALL NOT let Development reach Production's database, secrets, or KMS key, or let Production reach Development's.

### Requirement 14: Network

**User Story:** As the platform team, I want a VPC that this project owns and that reaches the state network and the internet through the DOT Netops Transit Gateway, so that both environments have a private, routable place to run.

#### Acceptance Criteria

1. THE Connected VPC SHALL use the CIDR block `10.231.230.0/23` assigned by DOT Netops, IPv4 only, with DNS resolution and DNS hostnames turned on. Both environments SHALL share it.
2. THE VPC SHALL have subnets in exactly two Availability Zones: AZ1 (`use2-az1`) within `10.231.230.0/24` and AZ2 (`use2-az2`) within `10.231.231.0/24`. Each Availability Zone SHALL have four subnet tiers: app (gateway tasks), load balancer, data (RDS), and Transit Gateway attachment.
3. THE VPC SHALL have no internet gateway, NAT gateway, or egress-only internet gateway, and no subnet SHALL assign public IP addresses.
4. THE app subnets SHALL route `0.0.0.0/0` to `tgw-06ff2337c6cc6fb3e`. THE load balancer subnets SHALL route only the state network prefix list `pl-0082be12f935f8c02` to the Transit Gateway, so the load balancers have no internet route. THE data and Transit Gateway attachment subnets SHALL have only the local route.
5. THE app subnets' route table SHALL use an S3 gateway endpoint whose policy allows only reads from the us-east-2 ECR image layer bucket.
6. THE Transit Gateway VPC attachment SHALL use only the two Transit Gateway attachment subnets, with DNS support turned on.
7. WHEN the attachment is created THEN DOT Netops SHALL associate it with a Transit Gateway route table and propagate `10.231.230.0/23` to the route tables the state network and the shared services VPC use, before either environment is deployed.
8. THE VPC SHALL be associated with the shared Resolver rules `rslvr-rr-bf8731d3e8a64c6f9` (`dot.state.oh.us`) and `rslvr-rr-cb95102f13704e90a` (`proxyoit.ohio.gov`), and with Route 53 Profile `rp-6c18176043df4437`.
9. THE VPC SHALL send flow logs for all accepted and rejected traffic to CloudWatch Logs, retained 30 days.
10. THE VPC's default security group SHALL have no rules, so no resource can use it by accident.
11. THE network SHALL be defined in its own Terraform stack and state file, applied after the bootstrap stack and before either environment. The environment stacks SHALL read its outputs and SHALL NOT change it.

### Requirement 15: Recovery

**User Story:** As the operations team, I want an agreed recovery target for failures that automatic recovery doesn't fix, so that we know how fast Production must come back and can test it.

#### Acceptance Criteria

1. IF Production fails in a way that automatic recovery does not fix, such as loss of the database or a need to rebuild the environment from Terraform, THEN the platform team SHALL restore service in us-east-2 within 1 hour.
2. THE recovery plan SHALL NOT set a data-loss target, because the database holds only pending sign-ins and rate-limit counters. Recovery MAY use a new, empty database, which the gateway prepares with its own migrations at boot.
3. IF gateway spend limits are turned on later THEN the platform team SHALL revisit criterion 2, because spend counters would then live in the database.
4. THE recovery plan SHALL cover failures within us-east-2 only. A region-wide outage of us-east-2 is out of scope, because this account's DOT Netops connection is in us-east-2 and running in another region would need Netops connectivity there first.
5. THE restore drill SHALL, before Production go-live, time both replacement methods against the 1-hour target without affecting live service and without crossing between environments (Requirement 13.7): restoring Production's latest backup to a separate instance inside Production's network and IAM boundary, and replacing Development's database with a new empty instance through Terraform.

## Open questions

### GCP team (with Luke)

G5 and G6 were answered on November 23, 2026 from Google's documentation and the decision to use the `us` endpoint. G7 was answered the same day by the decision to assume Google's published default quotas; see Confirmed environment. Question numbers are kept so earlier references still match.

| # | Question | Why it matters |
| - | - | - |
| G1 | Can you create a Workload Identity pool in the Vertex AI project, with one OIDC provider per environment that trusts this AWS account's issuer, `https://a13f4a62-0824-49a9-9611-a9e1aeefcd79.tokens.sts.global.api.aws`? The design has the exact `gcloud` commands. | Needed for any Vertex AI call from AWS. |
| G2 | Is the org policy `constraints/iam.workloadIdentityPoolProviders` set? If so, can this account's outbound issuer URL, `https://a13f4a62-0824-49a9-9611-a9e1aeefcd79.tokens.sts.global.api.aws`, be added? `https://sts.amazonaws.com` doesn't cover it, because the design uses an OIDC provider. Is the project inside a VPC Service Controls perimeter? | Either can block the federation even when the pool is set up correctly. The constraint is checked when the provider is created, so it has to allow the issuer first. With VPC Service Controls, we'd supply the central egress public IPs from DOT Netops. |
| G3 | Which service account does the gateway use for Vertex AI today? Should Development use its own service account (recommended), and its own GCP project? | Separates Development usage, quota, and billing from Production, and lets each be revoked on its own. |
| G4 | Which Claude models at version 4.7 or later are enabled in Model Garden for this project, on the `us` multi-region endpoint? Both environments use only `us` and offer only Claude 4.7 and later. | Sets each environment's model list and default models, and which newer model replaces any older one in the GCP build's configuration (Requirements 5.8 and 5.11). |
| G8 | Can Luke share the GCP build artifacts: `gateway.yaml`, Dockerfile, the pinned Claude Code version, the IdP issuer and client ID, and the GCP project ID and project number? Which users or groups is the Production OIDC registration assigned to in the IdP, and what does `oidc.allowed_email_domains` allow? | Lets us reuse tested config instead of rebuilding it. Production sign-in access is carried over from the GCP build, so it must be recorded before go-live (Requirement 6.9). |
| G9 | Who administers the OIDC client registrations in the IdP? Can they create a second registration for Development with redirect URI `https://claude-gateway-dev.internal.dot.state.oh.us/oauth/callback`, assigned only to testers? | Requirement 6.2. |

### User

Every user question but U4 is answered. Question numbers are kept so earlier references still match.

- U1 (network approach) is answered: this project builds its own VPC.
- U2 (tag values) is answered: `Owner` is `odot-platform-team`, and there's no `CostCenter` tag.
- U3 (Amazon Bedrock as a fallback) is answered: yes, in both environments, with a setting to turn it off (Requirements 5.14 to 5.16).

| # | Question | Why it matters |
| - | - | - |
| U4 | If `models.allowed` (G4, G8) includes a model the AWS organization blocks on Bedrock, ask the organization's administrators, who run the management account `538276462496`, to unblock it before go-live. Two blocks are known: the explicit Bedrock deny on Fable 5, 5.1, and 5.2 in service control policy `p-5ohq3ei8`, and the Private Marketplace, which doesn't allow Haiku 5.5's Marketplace subscription. `verify/bedrock-models.ps1` names whichever block refuses a model. Nothing is needed if every allowed model answers. Raised December 8, 2026 for Fable, and widened December 9, 2026 for the Private Marketplace | Requirement 5.14: while the fallback is on, every allowed model must be one Bedrock serves in this account. Otherwise a request on a blocked model fails whenever Vertex AI fails, including during a Google token failure (Requirement 5.16), while every other model keeps working through Bedrock |

### DOT Netops

N1, N2, N4, N5, and N6 are answered or resolved. N1, N5, and N6 were resolved on November 23, 2026 from the RAM share, AWS, and tests from the admin workstation; see Confirmed environment. Question numbers are kept so earlier references still match.

One request remains. It's an action only the Transit Gateway owner can take, not a question.

| # | Request | Why it matters |
| - | - | - |
| N3 | Associate the attachment `claude-gateway` (`tgw-attach-0f0dfd97dca1a604f`, created by the network stack on November 24, 2026) with your spoke route table and propagate `10.231.230.0/23` into the route tables that carry state network and shared services VPC traffic, the same way you did for your own `10.231.120.0/23` VPC. Please confirm that the spoke route table sends `0.0.0.0/0` to the shared services VPC, and that no state network firewall rule blocks TCP 443 to `10.231.230.0/23`. | Default association and propagation are off on the Transit Gateway, so the attachment carries no traffic until Netops does this. A traceroute showed the state network didn't route `10.231.230.0/23` into AWS. Progress: the attachment was associated by December 1, 2026 (item 1), and on December 3, 2026 HTTPS from the state network reached the us-east-2a load balancer subnet and back (items 2 and 4, for that subnet). Still open: internet egress, which got no replies from public addresses on December 1 and 3 (item 3), and the us-east-2b load balancer subnet, which has no load balancer node to test. |
