#!/usr/bin/env bash
# Run as jumpuser, not sudo. Sudo is used only for missing Linux prerequisites.
set +x
set -Eeuo pipefail
umask 077
ROOT=$(dirname -- "${BASH_SOURCE[0]}")
cd -- "$ROOT"
ROOT=$PWD
NS=viya
NAME=sas-mcp-server
ROOT_PROXY=sas-httpproxy-root
MODE=deploy
[[ ${1:-} != --help && ${1:-} != -h ]] || {
  printf '%s\n' 'Usage: bash script.sh [--check|--verify] [kubeconfig-file viya-hostname]' \
    'Default deploys; --check performs prerequisite/preflight checks; --verify checks existing deployment.'
  exit 0
}
case "${1:-}" in --check|--verify) MODE=${1#--}; shift;; esac
[[ $# -eq 0 || $# -eq 2 ]] || { echo 'Use zero or two positional arguments.' >&2; exit 1; }
log(){ printf '\n[%s] %s\n' "$(date +%T)" "$*"; }
die(){ printf 'ERROR: %s\n' "$*" >&2; exit 1; }
trap 'printf "ERROR: line %s failed; no automatic rollback. Inspect the README before retrying.\n" "$LINENO" >&2' ERR
[[ "$(id -u)" != 0 ]] || die 'Run as jumpuser, not root/sudo.'
# .env is deliberately parsed as data (not executed as shell code).
KUBECONFIG_FILE= VIYA_HOSTNAME= KUBECTL_VERSION= CA_CERT_FILE=
MCP_IMAGE=ghcr.io/sassoftware/sas-mcp-server:latest
PERSIST_KUBECONFIG=true
ROLLOUT_TIMEOUT=300
DISCOVERY_TIMEOUT=180
DISCOVERY_RETRY_INTERVAL=5
if [[ -f .env ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    line=${line%$'\r'}
    [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue
    [[ "$line" =~ ^([A-Z_][A-Z_0-9]*)=(.*)$ ]] || die 'Invalid .env line; use KEY=value.'
    key=${BASH_REMATCH[1]}; value=${BASH_REMATCH[2]}
    if [[ ${#value} -ge 2 && ( "$value" == \"*\" || "$value" == \'*\' ) ]]; then value=${value:1:${#value}-2}; fi
    case "$key" in
      KUBECONFIG_FILE|VIYA_HOSTNAME|KUBECTL_VERSION|CA_CERT_FILE|MCP_IMAGE|PERSIST_KUBECONFIG|ROLLOUT_TIMEOUT|DISCOVERY_TIMEOUT|DISCOVERY_RETRY_INTERVAL)
        printf -v "$key" '%s' "$value";;
      *) die "Unknown .env key: $key";;
    esac
  done < .env
  chmod 600 .env
elif [[ $# -eq 0 ]]; then
  die 'Copy .env.example to .env and edit the two required values.'
fi
if [[ $# -eq 2 ]]; then KUBECONFIG_FILE=$1; VIYA_HOSTNAME=$2; fi
[[ -n "$KUBECONFIG_FILE" && -n "$VIYA_HOSTNAME" ]] || die 'Set KUBECONFIG_FILE and VIYA_HOSTNAME.'
VIYA_HOSTNAME=${VIYA_HOSTNAME#https://}
VIYA_HOSTNAME=${VIYA_HOSTNAME%/}
[[ "$VIYA_HOSTNAME" =~ ^viya-[a-z0-9-]+\.engage\.sas\.com$ ]] || die 'Expected an Engage hostname or HTTPS base URL (no /mcp path).'
[[ -f "$KUBECONFIG_FILE" && -r "$KUBECONFIG_FILE" ]] || die 'Kubeconfig missing or unreadable.'
KUBECONFIG_FILE=$(realpath -- "$KUBECONFIG_FILE")
[[ "$PERSIST_KUBECONFIG" =~ ^(true|false)$ ]] || die 'PERSIST_KUBECONFIG must be true or false.'
[[ "$ROLLOUT_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die 'ROLLOUT_TIMEOUT must be positive seconds.'
[[ "$DISCOVERY_TIMEOUT" =~ ^[1-9][0-9]{0,4}$ ]] || die 'DISCOVERY_TIMEOUT must be a positive integer (at most 99999 seconds).'
[[ "$DISCOVERY_RETRY_INTERVAL" =~ ^[1-9][0-9]{0,4}$ ]] || die 'DISCOVERY_RETRY_INTERVAL must be a positive integer (at most 99999 seconds).'
[[ "$MCP_IMAGE" =~ ^ghcr\.io/sassoftware/sas-mcp-server(:[A-Za-z0-9_.-]+|@sha256:[a-f0-9]{64})$ ]] || die 'Use an official SAS MCP image tag or digest.'
[[ -z "$KUBECTL_VERSION" || "$KUBECTL_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'KUBECTL_VERSION must be vX.Y.Z.'
CURL_CA=()
if [[ -n "$CA_CERT_FILE" ]]; then
  [[ -r "$CA_CERT_FILE" ]] || die 'CA_CERT_FILE is unreadable.'
  CURL_CA=(--cacert "$CA_CERT_FILE")
fi
BASE="https://$VIYA_HOSTNAME"
export KUBECONFIG="$KUBECONFIG_FILE"
chmod 600 "$KUBECONFIG"
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
# Do not use -k or follow redirects for requests carrying credentials.
http(){ curl --silent --show-error --connect-timeout 10 --max-time 60 "${CURL_CA[@]}" "$@"; }
k(){ "$KUBECTL_BIN" --namespace "$NS" "$@"; }
need_sudo(){ command -v sudo >/dev/null || die 'sudo required for prerequisite installation.'; }
log '1/8 Install missing prerequisites and print versions'
packages=()
for pair in curl:curl jq:jq base64:coreutils sha256sum:coreutils openssl:openssl; do
  command -v "${pair%%:*}" >/dev/null || packages+=("${pair#*:}")
done
if ((${#packages[@]})); then
  need_sudo
  if command -v apt-get >/dev/null; then
    sudo apt-get update
    sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}" ca-certificates
  elif command -v dnf >/dev/null; then sudo dnf install -y "${packages[@]}" ca-certificates
  elif command -v yum >/dev/null; then sudo yum install -y "${packages[@]}" ca-certificates
  else die 'Unsupported package manager. Install curl jq coreutils openssl ca-certificates manually.'
  fi
fi
# Use the existing client when compatible. Otherwise download an official,
# checksum-verified client into this run's private temporary directory.
# Never replace the system kubectl or require sudo for a kubectl download.
release_fetch(){ curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 120 "$@"; }
download_kubectl(){
  local version=$1 arch url dir sha
  [[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Unexpected kubectl release: $version"
  case "$(uname -m)" in x86_64) arch=amd64;; aarch64|arm64) arch=arm64;; *) die 'Unsupported CPU architecture for kubectl download.';; esac
  dir="$TMP/$version"
  mkdir -p -- "$dir"
  url="https://dl.k8s.io/release/$version/bin/linux/$arch"
  log "Download official kubectl $version ($arch) for this invocation"
  release_fetch "$url/kubectl" -o "$dir/kubectl" || die "Cannot download kubectl $version; check access to dl.k8s.io."
  release_fetch "$url/kubectl.sha256" -o "$dir/kubectl.sha256" || die "Cannot download checksum for $version."
  sha=$(cat "$dir/kubectl.sha256")
  [[ "$sha" =~ ^[a-fA-F0-9]{64}$ ]] || die 'Invalid official kubectl checksum.'
  (cd "$dir"; printf '%s  kubectl\n' "$sha" | sha256sum --check) || die 'kubectl checksum verification failed.'
  chmod 700 "$dir/kubectl"
  KUBECTL_BIN="$dir/kubectl"
  [[ $("$KUBECTL_BIN" version --client -o json | jq -er '.clientVersion.gitVersion') == "$version" ]] ||
    die 'Downloaded kubectl could not run or reported an unexpected version.'
}
version_json(){
  local versions client server
  if versions=$("$KUBECTL_BIN" --request-timeout=30s version -o json) &&
     jq -e '.clientVersion.gitVersion and .serverVersion.gitVersion' <<<"$versions" >/dev/null; then
    printf '%s\n' "$versions"
  else
    # A newer/older bootstrap client may report skew. Try the read-only
    # API /version route with the same kubeconfig, TLS and authentication.
    client=$("$KUBECTL_BIN" version --client -o json) || return 1
    server=$("$KUBECTL_BIN" --request-timeout=30s get --raw=/version) || return 1
    jq -n --argjson c "$client" --argjson s "$server" '{clientVersion:$c.clientVersion,serverVersion:$s}'
  fi
}
compatible(){
  jq -e '
    def minor: .minor|capture("(?<n>^[0-9]+)").n|tonumber;
    .clientVersion as $c|.serverVersion as $s|
    ($c.major == $s.major) and ((($c|minor)-($s|minor))|fabs <= 1)
  ' <<<"$1" >/dev/null
}
KUBECTL_BIN=$(type -P kubectl || true)
if [[ -n "$KUBECTL_VERSION" ]]; then
  installed_version=
  if [[ -n "$KUBECTL_BIN" ]]; then
    installed_version=$("$KUBECTL_BIN" version --client -o json | jq -er '.clientVersion.gitVersion') || installed_version=
  fi
  [[ "$installed_version" == "$KUBECTL_VERSION" ]] || download_kubectl "$KUBECTL_VERSION"
elif [[ -z "$KUBECTL_BIN" ]]; then
  bootstrap=$(release_fetch https://dl.k8s.io/release/stable.txt) || die 'Cannot get bootstrap kubectl version; set KUBECTL_VERSION or install kubectl manually.'
  download_kubectl "$bootstrap"
fi
curl --version | sed -n '1p'
jq --version
base64 --version | sed -n '1p'
openssl version

log '2/8 Validate cluster, context, version skew, namespace and ingress hostname'
"$KUBECTL_BIN" config current-context
"$KUBECTL_BIN" config get-contexts
api=$("$KUBECTL_BIN" config view --minify -o jsonpath='{.clusters[0].cluster.server}')
[[ "$api" == https://* && "$api" != https://localhost* && "$api" != https://127.0.0.1* ]] || die 'Unexpected Kubernetes API endpoint.'
printf 'API server: %s\n' "$api"
versions=$(version_json) || die 'Cannot determine Kubernetes API version; check kubeconfig, API access and credentials.'
printf '%s\n' "$versions" | jq '{client:.clientVersion.gitVersion,server:.serverVersion.gitVersion}'
# Validate the reported server major/minor before using it in a release URL.
server_minor=$(jq -er '.serverVersion | "\(.major).\(.minor|capture("(?<n>^[0-9]+)").n)"' <<<"$versions") ||
  die 'Cannot parse Kubernetes API server major/minor version.'
[[ "$server_minor" =~ ^[0-9]+\.[0-9]+$ ]] || die 'Unexpected Kubernetes server major/minor version.'
if ! compatible "$versions"; then
  [[ -z "$KUBECTL_VERSION" ]] || die 'Configured KUBECTL_VERSION is incompatible with the API server; unset it for automatic selection or set a compatible version.'
  log "kubectl version skew detected; select the latest stable patch in server minor $server_minor"
  version=$(release_fetch "https://dl.k8s.io/release/stable-$server_minor.txt") ||
    die "Cannot find stable kubectl for $server_minor; set KUBECTL_VERSION to a compatible official version."
  [[ "$version" == "v$server_minor."* ]] || die 'Official release lookup returned an unexpected minor version.'
  download_kubectl "$version"
  versions=$(version_json) || die 'Cannot query API server with the replacement kubectl.'
  printf '%s\n' "$versions" | jq '{client:.clientVersion.gitVersion,server:.serverVersion.gitVersion}'
  compatible "$versions" || die 'Replacement kubectl still exceeds supported version skew; check cluster versions.'
fi
printf 'Using kubectl: %s (system installation unchanged)\n' "$KUBECTL_BIN"
"$KUBECTL_BIN" version --client
k get pods --request-timeout=30s >/dev/null
root_json=$(k get httpproxy "$ROOT_PROXY" -o json)
jq -e --arg host "$VIYA_HOSTNAME" '.spec.virtualhost.fqdn == $host' <<<"$root_json" >/dev/null ||
  die 'Root HTTPProxy hostname does not match VIYA_HOSTNAME. No deployment attempted.'
printf 'Target: %s / namespace %s / %s\n' "$("$KUBECTL_BIN" config current-context)" "$NS" "$BASE"
if jq -e --arg n "$NAME" 'any(.spec.includes[]?; .name==$n)' <<<"$root_json" >/dev/null; then
  jq -e --arg n "$NAME" --arg ns "$NS" 'any(.spec.includes[]?; .name==$n and ((.namespace // $ns)==$ns) and ((.conditions // [])|length==0))' <<<"$root_json" >/dev/null ||
    die 'Existing MCP include has unexpected namespace or conditions.'
fi

discovery_get(){
  local path=$1 dest=$2 deadline=$((SECONDS + DISCOVERY_TIMEOUT)) remaining attempt=0
  local code rc reason delay request_timeout
  while (( SECONDS < deadline )); do
    remaining=$((deadline - SECONDS))
    (( remaining > 0 )) || break
    request_timeout=$((remaining < 30 ? remaining : 30))
    attempt=$((attempt + 1))
    rc=0
    code=$(http --max-time "$request_timeout" -o "$dest" -w '%{http_code}' "$BASE$path") || rc=$?
    if (( rc == 0 )); then
      case "$code" in
        200) printf 'Discovery HTTP 200: %s (attempt %s)\n' "$path" "$attempt"; return 0;;
        502|503|504) reason="HTTP $code";;
        *) die "Discovery $BASE$path returned HTTP $code; not transient. Check proxy routes and MCP image.";;
      esac
    else
      case "$rc" in
        7|28|52|55|56) reason="curl exit $rc (HTTP ${code:-unknown})";;
        *) die "Discovery $BASE$path failed with curl exit $rc (HTTP ${code:-unknown}); check TLS, DNS and connectivity.";;
      esac
    fi
    printf 'Discovery %s: %s (attempt %s); waiting for MCP/ingress.\n' "$path" "$reason" "$attempt" >&2
    remaining=$((deadline - SECONDS))
    (( remaining > 0 )) || break
    delay=$((remaining < DISCOVERY_RETRY_INTERVAL ? remaining : DISCOVERY_RETRY_INTERVAL))
    sleep "$delay"
  done
  printf 'Inspect: kubectl -n %s get pods,svc; kubectl -n %s get endpointslices -l kubernetes.io/service-name=%s\n' "$NS" "$NS" "$NAME" >&2
  printf 'Inspect: kubectl -n %s describe httpproxy %s; kubectl -n %s logs deployment/%s --tail=100 (redact sensitive data before sharing)\n' "$NS" "$NAME" "$NS" "$NAME" >&2
  die "Discovery $BASE$path did not become available within ${DISCOVERY_TIMEOUT}s (last result: ${reason:-timeout}). Retry with bash script.sh --verify after investigation."
}

verify(){
  log 'Verify deployment, ready pod, Service, EndpointSlices and Contour routes'
  k rollout status "deployment/$NAME" --timeout="${ROLLOUT_TIMEOUT}s"
  k wait --for=condition=Ready pod -l "app.kubernetes.io/name=$NAME" --timeout="${ROLLOUT_TIMEOUT}s"
  k get pods -l "app.kubernetes.io/name=$NAME"
  k get svc "$NAME"
  k get endpointslices -l "kubernetes.io/service-name=$NAME"
  local endpoint_deadline=$((SECONDS + ROLLOUT_TIMEOUT)) endpoints
  until
    endpoints=$(k get endpointslices -l "kubernetes.io/service-name=$NAME" --request-timeout=15s -o json) &&
      jq -e 'any(.items[]?.endpoints[]?; .conditions.ready == true)' <<<"$endpoints" >/dev/null
  do
    (( SECONDS < endpoint_deadline )) || die 'No ready MCP backend endpoints; inspect readiness, Service selector and pod logs.'
    sleep 2
  done
  # Contour updates status asynchronously.
  local proxy j ready i
  for proxy in "$ROOT_PROXY" "$NAME"; do
    ready=false
    for ((i=0;i<30;i++)); do
      j=$(k get httpproxy "$proxy" -o json)
      if jq -e '.status.currentStatus=="valid" or any(.status.conditions[]?; .type=="Valid" and .status=="True")' <<<"$j" >/dev/null; then ready=true; break; fi
      sleep 2
    done
    [[ "$ready" == true ]] || die "HTTPProxy $proxy is not Valid; inspect its status."
    jq '{name:.metadata.name,status:.status.currentStatus,conditions:.status.conditions}' <<<"$j"
  done
  k get httpproxy "$ROOT_PROXY" -o json |
    jq -e --arg n "$NAME" --arg ns "$NS" 'any(.spec.includes[]?; .name==$n and ((.namespace // $ns)==$ns) and ((.conditions // [])|length==0))' >/dev/null ||
    die 'Root proxy lacks unconditional MCP delegation.'
  k get httpproxy "$NAME" -o json | jq '{routes:.spec.routes}'
  log 'Verify OAuth/OIDC discovery over trusted HTTPS'
  local path
  for path in /.well-known/openid-configuration/mcp /.well-known/oauth-authorization-server/mcp; do
    discovery_get "$path" "$TMP/discovery.json"
    jq -e --arg b "$BASE/mcp" '
      .issuer==$b and .authorization_endpoint==($b+"/authorize") and
      .token_endpoint==($b+"/token") and .registration_endpoint==($b+"/register") and
      (.code_challenge_methods_supported|index("S256")!=null) and
      (.token_endpoint_auth_methods_supported|index("none")!=null)
    ' "$TMP/discovery.json" >/dev/null || die "Unexpected discovery metadata at $path."
  done
  discovery_get /.well-known/oauth-protected-resource/mcp "$TMP/resource.json"
  jq -e --arg b "$BASE/mcp" '.resource==$b and (.authorization_servers|index($b)!=null)' "$TMP/resource.json" >/dev/null ||
    die 'Protected-resource metadata does not match MCP URL.'
  # No MCP methods or SAS programs are invoked. An unauthenticated initialize
  # challenge is not needed for this deployment/discovery check.
  printf 'MCP URL: %s/mcp\n' "$BASE"
  printf 'Discovery/TLS and Kubernetes checks passed. Browser OAuth/DCR and an approved tool test remain manual.\n'
}
if [[ "$MODE" == verify ]]; then verify; exit 0; fi
log '3/8 Check Kubernetes permissions and server-side manifest validation'
for spec in 'get secrets' 'create secrets' 'get deployments.apps' 'create deployments.apps' 'patch deployments.apps' \
  'get services' 'create services' 'patch services' 'get httpproxies.projectcontour.io' \
  'create httpproxies.projectcontour.io' 'patch httpproxies.projectcontour.io' 'list endpointslices.discovery.k8s.io' 'list pods' 'get pods' 'watch deployments.apps' 'watch pods'; do
  read -r verb resource <<<"$spec"
  k auth can-i "$verb" "$resource" --quiet || die "Missing permission: $verb $resource in $NS."
done
k get secret sas-consul-client -o json | jq -e '.data.CONSUL_TOKEN|type=="string" and length>0' >/dev/null ||
  die 'sas-consul-client lacks CONSUL_TOKEN.'
sed -e "s|{{VIYA_HOSTNAME}}|$VIYA_HOSTNAME|g" -e "s|{{MCP_IMAGE}}|$MCP_IMAGE|g" deploykube.yaml > "$TMP/deploy.yaml"
k apply --dry-run=server -f "$TMP/deploy.yaml" >/dev/null
# Check trusted TLS before obtaining privileged credentials.
http --fail "$BASE/SASLogon/.well-known/openid-configuration" >/dev/null ||
  die 'SASLogon discovery/TLS failed; check CA and hostname.'
if [[ "$MODE" == check ]]; then printf 'Preflight passed; no deployment changes made (local prerequisites may have been installed).\n'; exit 0; fi

log '4/8 Register or validate the SASLogon OAuth client'
# Store credentials only in mode-600 temporary header files, not command arguments or logs.
consul=$(k get secret sas-consul-client -o jsonpath='{.data.CONSUL_TOKEN}' | base64 -d)
[[ -n "$consul" && "$consul" != *$'\n'* && "$consul" != *$'\r'* ]] || die 'Invalid Consul token.'
printf 'X-Consul-Token: %s\n' "$consul" > "$TMP/consul.header"; unset consul
http --fail -X POST "$BASE/SASLogon/oauth/clients/consul?callback=false&serviceId=deploydemo" \
  -H @"$TMP/consul.header" > "$TMP/bootstrap.json"
bearer=$(jq -er '.access_token|select(type=="string" and length>0)' "$TMP/bootstrap.json")
[[ "$bearer" != *$'\n'* && "$bearer" != *$'\r'* ]] || die 'Invalid bearer token.'
printf 'Authorization: Bearer %s\n' "$bearer" > "$TMP/bearer.header"; unset bearer
rm -f "$TMP/consul.header" "$TMP/bootstrap.json"
jq -n --arg cb "$BASE/mcp/auth/callback" '{
 client_id:"sas-mcp",scope:["openid"],authorized_grant_types:["authorization_code","refresh_token"],
 redirect_uri:$cb,autoapprove:true,allowpublic:true,"access-token-validity":36000
}' > "$TMP/client.json"
status=$(http -o "$TMP/existing.json" -w '%{http_code}' -H @"$TMP/bearer.header" "$BASE/SASLogon/oauth/clients/sas-mcp")
case "$status" in
  404)
    http --fail -X POST -H @"$TMP/bearer.header" -H 'Content-Type: application/json' \
      --data-binary @"$TMP/client.json" "$BASE/SASLogon/oauth/clients" > "$TMP/registered.json"
    jq -e '.client_id=="sas-mcp"' "$TMP/registered.json" >/dev/null || die 'OAuth registration response was unexpected.'
    echo 'Created SASLogon OAuth client sas-mcp.';;
  200)
    # UAA/SASLogon versions may return arrays or comma-delimited strings.
    jq -e --arg cb "$BASE/mcp/auth/callback" '
      def arr: if type=="array" then . elif type=="string" then split(",")|map(gsub("^ +| +$";"")) else [] end;
      .client_id=="sas-mcp" and (.redirect_uri|arr|index($cb)!=null) and
      (.scope|arr|index("openid")!=null) and
      (.authorized_grant_types|arr|index("authorization_code")!=null and index("refresh_token")!=null) and
      (.allowpublic==true or .allowpublic=="true")
    ' "$TMP/existing.json" >/dev/null || die 'Existing OAuth client differs (or metadata omits allowpublic). Ask the administrator to reconcile it; no automatic deletion/replacement.'
    echo 'Existing compatible sas-mcp client retained.';;
  *) die "OAuth client lookup returned HTTP $status; no registration attempted.";;
esac
rm -f "$TMP/bearer.header" "$TMP/existing.json" "$TMP/registered.json"

log '5/8 Create or reuse private MCP signing key'
existing=$(k get secret sas-mcp-server-signing --ignore-not-found -o json)
if [[ -z "$existing" ]]; then
  openssl rand -base64 48 | tr -d '\n' > "$TMP/signing-key"
  k create secret generic sas-mcp-server-signing --from-file=signing-key="$TMP/signing-key"
  rm -f "$TMP/signing-key"
else
  # Require the same high-entropy length used by the generator; never print it.
  jq -e '(.data["signing-key"] // "" | @base64d | length) >= 43' <<<"$existing" >/dev/null ||
    die 'Existing MCP signing secret is invalid; administrator review required.'
fi
unset existing

log '6/8 Deploy Service, HTTPProxy and MCP workload'
k apply -f "$TMP/deploy.yaml"
k rollout status "deployment/$NAME" --timeout="${ROLLOUT_TIMEOUT}s"
# Fetch fresh root proxy and patch atomically using resourceVersion.
root_json=$(k get httpproxy "$ROOT_PROXY" -o json)
if jq -e --arg n "$NAME" 'any(.spec.includes[]?; .name==$n)' <<<"$root_json" >/dev/null; then
  jq -e --arg n "$NAME" --arg ns "$NS" 'any(.spec.includes[]?; .name==$n and ((.namespace // $ns)==$ns) and ((.conditions // [])|length==0))' <<<"$root_json" >/dev/null ||
    die 'Existing MCP include has unexpected namespace or conditions.'
  echo 'Root proxy already delegates to MCP.'
else
  patch=$(jq -c --arg n "$NAME" '
    [{op:"test",path:"/metadata/resourceVersion",value:.metadata.resourceVersion}] +
    (if (.spec.includes|type)=="array" then
      [{op:"add",path:"/spec/includes/-",value:{name:$n}}]
    else [{op:"add",path:"/spec/includes",value:[{name:$n}]}] end)
  ' <<<"$root_json")
  k patch httpproxy "$ROOT_PROXY" --type=json -p "$patch"
fi

log '7/8 End-to-end deployment and discovery verification'
verify

log '8/8 Persist kubeconfig for future interactive SSH sessions'
if [[ "$PERSIST_KUBECONFIG" == true ]]; then
  # Replace only our managed block, not other user settings.
  bashrc="$HOME/.bashrc"
  [[ ! -e "$bashrc" || -f "$bashrc" ]] || die '~/.bashrc is not a regular file.'
  touch "$bashrc"
  begin='# BEGIN SAS VIYA ENGAGE MCP'; end='# END SAS VIYA ENGAGE MCP'
  awk -v b="$begin" -v e="$end" '$0==b{skip=1;next} $0==e{skip=0;next} !skip{print} END{if(skip)exit 1}' "$bashrc" > "$TMP/bashrc" ||
    die 'Malformed managed block in ~/.bashrc; edit manually.'
  { cat "$TMP/bashrc"; printf '%s\nexport KUBECONFIG=%q\n%s\n' "$begin" "$KUBECONFIG_FILE" "$end"; } > "$TMP/bashrc.new"
  if ! cmp -s "$TMP/bashrc.new" "$bashrc"; then
    cp -p "$bashrc" "$bashrc.sas-mcp-backup.$(date +%s)"
    cat "$TMP/bashrc.new" > "$bashrc"
  fi
  printf 'Current parent shell: run source ~/.bashrc (or reconnect over SSH).\n'
fi
printf '\nSUCCESS: SAS Viya Engage MCP deployment and discovery checks passed.\n%s/mcp\n' "$BASE"
printf 'Finish browser OAuth login and explicitly approve a low-impact client test; see README.\n'
