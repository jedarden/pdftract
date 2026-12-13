# pdftract-05ec6ccb — sccache cache-hit proof for rust-verify (two consecutive runs)

**Dispatch:** 2026-12-13, attempt 1 (worker `claude-print-sg-claude-anthropic-3`, claim_epoch 2).
**Terminal outcome this attempt: NOT CLOSABLE — the two-run proof is infra-blocked on the
modern CI lane by a second provisioning fault this dispatch could not fix within scope.
Fault 1 (missing `sccache-s3` Secret) was found, fixed, and deployed. Fault 2 (builder
image without the sccache binary) is evidenced below and needs a lane-level decision.**

## 1. The bead's literal submission path is dead — exact errors recorded

The bead scopes submission via `kubectl --kubeconfig=/home/coding/.kube/iad-ci.kubeconfig
create -f -` against iad-ci. That path is impossible:

- `kubeconfig-expiry-sweep` (`~/.local/state/kubeconfig-expiry-sweep/last-report.json`),
  file `/home/coding/.kube/iad-ci.kubeconfig`, context `apexalgo-iad-ci`:
  `token expired 17.3d ago (exp 2026-11-26T03:52:37Z)`, probe `probe-error` —
  `Unable to connect to the server: EOF`.
- Live read-only probe through the credential-free proxy (2026-12-13 ~11:56 EST):
  ```
  E1213 11:56:24.160581 3537732 memcache.go:265] "Unhandled Error" err="couldn't get
  current server API group list: Get \"http://traefik-iad-ci:8001/api?timeout=32s\":
  dial tcp 100.91.176.112:8001: i/o timeout"
  ```
- `kubectl --kubeconfig=/home/coding/.kube/iad-ci.kubeconfig get namespaces` (read-only
  probe, 20 s cap): timed out, killed by `timeout` (rc 143) — the API server behind the
  kubeconfig no longer answers at all.
- iad-ci itself is retired per `~/CLAUDE.md`: unschedulable since 2026-11-30, hard stop
  2026-12-08 17:00 CT, "read-only forensics only; never a CI or deploy target".

Per the bead's own critical consideration ("if kubeconfig submission is impossible …
record the exact error and stop"), the iad-ci path is recorded and abandoned — no write
was attempted against the retired cluster.

## 2. Where rust-verify actually runs now, and what the child beads pinned

rust-verify moved to the **ardenone-cluster `ci` lane** (pdftract retarget commits
`d8ca3b1f`, `5594928c`; the on-demand submission path is the `/ci-run` webhook that
`cargo-remote` drives). Child-bead topology (`pdftract-3c7ade37`, `pdftract-3c788aca`,
both closed): Garage bucket `sccache` on ardenone-cluster ns `garage-operator`, endpoint
`https://s3.ardenone.com` (region literal `garage`), key `sccache-key-v2`, credential
source of truth OpenBao
`secret/ardenone-cluster/garage-operator/sccache-s3-credentials-v2`.

The vendored template on this lane,
`k8s/ardenone-cluster/ci/argo-ci-templates-rust-verify.yaml`, wires sccache through five
`secretKeyRef` env vars into Secret **`sccache-s3`** (keys `bucket`, `endpoint`,
`region`, `access-key-id`, `secret-access-key`, all `optional: true`), enables
`RUSTC_WRAPPER=sccache` only when `command -v sccache` **and** `SCCACHE_BUCKET` **and**
`SCCACHE_ENDPOINT` are all set, and prints `sccache --show-stats` into the verify output
at the end.

## 3. Fault 1 — no `sccache-s3` Secret on the lane: FIXED this dispatch

Nothing in declarative-config created `sccache-s3` in namespace `ci` (only the needle
lane had `needle-sccache-garage` → Secret `sccache-garage`, and no rust-verify workflow
had ever run on the generic lane: `kubectl -n ci get workflows -l
ci.ardenone.com/pipeline=rust-verify` → "No resources found"). With the secret absent,
every lane run degrades to `sccache not configured; using a cold build`.

Fix landed in **jedarden/declarative-config commit `14b5f91fd12822f0ed7ff36b8f2f1c8c2f5b8556`**
(push 2026-12-13 ~17:00Z; clean fast-forward onto `origin/main` `7fed1dbe2`; delivered via
temp-index commit because the shared checkout carries other workers' unpushed commits):

- File: `k8s/ardenone-cluster/ci/ci-credentials-externalsecrets.yml` (+49 lines) — new
  `ExternalSecret sccache-s3` (ns `ci`), ClusterSecretStore `openbao-v2`, fetching
  `endpoint`/`access-key-id`/`secret-access-key` from
  `ardenone-cluster/garage-operator/sccache-s3-credentials-v2` (properties
  `S3_ENDPOINT`/`ACCESS_KEY_ID`/`SECRET_ACCESS_KEY`), static `bucket: sccache` and
  `region: garage` via `mergePolicy: Merge` (the Replace-default trap the needle file
  documents). No credential values were printed or stored anywhere; verification is
  by property only.
- Deployment verification (read-only, ~3 min after push):
  `kubectl --server=http://traefik-ardenone-cluster:8001 -n ci get externalsecret
  sccache-s3 -o jsonpath='{.status.conditions...}'` → `True|SecretSynced`.
- ArgoCD Application `ci-ns-ardenone-cluster` synced the commit; namespace `ci` is on
  cluster **ardenone-cluster**.

## 4. Run 1 — submitted through the sanctioned `/ci-run` path

Submission (same mechanism as `cargo-remote`; bearer from
`~/.config/ci-run/webhook-token` passed via curl header-file, never argv):

- Body: `{"template":"rust-verify","run-id":"cr-pdftract-5594928c-r1xzbmhg",
  "repo":"https://git.ardenone.com/jedarden/pdftract.git",
  "revision":"5594928c63c811650b5151948ce8ae65ee946829",
  "test-args":"-p pdftract-core --lib","memory-request":"5Gi","memory-limit":"6Gi"}`
- Workflow: `ci-run-cr-pdftract-5594928c-r1xzbmhg`, ns `ci`, phase **Running**, started
  `2026-12-13T17:03:26Z`; pod `ci-run-cr-pdftract-5594928c-r1xzbmhg-verify-2622228469`
  on node `dell-micro-bravo`.
- First POST attempt (17:00Z) was **discarded by the sensor**: curl defaulted to
  `Content-Type: application/x-www-form-urlencoded`, so the EventSource stored the whole
  JSON body under one form key and the `rust-run` filter failed with
  `data filter error (path 'body.template' does not exist)` (quoted from
  `ci-generic-sensor` logs). Resubmitted with
  `-H 'Content-Type: application/json'` (as `cargo-remote` does) — accepted.

Structural proof that fault 1's fix feeds the run (live pod spec, values never read):

```
container: main image: rust:1.99-bookworm@sha256:48b7f435b8fc6378ce43b44f15e3a47fd8...
   SCCACHE_BUCKET: secretKeyRef=sccache-s3/bucket optional=True
   SCCACHE_ENDPOINT: secretKeyRef=sccache-s3/endpoint optional=True
   SCCACHE_REGION: secretKeyRef=sccache-s3/region optional=True
   AWS_ACCESS_KEY_ID: secretKeyRef=sccache-s3/access-key-id optional=True
   AWS_SECRET_ACCESS_KEY: secretKeyRef=sccache-s3/secret-access-key optional=True
```

## 5. Fault 2 — the builder image has no sccache binary: empirically confirmed

The lane default `builder-image` is stock `rust:1.99-bookworm@sha256:48b7f435…`
(template parameter default). The vendored template never installs sccache (no
`cargo install`/download step; grep over the template shows sccache only in the gate,
stats, and env blocks). Official `rust:` images do not ship sccache — the needle lane
had to bake it into `ronaldraygun/needle-ci-builder` ("sccache are baked into the image
as of 0.1.9", `needle-ci-workflowtemplate.yml`).

Run 1 (executed with fault 1 already fixed — env vars wired, section 4) settles it:

```
=== rustup component add rustfmt clippy ===
info: downloading 2 components
sccache not configured; using a cold build          <- log line 27
=== cargo fmt ===
```

The gate condition is `command -v sccache && SCCACHE_BUCKET && SCCACHE_ENDPOINT`; the
secret side is proven satisfied (section 4 structural proof: all five env vars resolve
from Secret `sccache-s3`, whose ExternalSecret reports `SecretSynced`). Therefore the
failing condition is exactly `command -v sccache` — the binary is absent from the
builder image. Consistent with this, the run's output contains **no**
`sccache --show-stats` block (the script gates that on the same `command -v`), and
`grep -c "Compile requests"` over the captured log is `0`.

## 5a. Run 1 outcome (quoted)

- Workflow `ci-run-cr-pdftract-5594928c-r1xzbmhg`, namespace `ci`, cluster
  ardenone-cluster: `phase=Failed started=2026-12-13T17:03:26Z
  finished=2026-12-13T17:09:06Z` (wall time 5m40s; pod script printed
  `Sun Dec 13 17:08:55 UTC 2026`).
- Step markers executed, in order: `=== rustup component add rustfmt clippy ===`,
  sccache gate (line quoted above), `=== cargo fmt ===` (failed — the known
  document.rs pre-drift diff), `=== cargo check ===` (passed; 119 `Compiling` lines,
  fresh cold target), `=== cargo clippy ===`, `=== cargo test ===`.
- Final block:
  ```
  FAILED: cargo test

  Result: fail
  Failed step: cargo test
  Revision: 5594928c63c811650b5151948ce8ae65ee946829
  Sun Dec 13 17:08:55 UTC 2026
  ```
  (`Result: fail` reflects pdftract's pre-existing fmt drift and pre-existing test
  failures at HEAD `5594928c` — not this bead's subject.)
- Durable independent copy of the log (survives podGC): VictoriaLogs row at
  `2026-12-13T17:08:55.866136815Z` carrying `sccache not configured; using a cold
  build`, retrieved with
  `namespace:ci AND kubernetes.container_name:main AND "sccache not configured"`
  over `_time:[2026-12-13T17:00:00Z, 2026-12-13T17:15:00Z]` on
  `vlogs-server-monitoring-ardenone-cluster-ts.ardenone.com:8444`.
- No auth/connectivity errors to Garage in the run log — sccache never started, so no
  Garage connection was attempted (the absence of a stats block, not a passing check,
  is the honest statement here).

## 6. Why this dispatch does not close the bead

- The bead's PASS criteria need two completed runs with run-2 `hit rate > 0%`. With
  fault 2 unfixed, run 2 would be identically cold (`sccache not configured`) — the
  bead defines zero-hit evidence as a **FAIL**, not a WARN, so a second cold run was
  deliberately not submitted; it could only have produced the failure the bead forbids.
- Fixing fault 2 means either a new lane builder image containing sccache, or an
  upstream `argo-ci-templates` change (the vendored copy must not be edited; the lane
  overlay seam is `scripts/ci_sensor_policy.py`, `overlay` action, profile
  `rust-verify: heavy`) — plus `/ci-run` currently cannot override `builder-image` per
  run (the `rust-run` trigger maps only repo/revision/test-args/cpu/mem). That is a
  shared-lane provisioning decision for the declarative-config/argo-ci-templates
  owners, not a pdftract-bead-local fix.
- Escalation shape: with fault 1 now deployed, the only remaining piece is a
  sccache-bearing builder image reachable as the lane default (or an exposed
  `builder-image` field on `rust-run`). Two consecutive identical-revision `/ci-run`
  submissions (Content-Type: application/json!) then satisfy the full acceptance
  criteria; this note's run-1 command and body are the template for both.

## 7. Evidence pointers

- declarative-config: commit `14b5f91fd` (pushed; parent `7fed1dbe2` = origin/main).
- pdftract HEAD verified pushed at dispatch time: `5594928c` == `origin/main`.
- Local log capture: pod log streamed live to a scratch file (podGC deletes pods on
  completion; the quoted lines in this note are the durable copy).
- Sensor discard evidence: `kubectl -n argo-events logs deploy/ci-generic-sensor`
  (the `body.template does not exist` discard at 16:58:18Z, quoted above).
