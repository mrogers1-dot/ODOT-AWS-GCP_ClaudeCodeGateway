<!--
Maintainer note. The Markdown preview hides this comment, so copying from the preview
leaves it out of the email. Copy from the preview, not the raw text, so the table pastes
into Outlook as formatting. Attach docs/handoff-gcp.md, which has the questions in full
and the gcloud commands. Drafted December 9, 2026. The first request's send date wasn't
recorded (task 2); add it to the first sentence if you have it.
-->

**To:** Luke and the GCP team
**Subject:** Claude Code gateway on AWS: following up on our questions (G1–G4, G8, G9)

Hi Luke,

I'm following up on the questions I sent about hosting the Claude Code gateway in AWS. The request is attached again, with the setup commands.

The AWS side is now built and tested. The network, load balancers, certificates, and DNS names are live on the state network, and the gateway image is built and verified. A test of the keyless sign-in from AWS to Google Cloud is written, and it runs as soon as your side exists. Everything left needs your answers.

Each answer unblocks something on its own, so a partial reply helps:

| Question | What it unblocks |
| - | - |
| G8: the pinned Claude Code version | Publishing the gateway image. It's a single version number |
| G1 and G2: the Workload Identity pool and providers, and whether the org policy `constraints/iam.workloadIdentityPoolProviders` or a VPC Service Controls perimeter would block them | Any call from AWS to Vertex AI. If the org policy is set, it must list our issuer, `https://a13f4a62-0824-49a9-9611-a9e1aeefcd79.tokens.sts.global.api.aws`, before the providers are created |
| G3: the service account Production uses today, whether Development can have its own, and whether Development gets its own GCP project | The sign-in test in each environment, which impersonates that account |
| G4: the Claude models at version 4.7 or later that are enabled on the `us` endpoint | Each environment's model list |
| The rest of G8: `gateway.yaml`, the Dockerfile, the IdP issuer and client ID, the project ID and number, who the Production sign-in registration is assigned to, and what `oidc.allowed_email_domains` allows | The gateway's configuration and sign-in |
| G9: who administers the IdP's sign-in registrations | Our request for a Development registration, which is written and ready to send |

Once the pool and providers exist, we'll run the sign-in test from each environment and send you the results. If a 30-minute call is easier than email, I'm glad to set one up.

Please don't send secrets by email. If a file you share holds a client secret, signing key, or password, remove the value first.

Thanks,

Matthew Rogers
ODOT, matthew.rogers@dot.ohio.gov
