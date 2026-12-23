# Local validation

The following were checked in an isolated local environment; no SAS Viya host,
Kubernetes API or real SASLogon endpoint was contacted.

| Check | Result |
| --- | --- |
| Bash syntax (`bash -n script.sh`) | PASS |
| Render template and parse all three YAML documents | PASS |
| Mock `--check` | PASS |
| Mock first deployment (OAuth absent, signing Secret absent, proxy include absent) | PASS |
| Mock rerun (existing compatible OAuth and signing Secret retained, proxy include unchanged) | PASS |
| Mock `--verify` | PASS |
| Mock incorrect hostname (fails before resource changes) | PASS |
| Managed `.bashrc` block not duplicated on rerun | PASS |

Mock tests used synthetic kubectl/curl responses and actual Bash/jq processing;
the test fixture prioritized mock binaries in PATH. The real package was not
modified for mock execution. Package-manager installs, kubectl downloading,
cluster admission/RBAC, SASLogon response fields, Contour routing, image runtime,
TLS trust, browser OAuth/DCR, and SAS tool calls require real authorized validation.
The actual image digest/version has not been pinned or live-tested.

## Windows folder-layout revision

The README, setup guide and `.env.example` now use one Windows asset root:
`C:\Users\YOUR_USER\Viya_Engage`. The remote Linux paths and deployment
logic are unchanged. The earlier mock results above apply to the unchanged
script and manifest. This revision checks the documented paths, Bash syntax,
byte-identical deployment files and archive integrity locally; Windows SCP and
real Engage deployment have not been executed.


## 23 December 2026 — kubectl compatibility and discovery reliability

Re-run the offline regression suite on Linux from the repository root:

```bash
bash -n script.sh
python3 tests/test_installer.py
```

The suite requires Python 3, Bash, jq, OpenSSL and standard Linux utilities,
but uses synthetic kubectl and curl executables exclusively (including the
simulated downloads). It never contacts Kubernetes, SASLogon, dl.k8s.io, or
the MCP server. The Bash script itself does not require Python.

| Check | Result |
| --- | --- |
| Bash syntax; rendered YAML parses as Service, HTTPProxy and Deployment; readiness probe matches internal discovery path and named HTTP port | PASS |
| Compatible installed kubectl reused (no download) | PASS |
| Client v1.38.0 vs server v1.36.6 selects verified v1.36.6 in mock | PASS |
| Older incompatible client and missing client bootstrap auto-resolved | PASS |
| Read-only API /version fallback | PASS |
| Explicit compatible pin honored; incompatible pin rejected before resource operations | PASS |
| Incorrect SHA-256 rejected before executing downloaded binary | PASS |
| HTTP 502/503/504 and temporary connection failure followed by HTTP 200 | PASS |
| Persistent HTTP 503 times out with exact endpoint and diagnostic guidance | PASS |
| HTTP 404, TLS certificate failure and incorrect discovery metadata fail without retry | PASS |
| Mock preflight, first deployment and compatible existing-resource rerun | PASS |
| Verify performs no cluster writes or SASLogon requests | PASS |
| Incorrect ingress hostname rejected before apply | PASS |

**Result: 16 automated test methods passed**, including parameterized
transient and fail-fast scenarios. The YAML check used local PyYAML to parse
the rendered template. These are offline checks, not a live deployment test.
The actual Kubernetes release download, runtime behavior of the selected MCP
image and readiness probe, Contour propagation, the cause of the observed
HTTP 503, browser OAuth/DCR and approved client tool execution remain to be
verified on an authorized running Viya Engage instance.
