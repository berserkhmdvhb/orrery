# External Secrets and the readers of OpenBao

## Goal

Install the operator that will copy values from OpenBao into Kubernetes Secrets, and give the add-ons and the app their own reader
login. Nothing uses it yet (moving the values comes after). Chart 2.15.0, the version the service template pins, images by digest.
Runbook: [openbao.md, "External Secrets"](../docs/operations/openbao.md#external-secrets).

## Commands

After the merge, on the lab (the rest is in the runbook, with the server-side dry run the webhook must refuse):

```
kubectl -n argocd get application external-secrets
kubectl -n external-secrets get pods
kubectl get secretstores,externalsecrets -A
```

## Expected

Not run on the lab yet. `Synced` and `Healthy`, two Pods `Running` and Ready, `No resources found`.

## What happened

Tried on kind (2026-12-24, a throwaway cluster, made-up values): OpenBao as the rehearsal installs it, cert-manager v1.21.3, the
operator from the rendered chart, the repository's Issuer, NetworkPolicies and roles.

- `monitoring`, `velero` and `app` each read their own value.
- Refused, with no Secret made: another namespace's role, another add-on's path, `apps/` from an add-on, `platform/` from the app.
- A changed value arrived; the Secret stayed while the operator was away and followed again after.
- A token through the API for `monitoring/external-secrets` is allowed, for another account refused.
- The webhook accepted a valid store and refused one naming another namespace's ServiceAccount.
- The controller worked with no leader election right.
- Without the controller's egress policy the sync failed; a Pod without Prometheus' labels could not read the metrics.

**Not proven there:** the two CiliumNetworkPolicies (kind has no Cilium; plain NetworkPolicies stood in), Argo CD's sync with its
retries on a fresh build, and the alerts in a running Prometheus.

## Time taken

Not measured on the lab.

## What to remember

- **The controller's Pod is as good as cluster admin.** It creates and reads every Secret, so it can make a token Secret for any
  ServiceAccount and read `openbao/openbao-unseal`. Switching off `serviceAccountTokenCreate` closes the direct route only.
- **cert-manager issues the webhook's certificate:** the chart's certificate controller would read every Secret too.
- **No cluster-wide kind and no push.** Their CRDs are not installed; the CRDs of the namespaced generators are.
- **Own PodMonitor:** the chart's monitors would also reach the webhook, which only the API server may call.
