# Claude Code gateway on AWS: what we need from the IdP administrators

**For:** the administrators of the Claude Code gateway's OIDC client registrations
**From:** Matthew Rogers, ODOT (matthew.rogers@dot.ohio.gov)
**Date:** November 24, 2026

## Background

ODOT's Claude Code gateway is moving from Google Cloud to the ODOT AWS account DOT-Web-Internal. Claude Code connects only to a gateway with a private address, and OIT has no private network connection to Google Cloud yet. Developers sign in to the gateway through the IdP with OpenID Connect, as they do in the GCP build.

There are two environments, each with its own registration:

| Environment | Redirect URI | Registration |
| - | - | - |
| Production | `https://claude-gateway.internal.dot.state.oh.us/oauth/callback` | The existing one from the GCP build |
| Development | `https://claude-gateway-dev.internal.dot.state.oh.us/oauth/callback` | A new one (G9) |

Please reply by email. Never send a client secret by email, chat, ticket, or file; [Client secrets](#client-secrets) explains how they're handed over.

## Production: the existing registration

Production keeps the GCP build's hostname, so it reuses that build's registration.

1. Confirm that the registration's redirect URI is `https://claude-gateway.internal.dot.state.oh.us/oauth/callback`.
2. Tell us which users and groups the registration is assigned to (G8). Production keeps that assignment unchanged, so please don't change it. We record it before go-live.
3. Later, add a new client secret to this registration for the AWS gateway, as described in [Client secrets](#client-secrets). Don't remove or change the existing secret, because the GCP build still uses it.

## Development: a new registration (G9)

Please create a new OIDC web application registration:

- Redirect URI `https://claude-gateway-dev.internal.dot.state.oh.us/oauth/callback`.
- The same scopes and group claims as the Production registration.
- Assigned only to the platform team and the testers we name. Other developers keep using Production.
- No client secret yet. If the IdP creates one automatically, don't send it; it's replaced at handover.

Then send us its client ID and the issuer URL. Neither is secret.

## Refresh tokens (both registrations)

A gateway session lasts 1 hour, so a developer removed from the IdP loses access within an hour. Claude Code renews the session without prompting, using a refresh token that the gateway asks for with the `offline_access` scope.

Please confirm that both registrations get refresh tokens when the gateway requests `offline_access`, or tell us your IdP's equivalent scope. Without refresh tokens, developers would sign in again every hour, and we'd revisit the session length before go-live.

## Client secrets

Each environment's client secret is stored only in AWS Secrets Manager. It's never sent by email, chat, ticket, or file, and nobody keeps another copy.

1. When an environment's secret store exists in AWS, we'll set up a call with you. Development comes first.
2. On the call, which isn't recorded, you generate the client secret and show it on your shared screen. Production gets a new secret on its existing registration; Development gets its first.
3. Our operator enters it directly into AWS Secrets Manager and confirms that it's saved. You can then close the page.
4. Tell us the secret's expiry date, if it has one, so we can replace it before then.

We'll tell you when a test sign-in works. If it doesn't, we'll set up another call to replace the secret.
