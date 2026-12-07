# CI lane notes

PDFTract's Argo sources and release workflows target the ardenone-cluster `ci`
lane. The lane uses the read-only Kubernetes proxy for inspection and the
`ardenone-cluster-oidc.ardenone.com` issuer for keyless release signatures.

## Historical verification only

Artifacts produced before the lane cutover may still be verified with the
retired issuer `https://iad-ci-oidc.ardenone.com` and its matching certificate
identity. That value is retained only for historical signature verification;
no live workflow or current deployment uses it.

## Drift verification

The deployed PDFTract manifests are coordinated into the flat
`k8s/ardenone-cluster/ci/` paths by the declarative-config lane owner. Run the
local contract test with:

```bash
bash .ci/scripts/test-argo-workflow-drift.sh
```

Once those lane manifests are deployed, the read-only live check is:

```bash
ARGO_LIVE_API_BASE=http://traefik-ardenone-cluster:8001 \
ARGO_LIVE_NAMESPACE=ci \
bash .ci/scripts/check-argo-workflow-drift.sh --live
```
