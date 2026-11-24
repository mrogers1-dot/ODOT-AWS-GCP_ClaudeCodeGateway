# Claude Code gateway on AWS: what we need from the GCP team

**For:** Luke and the GCP team that runs the Claude Code gateway's Vertex AI project
**From:** Matthew Rogers, ODOT (matthew.rogers@dot.ohio.gov)
**Date:** November 24, 2026

## Background

ODOT built a Claude Code gateway in Google Cloud, but OIT has no private network connection to Google Cloud yet, and Claude Code connects only to a gateway with a private address. So we're hosting the gateway in the ODOT AWS account DOT-Web-Internal (`577881328002`, region `us-east-2`), which is reachable from the state network. The gateway keeps sending model requests to Claude on Vertex AI in your project, over HTTPS.

There are two environments, Production and Development. Each one authenticates to Google with Workload Identity Federation, using short-lived tokens that AWS signs for that environment's task role. No service account key is created or stored anywhere.

We need answers to the questions below, and the federation set up with the [commands](#commands). Please reply by email. Don't send secrets: if a file you share contains a client secret, signing key, or password, remove the value first.

## Questions

| # | Question | Why we ask |
| - | - | - |
| G1 | Can you create a Workload Identity pool in the Vertex AI project, with one OIDC provider per environment that trusts this AWS account's issuer, `https://a13f4a62-0824-49a9-9611-a9e1aeefcd79.tokens.sts.global.api.aws`? The [commands](#commands) are below. | Needed for any Vertex AI call from AWS. |
| G2 | Is the org policy `constraints/iam.workloadIdentityPoolProviders` set? If so, can this account's issuer URL, `https://a13f4a62-0824-49a9-9611-a9e1aeefcd79.tokens.sts.global.api.aws`, be added? `https://sts.amazonaws.com` doesn't cover it, because these are OIDC providers, not AWS providers. Is the project inside a VPC Service Controls perimeter? | Either can block federation even when the pool is set up correctly. The constraint is checked when a provider is created, so it has to allow the issuer first. If there's a perimeter, we'll send the public IP addresses our traffic leaves from. |
| G3 | Which service account does the gateway use for Vertex AI today? Can Development use its own service account (we recommend it), and should it have its own GCP project? | A separate service account separates Development's usage, quota, and billing from Production's, and lets each be revoked on its own. |
| G4 | Which Claude models at version 4.7 or later are enabled in Model Garden for this project, on the `us` multi-region endpoint? | Both environments use only the `us` endpoint and offer only Claude 4.7 and later, the models it serves. The answer sets each environment's model list and default models, and which newer model replaces any older one in the GCP build's configuration. |
| G8 | Can you share the GCP build's `gateway.yaml`, its Dockerfile, the pinned Claude Code version, the IdP issuer and client ID, and the GCP project ID and project number? Which users or groups is the Production OIDC registration assigned to in the IdP, and what does `oidc.allowed_email_domains` allow? | We'd reuse your tested configuration instead of rebuilding it. Production sign-in carries over unchanged from the GCP build, so we have to record who it allows before go-live. |
| G9 | Who administers the OIDC client registrations in the IdP? | Development needs its own registration, and we need a few confirmations about Production's. We'll send the administrators a separate request. |

## Values

| Value | Production | Development |
| - | - | - |
| AWS task role, the only subject each provider accepts | `arn:aws:iam::577881328002:role/claude-gateway-prod-task` | `arn:aws:iam::577881328002:role/claude-gateway-dev-task` |
| Workload Identity pool | `aws-dot-web-internal`, one pool for both environments | Same pool |
| Workload Identity provider ID | `claude-gateway-prod` | `claude-gateway-dev` |
| Service account | The existing Vertex AI service account (G3) | A new service account, for example `claude-gateway-dev@<project>.iam.gserviceaccount.com` (G3) |
| Service account's role | `roles/aiplatform.user` on its Vertex AI project, and nothing else | Same as Production |
| Vertex AI endpoint and models | `us` multi-region only, Claude 4.7 and later only (G4) | Same as Production |

Both providers trust the same issuer, `https://a13f4a62-0824-49a9-9611-a9e1aeefcd79.tokens.sts.global.api.aws`. It's fixed for this AWS account. Its discovery document and key set are public and offer RS256.

The tokens the gateway sends to Google STS have these claims:

- `iss`: the issuer above.
- `sub`: the environment's task role ARN from the table.
- `aud`: `https://iam.googleapis.com/projects/<PROJECT_NUMBER>/locations/global/workloadIdentityPools/aws-dot-web-internal/providers/claude-gateway-<env>`, the provider's full resource name. The commands leave `--allowed-audiences` unset, so the provider accepts this audience by default.
- Signed with RS256, and valid for 1 hour.

## Commands

Set `PROJECT_ID` and `PROJECT_NUMBER` to the project that will hold the pool. Create the pool once, then run the other two commands once per environment, with `ENV` set to `prod` or `dev` and `SA_EMAIL` set to that environment's service account.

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
  --member="principal://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/aws-dot-web-internal/subject/arn:aws:iam::577881328002:role/claude-gateway-${ENV}-task"
```

If Development's service account is in a different project from the pool, run the last command with `--project` set to the service account's project. `PROJECT_NUMBER` in `--member` stays the pool's project.

## Checks

Please also confirm:

- Each service account has `roles/aiplatform.user` on its Vertex AI project, and no other role there. A custom role with only `aiplatform.endpoints.predict` is fine instead, if you prefer a narrower one.
- The `sts.googleapis.com`, `iamcredentials.googleapis.com`, and `aiplatform.googleapis.com` APIs are enabled.
- If the org policy `constraints/iam.workloadIdentityPoolProviders` is set, it lists this account's exact issuer URL before the providers are created (G2).
- If VPC Service Controls are on, the perimeter allows these identities, or the public IP addresses our traffic leaves from, which we'll measure and send (G2).
- The Claude models the gateway will offer, all 4.7 or later, are enabled on the `us` endpoint (G4). We're assuming Google's published default quotas there.

## What happens next

When the pool and providers exist, we run a one-off test from each environment. It gets an AWS token, exchanges it at Google STS, impersonates the environment's service account, and calls Vertex AI's `count-tokens` method. In Development, it also checks that a token meant for Production's provider is refused. We'll send you the results.
