# Claude Code gateway: developer setup

**For:** ODOT developers and testers, and whoever installs Claude Code's managed settings file on their machines
**From:** Matthew Rogers, ODOT (matthew.rogers@dot.ohio.gov)
**Date:** December 3, 2026

Claude Code signs in to ODOT's gateway with your state account. You don't need a claude.ai account, an API key, or cloud credentials. The gateway runs in ODOT's AWS account and is reachable only from the state network.

| Environment | URL | For |
| - | - | - |
| Production | `https://claude-gateway.internal.dot.state.oh.us` | All developers |
| Development | `https://claude-gateway-dev.internal.dot.state.oh.us` | The platform team and named testers |

Neither environment is open yet. This guide is ready ahead of time; we'll tell you when each one opens.

## Claude Code version

You need Claude Code v2.1.195 or later. Only a machine that sets the gateway in its own user settings, because it has no managed settings file, needs v2.1.295 or later (see [Machines with no managed settings file](#machines-with-no-managed-settings-file)).

Check with `claude --version`, and update with `claude update`.

## Production: the managed settings file

A managed settings file tells Claude Code to sign in through the gateway. It's installed in a system folder, so changing it needs admin rights, and Claude Code applies it above every other setting.

How ODOT will deliver the file to machines isn't decided. Until it is, someone with admin rights copies it by hand. Put it here:

| System | Path |
| - | - |
| Windows | `C:\Program Files\ClaudeCode\managed-settings.json` |
| WSL | `/etc/claude-code/managed-settings.json`, inside WSL. WSL doesn't read the Windows file |
| macOS | `/Library/Application Support/ClaudeCode/managed-settings.json` |
| Linux | `/etc/claude-code/managed-settings.json` |

The file holds exactly this:

```json
{
  "forceLoginMethod": "gateway",
  "forceLoginGatewayUrl": "https://claude-gateway.internal.dot.state.oh.us",
  "parentSettingsBehavior": "merge"
}
```

- If ODOT later delivers settings through a registry policy (`HKLM\SOFTWARE\Policies\ClaudeCode`, value `Settings`) instead, the same JSON goes there. Never give a machine both: when a registry policy is present, Claude Code ignores the file's sign-in settings.
- To check that the file applied, run `/status` in Claude Code. The `Setting sources` line shows `Enterprise managed settings (file)`.

Then sign in:

1. Start Claude Code and run `/login`. The **Cloud gateway** screen opens with the URL filled in. Press Enter.
2. The first time you connect, Claude Code shows the gateway's certificate fingerprint. Compare it with [Certificate fingerprints](#certificate-fingerprints) and accept only if it matches.
3. Your browser opens the state sign-in page. Sign in with your state account.

Your session lasts an hour and renews on its own, so you don't sign in again each hour. If you leave ODOT or lose access in the identity provider, your session ends within the hour.

## Testers: Development's managed settings file

A tester's machine gets this file instead of Production's, at the same path:

```json
{
  "forceLoginMethod": "gateway",
  "forceLoginGatewayUrl": "https://claude-gateway-dev.internal.dot.state.oh.us",
  "parentSettingsBehavior": "merge"
}
```

Testers can't switch to Development in their own settings. On a machine with a managed settings file, Claude Code ignores a gateway URL in user settings. To go back to Production, the machine gets Production's file again. Each hostname has its own fingerprint, so compare the one the prompt shows with the right row of the table.

## Machines with no managed settings file

On a machine with no managed settings file, such as a personal test machine, add the two sign-in keys to your own user settings file, `~/.claude/settings.json` (`%USERPROFILE%\.claude\settings.json` on Windows). This needs Claude Code v2.1.295 or later. Testers use the Development URL instead.

```json
{
  "forceLoginMethod": "gateway",
  "forceLoginGatewayUrl": "https://claude-gateway.internal.dot.state.oh.us"
}
```

If a managed settings file reaches the machine later, Claude Code ignores these keys and uses the file.

## Certificate fingerprints

Claude Code remembers each gateway's certificate the first time it connects, and checks it again at each sign-in. The prompt shows the first 16 characters of the SHA-256 fingerprint, in lowercase.

| Environment | Hostname | What the prompt shows | Full SHA-256 fingerprint | Certificate expires |
| - | - | - | - | - |
| Production | `claude-gateway.internal.dot.state.oh.us` | `c6006be0cbde9b75` | `c6006be0cbde9b75c10340e468d7f16de8bc0995e3d36ed85e9de4bd26756c84` | June 19, 2027 |
| Development | `claude-gateway-dev.internal.dot.state.oh.us` | `d3d239578c397963` | `d3d239578c39796320a2a1e79a391efc3dce68fc9926c9eec719a0a90f9a3a89` | June 19, 2027 |

Read on December 3, 2026. AWS renews each certificate before it expires, and every renewal brings a new fingerprint. When that happens, Claude Code shows the prompt again, and we update this table and tell you first.

If the prompt shows a fingerprint that isn't in this table, don't accept it. Email matthew.rogers@dot.ohio.gov with the fingerprint you saw.

## Proxies

Claude Code checks the certificate only on a direct connection. A request sent through an HTTPS proxy skips that check. The Netskope client doesn't use proxy variables, so this matters only if something else on your machine set one.

Check in PowerShell:

```powershell
Get-ChildItem env: | Where-Object Name -Match 'proxy'
```

If `HTTPS_PROXY` or `HTTP_PROXY` is set, add both hostnames to `NO_PROXY`, so Claude Code connects to the gateway directly. On macOS, Linux, and WSL, add them to `no_proxy` as well, because some tools read only the lowercase name. On Windows the two names are the same variable, so set it once:

```powershell
$hosts = 'claude-gateway.internal.dot.state.oh.us,claude-gateway-dev.internal.dot.state.oh.us'
$current = [Environment]::GetEnvironmentVariable('NO_PROXY', 'User')
[Environment]::SetEnvironmentVariable('NO_PROXY', $(if ($current) { "$current,$hosts" } else { $hosts }), 'User')
```

Open a new terminal afterwards, so Claude Code sees the change.

## Netskope

State machines run the Netskope client. It re-signs most internet HTTPS with a certificate from `ca.stateofohio.goskope.com`. It didn't re-sign either gateway in our tests on December 3, 2026: both presented their own certificates, issued by Amazon.

If it ever does, the prompt shows Netskope's certificate instead of the gateway's, the fingerprint won't match the table, and sign-in can fail with a certificate mismatch. Don't accept it. To see which certificate your machine gets, run this in PowerShell, with the hostname you're using:

```powershell
$name = 'claude-gateway.internal.dot.state.oh.us'
$tcp = [Net.Sockets.TcpClient]::new($name, 443)
$tls = [Net.Security.SslStream]::new($tcp.GetStream())
$tls.AuthenticateAsClient($name)
$tls.RemoteCertificate.Issuer
$tls.RemoteCertificate.GetCertHashString('SHA256').ToLowerInvariant()
$tcp.Dispose()
```

An issuer that names Amazon is correct. One that names Netskope or `goskope` means Netskope re-signed it: email matthew.rogers@dot.ohio.gov, and we'll ask the Netskope administrators to stop decrypting both gateway hostnames.

## After you sign in

- **Models:** only the models the gateway offers, all Claude 4.7 or later. The list is decided with the GCP team (G4, G8). `/model` shows what you can use.
- **Settings from the gateway:** the gateway sends Claude Code more settings after you sign in, such as the default models. They apply when Claude Code starts and are checked again every hour.
- **What's logged:** who sent a request, when, which model, token counts, timing, and status. Your prompts, Claude's responses, and tool content aren't logged.
- **Help:** email matthew.rogers@dot.ohio.gov.
