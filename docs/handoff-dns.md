# Claude Code gateway on AWS: DNS records

**For:** Matt Rogers, who creates the records
**Date:** December 3, 2026

The gateway needs four DNS records, all CNAMEs, two per environment. No A records are needed.

`dot.state.oh.us` exists in two separate copies, and each record goes in only one of them:

- **Internal copy,** on the AD DNS servers (DOTADS06 and the other domain controllers). State network machines use this one. The two hostname CNAMEs go here.
- **Public copy,** on NS11 and NS12 (`ns1.dot.state.oh.us` and `ns12.dot.state.oh.us` on the internet). The two certificate validation CNAMEs go here, because AWS Certificate Manager (ACM) checks them from the internet.

`sfw.dot.state.oh.us` already works this way: its certificate validation record is in the `sfw` folder on NS11, and its hostname CNAME is on the internal servers.

## The records

| # | Name | Type | Value | Server | Keep |
| - | - | - | - | - | - |
| 1 | `_0fd20e00e3dc4a8c376c79afd5011216.claude-gateway-dev.internal.dot.state.oh.us.` | CNAME | `_be5d5747a7501c8fb5d20ea14fc66a3f.wzccmgtwzk.acm-validations.aws.` | NS11 (public) | Permanently |
| 2 | `_60595e3ebe70d013a5d48d115325fa99.claude-gateway.internal.dot.state.oh.us.` | CNAME | `_1a97163e865dd45bc64b68594a242ef7.wzccmgtwzk.acm-validations.aws.` | NS11 (public) | Permanently |
| 3 | `claude-gateway-dev.internal.dot.state.oh.us` | CNAME | Development's load balancer DNS name | DOTADS06 (internal) | While Development runs |
| 4 | `claude-gateway.internal.dot.state.oh.us` | CNAME | Production's load balancer DNS name | DOTADS06 (internal) | While Production runs |

| # | Status |
| - | - |
| 1 | Created on NS11 and NS12 on December 3, 2026. Development's certificate was issued at 10:24 AM and expires June 19, 2027 unless its load balancer uses it before then |
| 2 | Created on NS11 and NS12 on December 3, 2026. Production's certificate was issued at 10:24 AM and expires June 19, 2027 unless its load balancer uses it before then |
| 3 | Waiting for Development's deployment (task 14), which creates its load balancer |
| 4 | Waiting for Production's deployment (task 18), which creates its load balancer |

## Getting the values

Run these from the repository root, signed in with `aws sso login --profile dot-web-internal`. Set the profile file first, in the same terminal:

```powershell
$env:AWS_CONFIG_FILE = "$PWD\.aws\config"
```

**Records 1 and 2** come from each environment's `acm_validation_records` output, once its certificate is requested. Both have been requested, and their values are in the table above. To read them again:

```powershell
terraform -chdir=infra\envs\dev output -json acm_validation_records
terraform -chdir=infra\envs\prod output -json acm_validation_records
```

To request a certificate again, for example after a timeout, see [Troubleshooting](#troubleshooting).

**Records 3 and 4** come from each environment's `alb_dns_name` output, after its full apply:

```powershell
terraform -chdir=infra\envs\dev output -raw alb_dns_name
terraform -chdir=infra\envs\prod output -raw alb_dns_name
```

The value looks like `internal-claude-gateway-dev-alb-1234567890.us-east-2.elb.amazonaws.com`.

## Records 1 and 2: certificate validation, on NS11 (public)

Both values come from the `acm_validation_records` outputs. Both records were created on December 3, 2026, and both certificates were issued the same day. The steps below are kept for rebuilding a record. A new certificate request must find its record within 72 hours, or ACM marks it `VALIDATION_TIMED_OUT`; see [Troubleshooting](#troubleshooting).

In the zone `dot.state.oh.us`, each record sits two folders down: `internal`, then the hostname's first label. Only the record's own first label goes in the **Alias name** box.

| | Record 1 (Development) | Record 2 (Production) |
| - | - | - |
| Folder under `internal` | `claude-gateway-dev` | `claude-gateway` |
| Alias name | `_0fd20e00e3dc4a8c376c79afd5011216` | `_60595e3ebe70d013a5d48d115325fa99` |
| FQDN box must read | `_0fd20e00e3dc4a8c376c79afd5011216.claude-gateway-dev.internal.dot.state.oh.us.` | `_60595e3ebe70d013a5d48d115325fa99.claude-gateway.internal.dot.state.oh.us.` |
| FQDN for target host | `_be5d5747a7501c8fb5d20ea14fc66a3f.wzccmgtwzk.acm-validations.aws.` | `_1a97163e865dd45bc64b68594a242ef7.wzccmgtwzk.acm-validations.aws.` |

### In DNS Manager

Do these steps once for record 1, then again for record 2, with that record's column above.

1. Open DNS Manager and select **NS11**.
2. Expand **Forward Lookup Zones**, then **dot.state.oh.us**.
3. If there's no `internal` folder under `dot.state.oh.us`, right-click **dot.state.oh.us** and choose **New Domain...**. Type `internal` and choose **OK**. Choose **New Domain**, not **New Delegation**. You need this only once.
4. If the record's folder isn't under **internal** yet, right-click **internal** and choose **New Domain...**. Type the folder name from the table (`claude-gateway-dev` or `claude-gateway`) and choose **OK**.
5. Right-click that folder and choose **New Alias (CNAME)...**.
6. In **Alias name**, paste the alias name from the table. It starts with an underscore and has no dots.
7. Check the **Fully qualified domain name (FQDN)** box under it. It must read exactly as in the table. If it shows `dot.state.oh.us` twice, or the hostname twice, cancel and start this record again.
8. In **Fully qualified domain name (FQDN) for target host**, paste the target from the table, ending in `.acm-validations.aws.`.
9. Choose **OK**.

### Or in PowerShell

The same two records, run where DNS Manager runs. PowerShell creates the folders on its own:

```powershell
Add-DnsServerResourceRecordCName -ComputerName NS11 -ZoneName dot.state.oh.us `
  -Name '_0fd20e00e3dc4a8c376c79afd5011216.claude-gateway-dev.internal' `
  -HostNameAlias '_be5d5747a7501c8fb5d20ea14fc66a3f.wzccmgtwzk.acm-validations.aws.'
Add-DnsServerResourceRecordCName -ComputerName NS11 -ZoneName dot.state.oh.us `
  -Name '_60595e3ebe70d013a5d48d115325fa99.claude-gateway.internal' `
  -HostNameAlias '_1a97163e865dd45bc64b68594a242ef7.wzccmgtwzk.acm-validations.aws.'
```

### Make sure NS12 has them too

The internet asks NS11 and NS12 in turn, so both need the records. Check NS12:

```powershell
Get-DnsServerResourceRecord -ComputerName NS12 -ZoneName dot.state.oh.us -Name '_0fd20e00e3dc4a8c376c79afd5011216.claude-gateway-dev.internal'
Get-DnsServerResourceRecord -ComputerName NS12 -ZoneName dot.state.oh.us -Name '_60595e3ebe70d013a5d48d115325fa99.claude-gateway.internal'
```

If they aren't there after 15 minutes, open the zone's **Properties** on NS12 and look at **Type** on the **General** tab:

- **Active Directory-Integrated:** NS12 gets them through AD replication. Wait for replication, then check again.
- **Secondary:** right-click **dot.state.oh.us** on NS12 and choose **Transfer from Master**.
- **Primary** (not AD-integrated): NS12 keeps its own copy. Create the same records on NS12 with the steps above.

### Check them from the internet

This workstation can't query NS11 or NS12 directly; those queries time out. Ask Google's public DNS over HTTPS instead:

```powershell
(Invoke-RestMethod 'https://dns.google/resolve?name=_0fd20e00e3dc4a8c376c79afd5011216.claude-gateway-dev.internal.dot.state.oh.us&type=CNAME').Answer
(Invoke-RestMethod 'https://dns.google/resolve?name=_60595e3ebe70d013a5d48d115325fa99.claude-gateway.internal.dot.state.oh.us&type=CNAME').Answer
```

Each must return its target from the table. Don't run these checks before creating the records. Public resolvers remember a "no such name" answer for up to an hour (the zone's negative cache time), and ACM's checks can be delayed the same way.

Then confirm that ACM sees them. Each status changes from `PENDING_VALIDATION` to `ISSUED`, usually within 30 minutes:

```powershell
aws acm list-certificates --profile dot-web-internal --region us-east-2 `
  --certificate-statuses PENDING_VALIDATION ISSUED VALIDATION_TIMED_OUT EXPIRED `
  --query "CertificateSummaryList[?starts_with(DomainName, 'claude-gateway')].[DomainName,Status]" --output text
```

**Keep these records permanently.** ACM checks them again at every renewal. If one is deleted, its certificate stops renewing and eventually expires. Don't put the hostname CNAMEs on NS11 or NS12: the gateway's hostnames stay internal only.

## Records 3 and 4: hostnames, on DOTADS06 (internal)

Create each after its environment's full apply, from the `alb_dns_name` output.

### In DNS Manager

1. Open DNS Manager and select **DOTADS06**.
2. Expand **Forward Lookup Zones**, then **dot.state.oh.us**.
3. If there's no `internal` folder under `dot.state.oh.us`, right-click **dot.state.oh.us** and choose **New Domain...**. Type `internal` and choose **OK**. Choose **New Domain**, not **New Delegation**.
4. Right-click the **internal** folder and choose **New Alias (CNAME)...**.
5. In **Alias name**, type `claude-gateway-dev` for record 3, or `claude-gateway` for record 4.
6. Check the **Fully qualified domain name (FQDN)** box under it. It must read `claude-gateway-dev.internal.dot.state.oh.us.` or `claude-gateway.internal.dot.state.oh.us.`.
7. In **Fully qualified domain name (FQDN) for target host**, paste the load balancer's DNS name, for example `internal-claude-gateway-dev-alb-1234567890.us-east-2.elb.amazonaws.com`.
8. Leave **Allow any authenticated user to update all DNS records with the same name** unchecked.
9. Choose **OK**.

### Or in PowerShell

```powershell
Add-DnsServerResourceRecordCName -ComputerName DOTADS06 -ZoneName dot.state.oh.us `
  -Name 'claude-gateway-dev.internal' `
  -HostNameAlias 'internal-claude-gateway-dev-alb-1234567890.us-east-2.elb.amazonaws.com'
```

### Check it

The zone replicates to the other domain controllers through AD, usually within 15 minutes. Then, from a state network machine:

```powershell
nslookup claude-gateway-dev.internal.dot.state.oh.us
Resolve-DnsName claude-gateway-dev.internal.dot.state.oh.us -Type AAAA -DnsOnly
```

`nslookup` must show the load balancer's DNS name as an alias, and two addresses, one in each load balancer subnet (`10.231.230.128/26` and `10.231.231.128/26`). The `AAAA` lookup must return no IPv6 address, because the gateway is IPv4 only. If the name doesn't resolve yet, check that DOTADS06 has it:

```powershell
Get-DnsServerResourceRecord -ComputerName DOTADS06 -ZoneName dot.state.oh.us -Name 'claude-gateway-dev.internal'
```

## Why CNAMEs and not A records

- **Hostnames (records 3 and 4):** an Application Load Balancer's IP addresses change without notice, as AWS scales and replaces its nodes. A CNAME to its DNS name always resolves to the current addresses; an A record would break the first time they change (Requirement 1.6).
- **Validation (records 1 and 2):** ACM asks for CNAMEs. They point at ACM's own validation names.

## Troubleshooting

- **A certificate stays `PENDING_VALIDATION`:** check DNS Manager's FQDN box for a doubled name. Then check that the record is on NS11 and NS12, not DOTADS06, and that the internet check above returns it. If you ran that check before creating the record, wait an hour and try again.
- **`VALIDATION_TIMED_OUT`:** the record wasn't public within 72 hours. Leave the record in place and request again by replacing the certificate, here for Development (use `infra\envs\prod` for Production):

  ```powershell
  terraform -chdir=infra\envs\dev apply -target=module.gateway.aws_acm_certificate.this -replace=module.gateway.aws_acm_certificate.this
  ```

  ACM uses the same validation record for the same hostname in the same account, so the new request validates from the existing record. Check that the `acm_validation_records` output still matches the table.
- **A certificate expired before its environment was deployed:** ACM public certificates last 198 days, and ACM renews only those attached to a load balancer or another AWS service. These two were issued on December 3, 2026, before their load balancers exist, so ACM lists them as not eligible for renewal. Each expires on June 19, 2027 unless its environment's full apply attaches it first. Before each environment's full apply, check its status with `aws acm list-certificates` above. If it's `EXPIRED`, or expires within 30 days, replace it with the same command as for a timeout. The existing validation record validates the new one. Once the full apply attaches the certificate to the load balancer, ACM renews it on its own.
- **A hostname doesn't resolve on the state network:** check DOTADS06 with `Get-DnsServerResourceRecord` above, then allow time for AD replication. If it resolves on DOTADS06 but not from your machine, run `ipconfig /flushdns` and try again.
