# SAS Viya Engage MCP — setup and acceptance runbook

Revision: 23 December 2026 | Synchronized with `script.sh` and `deploykube.yaml`.

This revision condenses the supplied original runbook into the one-command workflow.
The original observations (ready pod, valid root proxy, discovery JSON and desktop
client examples) are historical evidence only. This revised package has not been
deployed to a live instance.

## 1–3. Get repository, SSH, copy to jumphost

Follow steps 1–3 of the [README quick start](README.md#quick-start-five-steps).
Download [MCP_on_Viya_Engage-main.zip](https://github.com/mvescauriaga/MCP_on_Viya_Engage/archive/refs/heads/main.zip) from GitHub and extract it without renaming the `MCP_on_Viya_Engage-main` folder. All local assets belong under one main
Windows folder: `C:\Users\YOUR_USER\Viya_Engage`. Keep the downloaded archive,
SSH private key and kubeconfig in that folder, and extract the repository to
`C:\Users\YOUR_USER\Viya_Engage\MCP_on_Viya_Engage-main`. Never place credentials
inside the repository or initialize Git in the parent folder.

Local PowerShell (replace `YOUR_USER`, the sample filenames and `JUMPHOST_IP`):

```powershell
$localRoot = 'C:\Users\YOUR_USER\Viya_Engage'
New-Item -ItemType Directory -Force -Path $localRoot | Out-Null
Set-Location -LiteralPath $localRoot
$key = Join-Path $localRoot 'viya-engage-Private Key.txt'
$jump = 'jumpuser@JUMPHOST_IP'
ssh -i "$key" $jump
```

After downloading/extracting the repository and obtaining the credentials, use a
second local PowerShell terminal for the transfer:

```powershell
$localRoot = 'C:\Users\YOUR_USER\Viya_Engage'
$key = Join-Path $localRoot 'viya-engage-Private Key.txt'
$jump = 'jumpuser@JUMPHOST_IP'
$repo = Join-Path $localRoot 'MCP_on_Viya_Engage-main'
$kube = Join-Path $localRoot 'viya-engage-kubeConfig.txt'
scp -i "$key" -r "$repo" "${jump}:/home/jumpuser/"
scp -i "$key" "$kube" "${jump}:/home/jumpuser/viya-engage-kubeConfig.txt"
```

Follow the README path checks and inspect any existing remote destination first.
Skip the kubeconfig transfer if it is already on the jumphost. Copy only the
repository and the separate kubeconfig, never the whole parent folder or SSH
private key. The Linux destination is `/home/jumpuser/MCP_on_Viya_Engage-main`.
Confirm the remote account, hostname and OS:

```bash
whoami
hostname
cat /etc/os-release
uname -m
cd /home/jumpuser/MCP_on_Viya_Engage-main
ls -la
```

## 4–10. Configure and deploy

Manual configuration on the jumphost:

```bash
cd /home/jumpuser/MCP_on_Viya_Engage-main
chmod 600 /home/jumpuser/viya-engage-kubeConfig.txt
cp -n .env.example .env
chmod 600 .env
nano .env
```

Set the exact **Linux** kubeconfig path (not a Windows path) and Viya HTTPS base URL. The script automatically
installs missing prerequisites, validates versions, sets `KUBECONFIG`, checks cluster
access and ingress hostname, renders and dry-runs the manifest, registers OAuth,
creates the signing key, applies the workload and delegates the root HTTPProxy.

```bash
bash -n script.sh
bash script.sh --check  # optional separate preflight
bash script.sh          # deploy and verify
```

The one required deployment command is `bash script.sh`. No separate prerequisite
scripts, `chmod 777`, VM reboot or manual secret/token copy are required.

### Manual prerequisite inspection

```bash
kubectl version --client
curl --version
jq --version
base64 --version
openssl version
command -v kubectl
```

The installer reuses a client within one minor version of the server. If it is
missing, it bootstraps with the official stable client; if incompatible, it
downloads the latest stable patch for the server minor (e.g. v1.36.x for
server v1.36.6). Downloads (amd64/arm64) are SHA-256 verified and used from
a private temporary directory only for that invocation—no sudo or replacement
of system kubectl. `KUBECTL_VERSION=vX.Y.Z` optionally pins a compatible official
release; unset an incompatible pin to restore automatic selection. The installer
checks compatibility again after selection.

For interactive diagnostics, install a compatible system/user client separately;
the script's temporary binary and kubeconfig export do not change your parent
shell. If temporary storage cannot execute binaries or the Kubernetes download
site is blocked, install a compatible client manually using the official
[Linux instructions](https://kubernetes.io/docs/tasks/tools/install-kubectl-linux/).

### Manual Kubernetes inspection

After successful deployment, reconnect or load the managed export:

```bash
source ~/.bashrc
kubectl config current-context
kubectl config get-contexts
kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}'
printf '\n'
kubectl -n viya get pods
```

If `PERSIST_KUBECONFIG=false`, explicitly export your actual absolute path instead:

```bash
export KUBECONFIG=/home/jumpuser/viya-engage-kubeConfig.txt
```

A script cannot export variables into its parent shell. Avoid sudo for kubectl,
and do not print the kubeconfig or use `kubectl config view --raw`.

## 11–16. Verify workload, ingress, discovery and transport

Automated:

```bash
bash script.sh --verify
```

Manual diagnostics:

```bash
kubectl -n viya rollout status deployment/sas-mcp-server --timeout=300s
kubectl -n viya get pods -l app.kubernetes.io/name=sas-mcp-server
kubectl -n viya wait --for=condition=Ready pod \
  -l app.kubernetes.io/name=sas-mcp-server --timeout=300s
kubectl -n viya get svc sas-mcp-server
kubectl -n viya get endpointslices -l kubernetes.io/service-name=sas-mcp-server
kubectl -n viya get httpproxy sas-httpproxy-root -o json | \
  jq '{host:.spec.virtualhost.fqdn,mcpIncludes:[.spec.includes[]?|select(.name=="sas-mcp-server")],status:.status}'
kubectl -n viya get httpproxy sas-mcp-server -o json | \
  jq '{routes:.spec.routes,status:.status}'
```

Set the real hostname before running:

```bash
VIYA_HOSTNAME=viya-engage.engage.sas.com
curl -fsS "https://${VIYA_HOSTNAME}/.well-known/openid-configuration/mcp" | jq .
curl -fsS "https://${VIYA_HOSTNAME}/.well-known/oauth-authorization-server/mcp" | jq .
curl -fsS "https://${VIYA_HOSTNAME}/.well-known/oauth-protected-resource/mcp" | jq .
```

If using a private trusted CA, supply `--cacert /path/to/ca.pem` to curl.
Expected issuer is `https://VIYA_HOSTNAME/mcp`, with `/authorize`, `/token` and
`/register` appended; public-client method `none` and PKCE `S256` are expected.
The MCP transport URL is `https://VIYA_HOSTNAME/mcp`. The child proxy strips
the `/mcp` prefix; the OAuth callback is `/mcp/auth/callback`.
Do not infer full protocol success from discovery alone.

The updated deployment uses HTTP readiness at
`/.well-known/oauth-authorization-server` on the internal port 8134. The public
discovery verification waits up to `DISCOVERY_TIMEOUT=180` seconds per endpoint
with `DISCOVERY_RETRY_INTERVAL=5` seconds between transient failures. HTTP
502/503/504 and selected transient connection errors are retried, but TLS errors,
other HTTP errors and invalid metadata fail. This does not retry OAuth client
registration or invoke MCP tools.

When a rollout, discovery or proxy check fails:

```bash
kubectl -n viya logs -l app.kubernetes.io/name=sas-mcp-server \
  --tail=100 --prefix=true
kubectl -n viya describe pods -l app.kubernetes.io/name=sas-mcp-server
```

Redact logs before sharing; they can contain sensitive information.

For persistent HTTP 503, first run `bash script.sh --verify` (no cluster edits).
To distinguish MCP application availability from ingress/network routing, with
a compatible interactive kubectl, set the correct KUBECONFIG in both SSH
terminals, then start a local-only port forward in one terminal:

```bash
kubectl -n viya port-forward svc/sas-mcp-server 18134:8134
```

In the other terminal:

```bash
curl -sS -i --connect-timeout 5 --max-time 15 \
  http://127.0.0.1:18134/.well-known/oauth-authorization-server
```

A direct HTTP 200 with discovery JSON but a public 503 points toward Contour,
Service network connectivity or proxy propagation. Connection refusal or an
application error points toward pod readiness/runtime or the image configuration.
Stop the port forward with Ctrl+C. Do not disable TLS on public requests or
delete the OAuth client. If applying the updated manifest, expect a possible
MCP pod restart; review the partial installation before running `bash script.sh`.

| Symptom | Action |
| --- | --- |
| `kubectl: command not found` | The installer bootstraps a temporary client. Install a compatible client separately for interactive commands. |
| localhost:8080 refused | Export correct kubeconfig in parent shell; do not redeploy to fix it. |
| Version skew | Automatic compatible client selection; unset an incompatible explicit pin or select a compatible official release. |
| TLS certificate error | Confirm hostname and trusted CA; do not send credentials with disabled TLS verification. |
| HTTPProxy Invalid | Inspect child route and root delegation for collisions or wrong backend. |
| 404 at `/sas-mcp/mcp` | Use `/mcp` for this topology and inspect the child proxy. |
| 401/403 | Check auth/authorization; unauthenticated MCP access is not expected to succeed. |
| 405/406 | Use a client that supports Streamable HTTP and correct protocol headers. |
| 502/503/504 | Temporary failures are retried; if persistent, check rollout, readiness, Service port, ready endpoints, Contour status and direct port-forward discovery. |
| OAuth client conflict | Admin must inspect existing `sas-mcp` metadata; script will not delete it. |
| Discovery metadata mismatch | Check image version, prefix rewrite and OAuth settings; do not mark deployment successful. |
| `OAuth: command not found` | Copy commands, not output or shell prompts. |
| `VIYA_HOSTNAME: No such file` | Use real values instead of literal angle-bracket placeholders. |

## 17–21. Desktop connection and acceptance

### ChatGPT desktop / Codex

1. In the desktop build from the original guide, Settings > MCP Servers > Add > Add MCP Server.
2. Select Streamable HTTPS; name `sas_viya_engage`; URL `https://viya-engage.engage.sas.com/mcp` (replace the example hostname with your actual Engage hostname).
3. Leave bearer token env var and custom headers unset. Save.
4. On local PowerShell, with Codex CLI installed and configured server name matching:

   ```powershell
   codex --version
   codex mcp login sas_viya_engage
   ```

5. Complete browser login/consent, restart the desktop app, open Codex or another compatible mode. Availability depends on the build and account; confirm configuration sharing and mode support.

### Codex — configure or update config.toml directly

This is an alternative to the graphical configuration above. On your local
Windows computer, open the default Codex user configuration:

```powershell
notepad "$env:USERPROFILE\.codex\config.toml"
```

The default file is `C:\Users\YOUR_USER\.codex\config.toml`; if
`CODEX_HOME` is customized, open the file under that directory instead. Add or
edit this single server block while preserving other settings:

```toml
[mcp_servers.sas_viya_engage]
url = "https://viya-engage.engage.sas.com/mcp"
enabled = true
default_tools_approval_mode = "prompt"
```

Use the actual endpoint of your Engage reservation, as printed by the installer;
`viya-engage.engage.sas.com` is an example only. Do not add duplicate server
sections or include credentials in this file for this OAuth/DCR connection.
Client approval options depend on the Codex version; use a supported version.

Save, verify the named entry, and authenticate from local PowerShell:

```powershell
codex --version
codex mcp list
codex mcp login sas_viya_engage
```

Complete SASLogon authentication and consent in the browser and restart Codex.
When connecting to a new reservation, modify the existing URL, perform OAuth
login again and restart the session; confirm the selected user and host before
approving a tool call. Refer to the [README](README.md#codex--configure-or-update-configtoml-directly)
and [Codex MCP documentation](https://developers.openai.com/codex/mcp).

### Claude Desktop

1. Plugins > Add a custom connector.
2. Provide the same HTTPS URL and name `SAS Viya Engage_MCP`.
3. Use OAuth and automatic registration (DCR), if available. No manual bearer token or secret.
4. Add, sign in via browser, grant consent and select the connector.

### Acceptance

- Prerequisite versions and matching kubeconfig/context verified.
- MCP deployment ready; Service has ready endpoints.
- Root and child HTTPProxy Valid; root delegates to child.
- OAuth and resource discovery matches expected host and prefix with trusted TLS.
- Complete OAuth browser flow in the intended desktop client; confirm correct user/environment.
- Explicitly approve one low-impact tool call (such as listing accessible SASHELP tables).
- Never approve unintended SAS code execution or tool calls. Reauthenticate if needed.

Server-side deployment/discovery can be automated; browser sign-in, DCR and
approved client tool execution must be performed separately. The installer never
calls MCP methods, registers a desktop client, runs SAS code or creates the GitHub
repository. Refer to the original supplied 11 December guide for historical
desktop screenshot captions; the source Markdown did not contain embedded image files.

See the [README](README.md) for configuration options, safety changes and references.
