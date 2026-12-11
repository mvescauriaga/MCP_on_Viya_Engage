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
