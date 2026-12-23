#!/usr/bin/env python3
"""Offline regression tests; no real Kubernetes, SASLogon or MCP calls.

Run on Linux with Python 3, Bash, jq, openssl and standard coreutils.
All kubectl/curl calls are intercepted, including downloaded test binaries.
"""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
HOST = "viya-test.engage.sas.com"

# Mock binary serves both installed and downloaded clients. The downloaded
# version is encoded in its parent directory, exactly as in the installer.
KUBE = r'''
import json, os, pathlib, sys
args=sys.argv[1:]
p=pathlib.Path(sys.argv[0]).parent.name
client=p if p.startswith("v") else os.environ["MOCK_CLIENT"]
server=os.environ.get("MOCK_SERVER","v1.36.6")
def vers(v):
    a,b,c=v[1:].split(".",2)
    return {"major":a,"minor":b+"+" if v==server else b,"gitVersion":v}
def out(v):
    print(json.dumps(v))
with open(os.environ["MOCK_KUBE_LOG"],"a") as h:
    h.write(client+" "+ " ".join(args)+"\n")
if "version" in args and "--client" in args:
    out({"clientVersion":vers(client)})
elif "version" in args:
    if os.environ.get("MOCK_RAW")=="1" and client==os.environ["MOCK_CLIENT"]:
        sys.exit(1)
    out({"clientVersion":vers(client),"serverVersion":vers(server)})
elif "get" in args and "--raw=/version" in args: out(vers(server))
elif "config" in args:
    print("https://api.example.test" if "view" in args else "mock-context")
elif "httpproxy" in args and "-o" in args:
    name=args[args.index("httpproxy")+1]
    includes=[] if os.environ.get("MOCK_DEPLOY")=="1" and not pathlib.Path(os.environ["MOCK_PROXY"]).exists() else [{"name":"sas-mcp-server"}]
    out({"metadata":{"name":name,"resourceVersion":"1"},"spec":{"virtualhost":{"fqdn":os.environ.get("MOCK_HOST","viya-test.engage.sas.com")},"includes":includes,"routes":[]},"status":{"currentStatus":"valid"}})
elif "endpointslices" in args and "-o" in args:
    out({"items":[{"endpoints":[{"conditions":{"ready":True}}]}]})
elif "patch" in args and "httpproxy" in args:
    pathlib.Path(os.environ["MOCK_PROXY"]).touch()
    print("patched")
elif "secret" in args and "get" in args:
    if "sas-consul-client" in args:
        if any("jsonpath" in a for a in args): print("dGVzdA==")
        else: out({"data":{"CONSUL_TOKEN":"dGVzdA=="}})
    elif os.environ.get("MOCK_DEPLOY")=="1":
        pass
    else:
        out({"data":{"signing-key":"YWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYQ=="}})
else:
    print("ok")
'''

CURL = r'''
import hashlib, json, os, pathlib, sys
args=sys.argv[1:]
if "--version" in args:
    print("curl mock"); sys.exit(0)
url=next(a for a in args if a.startswith("https://"))
with open(os.environ["MOCK_CURL_LOG"],"a") as h: h.write(url+"\n")
assert "-k" not in args and "--insecure" not in args
dest=pathlib.Path(args[args.index("-o")+1]) if "-o" in args else None
if url.startswith("https://dl.k8s.io/"):
    if url.endswith("stable.txt"): print("v1.38.0"); sys.exit(0)
    if url.endswith("stable-1.36.txt"): print("v1.36.6"); sys.exit(0)
    if url.endswith("/kubectl"):
        dest.write_bytes(pathlib.Path(os.environ["MOCK_KUBE_SOURCE"]).read_bytes()); sys.exit(0)
    if url.endswith("/kubectl.sha256"):
        sha=hashlib.sha256(pathlib.Path(os.environ["MOCK_KUBE_SOURCE"]).read_bytes()).hexdigest()
        dest.write_text("0"*64 if os.environ.get("MOCK_BAD_CHECKSUM")=="1" else sha); sys.exit(0)
    raise AssertionError(url)
base="https://viya-test.engage.sas.com/mcp"
code="200"
if "/SASLogon/" in url:
    if "/clients/consul?" in url: data={"access_token":"synthetic"}
    elif url.endswith("/oauth/clients/sas-mcp"):
        if os.environ.get("MOCK_DEPLOY")=="1": code="404"; data={}
        else: data={"client_id":"sas-mcp","redirect_uri":base+"/auth/callback","scope":["openid"],"authorized_grant_types":["authorization_code","refresh_token"],"allowpublic":True}
    elif url.endswith("/oauth/clients"): data={"client_id":"sas-mcp"}
    else: data={}
else:
    count=pathlib.Path(os.environ["MOCK_COUNT"])
    n=int(count.read_text()) if count.exists() else 0
    count.write_text(str(n+1))
    mode=os.environ.get("MOCK_DISCOVERY","ok")
    if mode=="tls": print("000",end=""); sys.exit(60)
    if mode=="connection" and n==0: print("000",end=""); sys.exit(7)
    if mode=="persistent" or (mode=="transient" and n==0): code="503"
    if mode=="bad_gateway" and n==0: code="502"
    if mode=="gateway_timeout" and n==0: code="504"
    if mode=="404": code="404"
    if "oauth-protected-resource" in url: data={"resource":base,"authorization_servers":[base]}
    else: data={"issuer":base,"authorization_endpoint":base+"/authorize","token_endpoint":base+"/token","registration_endpoint":base+"/register","code_challenge_methods_supported":["S256"],"token_endpoint_auth_methods_supported":["none"]}
    if mode=="bad_metadata": data={}
    if code!="200": data={"error":"unavailable"}
body=json.dumps(data)
if dest: dest.write_text(body)
else: print(body)
if "-w" in args: print(code,end="")
'''

class InstallerTests(unittest.TestCase):
    def run_case(self, *, client="v1.36.6", mode="--verify", pin="", missing=False,
                 discovery="ok", timeout=5, bad_checksum=False, raw=False,
                 wrong_host=False):
        with tempfile.TemporaryDirectory() as td:
            root=Path(td)
            repo=root/"repo"; repo.mkdir()
            for f in ("script.sh","deploykube.yaml"):
                shutil.copy(ROOT/f, repo/f)
            bin_dir=root/"bin"; bin_dir.mkdir()
            # Only mock kubectl/curl may be available (no fallback to real clients).
            for name in ("bash","jq","base64","sha256sum","openssl","cat","date","chmod","realpath","dirname","mktemp","rm","mkdir","uname","sed","sleep","tr","awk","touch","cp","cmp"):
                path=shutil.which(name)
                if not path: self.fail(f"Missing local test prerequisite {name}")
                (bin_dir/name).symlink_to(path)
            # Allow the installer root guard to be tested as non-root even in CI.
            (bin_dir/"id").write_text("#!/bin/bash\necho 1000\n")
            (bin_dir/"id").chmod(0o755)
            def fixture(path, content):
                path.write_text("#!"+sys.executable+"\n"+content)
                path.chmod(0o755)
            source=root/"kube-fixture"
            fixture(source,KUBE)
            if not missing: shutil.copy(source, bin_dir/"kubectl")
            fixture(bin_dir/"curl", CURL)
            kube=root/"mock-kubeconfig"; kube.write_text("synthetic placeholder")
            (repo/".env").write_text(
                f"KUBECONFIG_FILE={kube}\nVIYA_HOSTNAME={HOST}\n"
                f"KUBECTL_VERSION={pin}\nPERSIST_KUBECONFIG=false\n"
                f"DISCOVERY_TIMEOUT={timeout}\nDISCOVERY_RETRY_INTERVAL=1\n"
            )
            env=dict(os.environ, PATH=str(bin_dir), HOME=str(root),
                     MOCK_CLIENT=client, MOCK_DISCOVERY=discovery,
                     MOCK_KUBE_SOURCE=str(source), MOCK_KUBE_LOG=str(root/"kube.log"),
                     MOCK_CURL_LOG=str(root/"curl.log"), MOCK_COUNT=str(root/"count"),
                     MOCK_PROXY=str(root/"proxy"),
                     MOCK_DEPLOY="1" if mode=="deploy" else "0",
                     MOCK_BAD_CHECKSUM="1" if bad_checksum else "0",
                     MOCK_RAW="1" if raw else "0",
                     MOCK_HOST="viya-wrong.engage.sas.com" if wrong_host else HOST)
            env.pop("BASH_ENV",None)
            cmd=[str(bin_dir/"bash"), str(repo/"script.sh")]
            if mode not in ("deploy","rerun"): cmd.append(mode)
            proc=subprocess.run(cmd, env=env, text=True, capture_output=True, timeout=40)
            out=proc.stdout+proc.stderr
            def read(name):
                p=root/name
                return p.read_text() if p.exists() else ""
            # Ensure no actual system installation, and no mutation of installed mock.
            if not missing: self.assertEqual((bin_dir/"kubectl").read_bytes(), source.read_bytes())
            return proc.returncode,out,read("kube.log"),read("curl.log")
    def test_compatible_no_download(self):
        rc,out,_,urls=self.run_case(client="v1.37.0")
        self.assertEqual(rc,0,out); self.assertNotIn("dl.k8s.io",urls)
    def test_skew_138_to_136(self):
        rc,out,kube,urls=self.run_case(client="v1.38.0")
        self.assertEqual(rc,0,out); self.assertIn("stable-1.36.txt",urls)
        self.assertIn("v1.36.6 --namespace viya rollout",kube)
        self.assertIn("kubectl: OK",out)
    def test_too_old(self):
        rc,out,kube,_=self.run_case(client="v1.34.2")
        self.assertEqual(rc,0,out); self.assertIn("v1.36.6 --namespace viya rollout",kube)
    def test_missing_client(self):
        rc,out,_,urls=self.run_case(missing=True)
        self.assertEqual(rc,0,out); self.assertIn("stable.txt",urls); self.assertIn("stable-1.36.txt",urls)
    def test_raw_version_fallback(self):
        rc,out,kube,_=self.run_case(client="v1.38.0",raw=True)
        self.assertEqual(rc,0,out); self.assertIn("get --raw=/version",kube)
    def test_explicit_pin(self):
        rc,out,_,urls=self.run_case(client="v1.38.0",pin="v1.36.6")
        self.assertEqual(rc,0,out); self.assertNotIn("stable-1.36.txt",urls)
    def test_incompatible_pin(self):
        rc,out,kube,_=self.run_case(client="v1.38.0",pin="v1.38.0")
        self.assertNotEqual(rc,0); self.assertIn("Configured KUBECTL_VERSION is incompatible",out)
        self.assertNotIn("--namespace",kube)
    def test_bad_checksum(self):
        rc,out,kube,_=self.run_case(client="v1.38.0",bad_checksum=True)
        self.assertNotEqual(rc,0); self.assertIn("checksum verification failed",out)
        self.assertNotIn("v1.36.6 --namespace",kube)
    def test_transient_discovery(self):
        for mode in ("transient","bad_gateway","gateway_timeout","connection"):
            with self.subTest(mode=mode):
                rc,out,_,_=self.run_case(discovery=mode)
                self.assertEqual(rc,0,out); self.assertIn("attempt 2",out)
    def test_persistent_503(self):
        rc,out,_,_=self.run_case(discovery="persistent",timeout=2)
        self.assertNotEqual(rc,0); self.assertIn("did not become available",out)
        self.assertIn("last result: HTTP 503",out); self.assertIn("openid-configuration/mcp",out)
    def test_fail_fast(self):
        for mode,expected in [("404","HTTP 404; not transient"),("tls","curl exit 60"),("bad_metadata","Unexpected discovery metadata")]:
            with self.subTest(mode=mode):
                rc,out,_,urls=self.run_case(discovery=mode)
                self.assertNotEqual(rc,0); self.assertIn(expected,out)
                self.assertEqual(urls.count("openid-configuration/mcp"),1)
    def test_preflight(self):
        rc,out,kube,_=self.run_case(mode="--check",client="v1.38.0")
        self.assertEqual(rc,0,out); self.assertIn("--dry-run=server",kube)
        self.assertNotIn(" create ",kube.replace("auth can-i create ","rbac "))
    def test_first_deploy(self):
        rc,out,kube,_=self.run_case(mode="deploy",client="v1.38.0",discovery="transient")
        self.assertEqual(rc,0,out); self.assertIn("SUCCESS:",out)
        self.assertIn("create secret generic",kube); self.assertIn(" patch httpproxy ",kube)
        self.assertIn("attempt 2",out)
    def test_rerun_existing(self):
        rc,out,kube,_=self.run_case(mode="rerun")
        self.assertEqual(rc,0,out); self.assertIn("Existing compatible sas-mcp client retained",out)
        self.assertNotIn("create secret generic",kube); self.assertNotIn(" patch httpproxy ",kube)
    def test_verify_no_cluster_writes(self):
        rc,out,kube,urls=self.run_case()
        self.assertEqual(rc,0,out)
        for command in (" create "," apply "," patch "," delete "):
            self.assertNotIn(command,kube)
        self.assertNotIn("/SASLogon/",urls)
    def test_hostname_guard(self):
        rc,out,kube,_=self.run_case(wrong_host=True)
        self.assertNotEqual(rc,0); self.assertIn("hostname does not match",out)
        self.assertNotIn(" apply ",kube)

if __name__ == "__main__":
    unittest.main(verbosity=2)
