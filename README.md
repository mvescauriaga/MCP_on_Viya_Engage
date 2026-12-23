# SAS Viya Engage — one-command MCP deployment

Deploy the SAS Model Context Protocol (MCP) server into an **existing, running SAS Viya Engage** Kubernetes instance using the SAS-provided MCP image and its existing Contour ingress.

This repository automates the server-side steps of the supplied [setup guide](Viya_Engage_MCP_Setup_Guide.md). It does not provision Viya, start a stopped environment, install AI desktop applications, perform interactive OAuth consent or invoke SAS/MCP tools.

> **Engage demo/lab use.** Obtain authorization from the environment owner before deploying. The script creates or updates Kubernetes resources and registers an OAuth client. Review internal source redistribution rights before publishing this repository publicly.

## Prerequisites — prepare SAS Viya Engage

Before starting the five-step installation:

1. Start your SAS Viya Engage server and wait until the environment is fully running and SAS Viya is accessible. The deployment script does not start the Engage environment.
2. Create a main folder on your Windows computer: `C:\Users\YOUR_USER\Viya_Engage\` (replace `YOUR_USER` with your Windows account name).
3. Download the environment-specific connection assets from your SAS Viya Engage reservation and save them in that main folder:
   - **Jumphost server details** — IP address or hostname, SSH username (normally `jumpuser`) and connection instructions; save the downloaded details or a local copy. Replace 'JUMPHOST_IP'.
   - **SSH private key** — for example, `viya-engage-Private Key.txt`.
   - **Kubeconfig file** — for example, `viya-engage-kubeConfig.txt`.
4. Record the SAS Viya HTTPS base URL from the same Engage reservation for use in `.env`. Confirm that you have permission to administer the target Kubernetes cluster and register the SASLogon OAuth client.

Keep all connection assets outside the Git repository subfolder. Never commit the jumphost details, private key, kubeconfig or actual `.env` file to GitHub. The filenames shown are examples; use the actual filenames downloaded for your environment.

## Quick start (five steps)

### 1. Download the GitHub repository

Create one main folder on your Windows computer: "C:\Users\YOUR_USER\Viya_Engage". Replace `YOUR_USER` with your Windows account name in all examples. Keep the repository, downloaded ZIP and environment-issued credentials under this main folder, with credentials **outside** the repository.

```powershell
$localRoot = "C:\Users\YOUR_USER\Viya_Engage"
New-Item -ItemType Directory -Force -Path $localRoot | Out-Null
Set-Location -LiteralPath $localRoot
```

Download the [main branch ZIP](https://github.com/mvescauriaga/MCP_on_Viya_Engage/archive/refs/heads/main.zip) from GitHub (**Code > Download ZIP**) into this folder (or move the downloaded archive here). Extract `MCP_on_Viya_Engage-main.zip` into the same main folder. GitHub's ZIP extracts to `MCP_on_Viya_Engage-main`; keep this folder name without renaming it. Ensure `script.sh` is directly inside that folder, not inside another nested repository folder. Repository: [MCP_on_Viya_Engage](https://github.com/mvescauriaga/MCP_on_Viya_Engage). Alternatively, clone the repository into the same main folder with `git clone https://github.com/mvescauriaga/MCP_on_Viya_Engage.git MCP_on_Viya_Engage-main` to use the same destination name.

Expected local layout:

```text
C:\Users\YOUR_USER\Viya_Engage\
├── MCP_on_Viya_Engage-main.zip         # downloaded main branch archive
├── viya-engage-jumphost-details.txt # connection details; example filename, local only
├── viya-engage-Private Key.txt      # environment-issued SSH key; local only
├── viya-engage-kubeConfig.txt       # environment-issued kubeconfig
└── MCP_on_Viya_Engage-main\                # repository files only
    ├── .env.example
    ├── .gitattributes
    ├── .gitignore
    ├── deploykube.yaml
    ├── README.md
    ├── script.sh
    ├── VALIDATION.md
    ├── Viya_Engage_MCP_Setup_Guide.md
    └── tests/
        └── test_installer.py
```

The repository path is `C:\Users\YOUR_USER\Viya_Engage\MCP_on_Viya_Engage-main`. Do not initialize Git in the parent `Viya_Engage` folder or upload that entire folder to GitHub.

### 2. SSH to the Engage jumphost

In a local Windows PowerShell terminal (replace the sample paths and IP address):

```powershell
$localRoot = "C:\Users\YOUR_USER\Viya_Engage"
$key = Join-Path $localRoot 'viya-engage-Private Key.txt'
$jump = 'jumpuser@JUMPHOST_IP'
if (-not (Test-Path -LiteralPath $key -PathType Leaf)) { throw 'SSH key not found' }
```

#### Fix SSH private key permissions on Windows

If SSH or SCP reports `Permissions ... are too open` or `Load key ... bad permissions`, run this once in local PowerShell after setting `$key` above:

```powershell
$identity = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$acl = Get-Acl -LiteralPath $key
$acl.SetAccessRuleProtection($true, $false)

foreach ($entry in @($acl.Access)) {
    [void]$acl.RemoveAccessRuleSpecific($entry)
}

$rule = [System.Security.AccessControl.FileSystemAccessRule]::new(
    $identity, 'FullControl', 'Allow'
)
$acl.AddAccessRule($rule)
Set-Acl -LiteralPath $key -AclObject $acl

# Verify that only your Windows account has access.
Get-Acl -LiteralPath $key | Format-List Owner, AccessToString
```

This disables inherited permissions and grants access only to your current Windows account. The private key contents remain unchanged. Run this as the Windows account that will use SSH and SCP.

Connect to the jumphost (or retry the failed SSH or SCP command):

```powershell
ssh -i "$key" $jump
```

Verify the server fingerprint with the environment owner before accepting it. On the remote terminal, run `whoami`, `hostname` and `cat /etc/os-release`. Expect `jumpuser` on a Linux jump VM.

### 3. Copy the repository and kubeconfig to `/home/jumpuser/`

In a **second local PowerShell terminal**, set the variables again and copy the extracted repository. Do not include any credentials in that folder.

```powershell
$localRoot = "C:\Users\YOUR_USER\Viya_Engage"
$key = Join-Path $localRoot 'viya-engage-Private Key.txt'
$jump = 'jumpuser@JUMPHOST_IP'
$repo = Join-Path $localRoot 'MCP_on_Viya_Engage-main'
$kube = Join-Path $localRoot 'viya-engage-kubeConfig.txt'
# Check all paths before transferring.
if (-not (Test-Path -LiteralPath $key -PathType Leaf)) { throw 'SSH key not found' }
if (-not (Test-Path -LiteralPath (Join-Path $repo 'script.sh') -PathType Leaf)) { throw 'Repository or script.sh not found' }
if (-not (Test-Path -LiteralPath $kube -PathType Leaf)) { throw 'Kubeconfig not found; obtain it or use the existing remote file' }
scp -i "$key" -r "$repo" "${jump}:/home/jumpuser/"
scp -i "$key" "$kube" "${jump}:/home/jumpuser/viya-engage-kubeConfig.txt"
```

Obtain the environment-issued kubeconfig separately from the Engage owner. If already on the jump VM, skip the local kubeconfig `Test-Path` check and the second `scp`, and use its actual remote path. Copy only `$repo` and, separately, `$kube`; never copy the parent `$localRoot` folder. Keep the SSH private key on your local machine. Inspect any existing destination before copying to avoid overwriting local configuration.

### 4. Configure `.env` on the jumphost

In the **remote Linux SSH session**:

```bash
cd /home/jumpuser/MCP_on_Viya_Engage-main
chmod 600 /home/jumpuser/viya-engage-kubeConfig.txt
cp -n .env.example .env
chmod 600 .env
nano .env
```

Set only the two required values (replace the hostname and path with your actual ones):

```ini
KUBECONFIG_FILE=/home/jumpuser/viya-engage-kubeConfig.txt
VIYA_HOSTNAME=https://viya-engage.engage.sas.com
```

`VIYA_HOSTNAME` accepts an HTTPS base URL or hostname, not a path such as `/mcp`. The script reads `.env` as data, not executable Bash. Use `KEY=value` without spaces around `=`; quotes around a value are optional, and comments must occupy their own lines.

### 5. Run one command to enable MCP

```bash
bash script.sh
```

Run as `jumpuser`, **not** `sudo bash script.sh`. The installer uses `sudo` only if missing OS packages must be installed. It uses an invocation-local, checksum-verified kubectl when the system client is missing or incompatible. If a sudo password is required, enter it locally. No automatic VM reboot occurs.

After a successful run, the output prints:

```text
SUCCESS: SAS Viya Engage MCP deployment and discovery checks passed.
https://viya-engage.engage.sas.com/mcp
```

Open a new SSH session or run `source ~/.bashrc` for subsequent interactive kubectl commands (if persistence is enabled).

## Requirements and options

- Existing running Engage instance; namespace `viya`, Contour `sas-httpproxy-root`, `sas-consul-client` Secret, authorized Kubernetes and SASLogon administrative access.
- Linux Bash on the jumphost; outbound access to package mirrors, `dl.k8s.io`, Engage HTTPS and cluster API. The cluster must be able to pull the GHCR image.
- `kubectl`, `curl`, `jq`, `base64` (coreutils), `sha256sum`, `openssl` and trusted CA certificates. Missing OS tools are installed with apt/dnf/yum; an official kubectl binary is downloaded only when needed and its SHA-256 checksum is verified. Standard Linux shell utilities are assumed.
- **Automatic kubectl compatibility:** the script detects the cluster version, reuses a compatible installed client (within ±1 minor version), or downloads the latest official stable patch for the API server minor. For example, a v1.38 client against a v1.36 server triggers a v1.36.x download. If no client exists, it bootstraps with the stable release before checking the server. The downloaded binary is verified with the official SHA-256 checksum, used only for the current invocation and cleaned up at exit. It does not replace the system binary or require sudo. For older clusters or restricted internet access, install a compatible client manually or set the optional `KUBECTL_VERSION=vX.Y.Z` pin; an incompatible explicit pin is rejected. The jump host must be able to execute programs from its temporary directory.
- **Interactive kubectl:** the temporary client does not change your parent shell PATH or system kubectl. For manual diagnostics use an independently installed compatible client; `bash script.sh --verify` always performs its own compatibility check.
- System TLS trust is required. `CA_CERT_FILE` can specify a trusted PEM for curl requests to Engage, but it does not change the pod or desktop trust stores.
- `MCP_IMAGE`: defaults to the original official `:latest` image; pin a known-good official tag/digest for reproducible deployments. `IfNotPresent` can reuse an already cached tag.
- `PERSIST_KUBECONFIG`: defaults to `true`; set `false` for multiple-cluster jump hosts or to avoid editing `~/.bashrc`. The script replaces only its managed block and backs up the file if changed.
- `ROLLOUT_TIMEOUT`: defaults to 300 seconds per rollout/readiness wait; also bounds the wait for ready Service endpoints (plus an individual API request).
- `DISCOVERY_TIMEOUT`: defaults to 180 seconds **per discovery endpoint**. Temporary HTTP 502/503/504 and selected transient connection errors are retried; authentication, non-transient HTTP errors, TLS failures and incorrect metadata still cause failure.
- `DISCOVERY_RETRY_INTERVAL`: defaults to 5 seconds between discovery attempts. No retries are added to credential-bearing OAuth registration calls.

Optional modes:

```bash
bash script.sh --check    # prerequisite installation + preflight; no cluster resource changes
bash script.sh --verify   # verify an existing deployment; no cluster resource changes
bash script.sh /home/jumpuser/viya-engage-kubeConfig.txt https://viya-engage.engage.sas.com
```

The last form overrides the two required `.env` values. `--check` and `--verify` can install missing local prerequisites. All modes validate kubeconfig and restrict access to Engage hostnames.

## What the script does

| Stage | Automated action |
| --- | --- |
| 1 | Install missing OS prerequisites; select or bootstrap kubectl; print curl, jq, base64 and OpenSSL versions |
| 2 | Set kubeconfig; detect API version, select and checksum-verify compatible kubectl if needed; validate context, pods and root ingress hostname |
| 3 | Check Kubernetes RBAC, render manifest, server-side dry-run and trusted SASLogon HTTPS |
| 4 | Read Consul token privately, request a bootstrap token, look up `sas-mcp` and create only if absent; reject incompatible existing configuration |
| 5 | Generate a private random signing key in a Kubernetes Secret (or reuse a valid existing key) |
| 6 | Apply Deployment, Service and HTTPProxy; wait for rollout; add root proxy include only if absent |
| 7 | Check application readiness, ready endpoints, both proxies and discovery with bounded retries; validate metadata and print `/mcp` URL |
| 8 | Optionally persist kubeconfig for new SSH sessions |

The existing manifest's `/mcp` prefix rewrite, well-known routes, SASLogon callback `/mcp/auth/callback`, 8134 port, and one replica are retained. A Kubernetes HTTP readiness probe checks the internal OAuth discovery path on port 8134 before the pod is advertised as ready. This is the Engage-specific topology from the supplied guide, not a generic replacement for the upstream Helm chart.

## Deployment architecture

Reuses the existing Viya Engage hostname, SASLogon authentication and Contour ingress.

```mermaid
flowchart TB
    subgraph LOCAL["Local computer"]
        CLIENT["MCP client<br/>ChatGPT / Codex / Claude"]
        BROWSER["Browser<br/>SASLogon sign-in and consent"]
    end

    HOST["Existing Viya Engage HTTPS hostname<br/>viya-engage.engage.sas.com"]

    subgraph CLUSTER["Existing SAS Viya Engage Kubernetes cluster"]
        subgraph VIYA["Namespace: viya"]
            ROOT["Existing Contour root HTTPProxy<br/>sas-httpproxy-root"]
            CHILD["MCP child HTTPProxy<br/>sas-mcp-server"]
            SVC["ClusterIP Service<br/>sas-mcp-server :8134"]
            MCP["SAS MCP Server Deployment<br/>1 replica | Streamable HTTP /<br/>OAuth / DCR endpoints"]
            SIGN["Kubernetes Secret<br/>sas-mcp-server-signing"]
            LOGON["Existing SASLogon<br/>OAuth client: sas-mcp"]
            APIS["Existing SAS Viya services and APIs"]
        end
    end

    CLIENT -->|"HTTPS /mcp and discovery"| HOST
    BROWSER -->|"HTTPS sign-in and callback"| HOST
    HOST --> ROOT
    ROOT -->|"/mcp and .well-known routes"| CHILD
    CHILD -->|"/mcp prefix rewritten to /"| SVC
    SVC -->|"TCP 8134"| MCP
    SIGN -.->|"Signing key"| MCP
    ROOT -->|"Existing /SASLogon routes"| LOGON
    ROOT -->|"Existing Viya API routes"| APIS
    MCP -.->|"OAuth and Viya API requests via existing HTTPS endpoint"| HOST
```

**Deployment and routing:** `script.sh` runs on the Engage jumphost using the environment-issued kubeconfig. It registers or validates the `sas-mcp` OAuth client, provisions the signing Secret, applies the MCP Deployment, ClusterIP Service and child HTTPProxy, and adds the child proxy include to the existing root HTTPProxy if absent.

The public MCP endpoint is `https://viya-engage.engage.sas.com/mcp`. Contour rewrites the `/mcp` prefix to `/` and forwards requests to the MCP Service on port `8134`. The child HTTPProxy also exposes the OAuth/OIDC discovery and protected-resource metadata routes. SASLogon handles Viya user authentication; the configured SASLogon redirect URI is `https://viya-engage.engage.sas.com/mcp/auth/callback`.

The diagram shows logical request paths, not a detailed OAuth message sequence. No separate hostname, ingress controller or external load balancer is provisioned by this installer.

## Connect your AI client (manual, on local computer)

Use `https://viya-engage.engage.sas.com/mcp` as the example endpoint for **Streamable HTTP over HTTPS**, OAuth 2.0 and automatic client registration (DCR) where the client supports it. Replace the example hostname with the actual hostname of your running SAS Viya Engage reservation (the same hostname used in `.env`).

### ChatGPT desktop / Codex (graphical configuration)

In the desktop build described in the supplied guide, open Settings > MCP Servers > Add > Add MCP Server; name it `sas_viya_engage`, choose Streamable HTTPS, enter the URL and leave bearer-token/custom-header fields unset. On local PowerShell (not on the jumphost), use the installed Codex CLI:

```powershell
codex --version
codex mcp login sas_viya_engage
```

Complete browser sign-in and consent, restart the desktop application, then select Codex or the supported ChatGPT mode. The CLI server name must match its configuration. UI labels, configuration sharing and Chat/Work support depend on client version, account and organizational settings; the server installation does not enable those modes.

### Codex — configure or update config.toml directly

On your **local Windows computer**, the default user-level Codex configuration file is:

```text
C:\Users\YOUR_USER\.codex\config.toml
```

If you have customized `CODEX_HOME`, use the `config.toml` in that directory instead. For the default location, open the file from PowerShell:

```powershell
notepad "$env:USERPROFILE\.codex\config.toml"
```

Add the following block, or update the existing `[mcp_servers.sas_viya_engage]` section (do not create a duplicate). Preserve other server entries and settings.

```toml
[mcp_servers.sas_viya_engage]
url = "https://viya-engage.engage.sas.com/mcp"
enabled = true
default_tools_approval_mode = "prompt"
```

Replace the example URL with the actual MCP endpoint printed by `script.sh`. Use the same server name, `sas_viya_engage`, throughout. No manually supplied bearer token, custom authorization header or OAuth client secret is needed for this OAuth/DCR connection. Keep the config file private; do not copy it into the repository. The approval setting requests prompts for MCP tool calls in supported Codex versions; upgrade the client if the setting is unsupported.

Save the file. From local PowerShell, check the configuration and sign in:

```powershell
codex --version
codex mcp list
codex mcp login sas_viya_engage
```

Complete SASLogon authentication and consent in the browser, then restart the Codex session. Confirm that the intended reservation and user are selected before approving any tool call.

**When switching to a new Viya Engage reservation:** edit the existing `url` field to the new endpoint, save, repeat the OAuth login and restart Codex. Do not reuse a token from another reservation. This changes only the local Codex client configuration; the new server must already be deployed and verified.

See the [official Codex MCP configuration documentation](https://developers.openai.com/codex/mcp).

### Claude Desktop

Plugins > Add a custom connector; give it a name, enter the same URL, select OAuth and automatic registration (DCR) if available, then complete browser sign-in and consent.

Only approve an intended low-impact test (e.g. list accessible SASHELP table names) after checking the target environment and user. The assistant must not invoke tools or run SAS code without explicit approval. Client approval controls and SAS authorization must be configured independently; the script cannot enforce client approval behavior.

## Reruns and safety

- Use `bash script.sh --verify` before redeploying an existing instance.
- The script never deletes an OAuth client. If lookup returns incompatible or incomplete metadata (including `allowpublic`), ask a Viya administrator to inspect and reconcile it before rerunning. Do not blindly recreate it.
- The Consul credential is used only by the jumphost bootstrap script; the pod no longer imports the entire Consul Secret. No credentials are logged deliberately or included in the repository. Temporary header files are private and removed at exit.
- A dedicated `sas-mcp-server-signing` Secret is generated once. The manifest disables local server-file uploads and service-account token mounting, and drops container capabilities. These are intentional hardening changes from the original files.
- TLS verification is never disabled in the installer. Do not replace it with `curl -k` for authenticated requests.
- This is a single-replica demo deployment; DCR/session state may be lost after pod recreation. Reauthenticate clients as required. It is not a production-grade high-availability design.
- A failed deployment may leave partial changes (OAuth registration, signing Secret, workload or route). There is no automatic rollback. Review failed stage, workload status and route before rerun. Applying the manifest can restart existing pods and disrupt sessions.
- Protect `.env`, kubeconfig, SSH keys, OAuth tokens and logs. `.gitignore` helps but does not remove previously committed secrets. Review `git status` and staged changes before pushing.

## Troubleshooting

**Version skew:** the installer now selects a compatible temporary client automatically; if a configured pin is incompatible, remove or correct it. The system kubectl is untouched.

**HTTP 502/503/504 during discovery:** the installer waits for the MCP application, ready endpoints and Contour, then retries the exact public discovery URL for up to `DISCOVERY_TIMEOUT` per endpoint. A persistent 503 is not marked as success. Use `bash script.sh --verify` first on an existing installation; it does not modify cluster resources. If it remains unavailable, inspect the pod, Service, EndpointSlices, HTTPProxy and redacted logs using the [setup guide](Viya_Engage_MCP_Setup_Guide.md#1116-verify-workload-ingress-discovery-and-transport). The guide also describes a local port-forward diagnostic that bypasses ingress. Re-run the full installer only after reviewing the partial deployment; doing so applies the new readiness probe and may restart an existing MCP pod.

See the [setup guide](Viya_Engage_MCP_Setup_Guide.md) for commands, expected output, common failures and the desktop acceptance checklist.

## Repository layout

| File | Purpose |
| --- | --- |
| `script.sh` | One-command installation, deployment and validation |
| `deploykube.yaml` | Kubernetes Service, Contour HTTPProxy and Deployment template |
| `.env.example` | Required inputs and optional settings; copy to `.env` locally |
| `Viya_Engage_MCP_Setup_Guide.md` | Detailed updated runbook |
| `.gitignore`, `.gitattributes` | Exclude credentials and preserve Linux LF line endings |
| `VALIDATION.md` | Local validation results and remaining live checks |
| `tests/test_installer.py` | Offline mocked installer regression tests (optional; no live cluster required) |

## References

- Asset built with GenAI
- [SAS MCP server upstream](https://github.com/sassoftware/sas-mcp-server)
- [SAS Kubernetes deployment guidance](https://github.com/sassoftware/sas-mcp-server/tree/main/deploy)
- [Install kubectl on Linux](https://kubernetes.io/docs/tasks/tools/install-kubectl-linux/)
- [Contour request rewriting](https://projectcontour.io/docs/main/config/request-rewriting/)
- [Codex MCP configuration](https://developers.openai.com/codex/mcp)
- **Credit and acknowledgment:** Valentin Pettmann (`vapett`) — original SAS Viya Engage MCP deployment implementation and GitLab repository. This repository adapts the original implementation with automated prerequisites, deployment validation and an updated setup guide. [Original MCP_on_Viya_Engage repository](https://gitlab.sas.com/vapett/MCP_on_Viya_Engage) (SAS internal access required).


## Validation status

See [VALIDATION.md](VALIDATION.md) for offline test results. The revised package is based on the supplied 11 December 2026 guide and original repository files; the 23 December 2026 revision adds automatic client compatibility, application readiness and discovery retries. It is not a live-tested release against an Engage cluster. Run the preflight, deployment and manual OAuth/client acceptance on an approved test instance before sharing it as a validated installer.
