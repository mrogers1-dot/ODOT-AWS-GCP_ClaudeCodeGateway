# Claude Code gateway on AWS: routing request for DOT Netops (N3)

**For:** DOT Netops, owners of the Transit Gateway `tgw-06ff2337c6cc6fb3e`
**From:** Matthew Rogers, ODOT (matthew.rogers@dot.ohio.gov)
**Date:** November 24, 2026

## Background

ODOT's Claude Code gateway is moving from Google Cloud to the ODOT AWS account DOT-Web-Internal (`577881328002`, region `us-east-2`). Developers on the state network reach it over HTTPS, and it reaches the internet through your shared services VPC.

On November 24, 2026 we created the VPC `claude-gateway` in the block you assigned, `10.231.230.0/23`, and attached it to your Transit Gateway. The Transit Gateway accepted the attachment, but default route table association and propagation are off, so the attachment carries no traffic until you route it. This is the only thing we need from you. Your earlier answers, the RAM share, and our tests settled everything else.

Please reply by email when it's done, or with any questions. Nothing in this request is secret.

## What we need (N3)

1. Associate the attachment `tgw-attach-0f0dfd97dca1a604f` with the Transit Gateway route table you use for spoke VPCs, the same way you did for your own `10.231.120.0/23` VPC.
2. Propagate `10.231.230.0/23` into the route tables that carry state network traffic and shared services VPC return traffic.
3. Confirm that the spoke route table sends `0.0.0.0/0` to the shared services VPC.
4. Make any firewall or on-premises route changes so that `10.0.0.0/8` and `192.168.0.0/16` reach `10.231.230.0/23` on TCP 443, and confirm that no state network firewall rule blocks it. Developers connect only to the load balancer subnets, `10.231.230.128/26` and `10.231.231.128/26`, if you'd rather open just those.

## The attachment

| Item | Value |
| - | - |
| Attachment | `claude-gateway`, `tgw-attach-0f0dfd97dca1a604f`, state `available`, no route table association yet |
| Account | DOT-Web-Internal, `577881328002` |
| VPC | `claude-gateway`, `vpc-0ddd1300bbf50e43d`, `10.231.230.0/23` |
| Attachment subnets | `10.231.230.224/28` (`use2-az1`), `10.231.231.224/28` (`use2-az2`) |
| Attachment options | DNS support on, appliance mode off |

## Our routes, for reference

These are already in place on our side. We don't change your Transit Gateway, route tables, prefix lists, or Resolver rules; we only associate with them.

| Subnets | Routes |
| - | - |
| App: `10.231.230.0/25`, `10.231.231.0/25` (gateway tasks) | Local; `0.0.0.0/0` to `tgw-06ff2337c6cc6fb3e`; S3 in us-east-2 through a gateway endpoint |
| Load balancer: `10.231.230.128/26`, `10.231.231.128/26` | Local; `pl-0082be12f935f8c02` (the state network) to `tgw-06ff2337c6cc6fb3e`. No internet route |
| Data: `10.231.230.192/27`, `10.231.231.192/27` | Local only |
| Attachment: `10.231.230.224/28`, `10.231.231.224/28` | Local only |

The VPC is also associated with your Resolver rules for `dot.state.oh.us` and `proxyoit.ohio.gov` and with your Route 53 Profile "netops-dns".

## How we'll check it

Today, a traceroute from our admin workstation to `10.231.230.10` reaches `10.16.7.130` and then stops at `10.16.3.2`. A traceroute to your VPC (`10.231.121.57`) takes the same path to `10.16.7.130` and then continues into AWS. Once routing is in place, we expect traffic for `10.231.230.0/23` to continue into AWS the same way, and the attachment to show a route table association. We'll then test the full path from a developer workstation to the gateway, and from the gateway to the internet.

## Egress, for reference

You told us nothing blocks Google or the IdP, so this list is for troubleshooting, or in case filtering is added later. Everything leaves through your shared services VPC except the S3 layer bucket, which stays inside AWS through the gateway endpoint.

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

"Gateway" and "token-refresher" are the gateway's containers, and "Fargate agent" is AWS starting them. The identity provider's hosts come from its issuer URL, which we don't have yet; we'll send them when we do.
