# External Secrets and the readers of OpenBao

## Goal

Install the operator that will copy values from OpenBao into Kubernetes Secrets, and give the add-ons and the app their own reader
login. Since the second change it makes the lab's own five Secrets from OpenBao. Chart 2.15.0, the version the service template pins, images by digest.
Runbook: [openbao.md, "External Secrets"](../docs/operations/openbao.md#external-secrets).

## Commands

After the merge, on the lab (the rest is in the runbook, with the server-side dry run the webhook must refuse):

```
kubectl -n argocd get application external-secrets
kubectl -n external-secrets get pods
kubectl get secretstores,externalsecrets -A
```

## Expected

`Synced` and `Healthy`, two Pods `Running` and Ready, `No resources found` until the Secrets moved.

## What happened

On the lab (2026-12-24, the operator alone): the first minutes showed `OutOfSync` and `Missing` and
`doesn't have a resource type secretstores`; one `FailedMount` (`external-secrets-webhook` not found) while cert-manager issued the
certificate in the same second, which is harmless; `Synced` and `Healthy` at 3m19s, two Pods with 0 restarts, the certificate
`True`, no stores. The server-side dry run was refused by the webhook (`namespace should either be empty or match`), so the API
server reaches it through the CiliumNetworkPolicy. `app-app-local`, `app-monitoring` and `app-velero` were listed; a first try
without the login gave `permission denied` on both lists.

The move of the five Secrets, on the lab (2026-12-25): the health setting was there first (the check printed `2`), then the merge and
`make gitops-up`. The three stores were `Valid` and `True` when they were two and a half minutes old, so the eight warnings, which
need 15 minutes, had no time to fire. The five ExternalSecrets were `SecretSynced` and `True`, the 22 Applications `Synced` and
`Healthy`. `scripts/openbao.sh seed` then said `0 written now` and `the token is revoked`, `2 checks passed`. The operator reads
OpenBao through the lab's CiliumNetworkPolicies.

The move of the five Secrets, tried on kind (2026-12-25, made-up values, no Argo CD, Cilium, Prometheus, Longhorn or database):

- An empty cluster: the Pods waited, `openbao.sh seed` wrote seven values, the stores and ExternalSecrets became ready, the Pods ran.
- Secrets made by the old `gitops.sh` functions: taken over with equal data, type and object; no Pod restarted.
- Before the seed, with only the manifests applied: Secrets' data unchanged, each got the label `reconcile.external-secrets.io/managed`;
  5 ExternalSecrets and 3 stores not ready, both metrics at 1.
- A second seed wrote nothing; a changed value arrived; OpenBao scaled to 0 left every Secret, and new Pods started with them.
- Deleting one ExternalSecret, all of them, the operator with its CRDs, or OpenBao left every Secret.
- With the operator gone, the webhook refused every delete: `gitops.sh down` removes the webhook, then the finalizers.

Tried on kind (2026-12-24, a throwaway cluster, made-up values): OpenBao as the rehearsal installs it, cert-manager v1.21.3, the
operator from the rendered chart, the repository's Issuer, NetworkPolicies and roles.

- `monitoring`, `velero` and `app` each read their own value.
- Refused, with no Secret made: another namespace's role, another add-on's path, `apps/` from an add-on, `platform/` from the app.
- A changed value arrived; the Secret stayed while the operator was away and followed again after.
- A token through the API for `monitoring/external-secrets` is allowed, for another account refused.
- The webhook accepted a valid store and refused one naming another namespace's ServiceAccount.
- The controller worked with no leader election right.
- Without the controller's egress policy the sync failed; a Pod without Prometheus' labels could not read the metrics.

With Argo CD 3.6.3 on kind (2026-12-25; left out: coredns, longhorn, cilium-config, loki, tempo, the collectors, kyverno,
barman-cloud; Cilium and Gateway kinds as empty CRDs, `longhorn` classes from kind's provisioner, one database instance):

- From a healthy `main`, the two merges arriving without `gitops-up`: root's sync `Succeeded`, every Application `Synced` and
  `Healthy`, the five Secrets with the same UID and data, no Pod restarted except Argo CD's own at the first merge, the eight alerts.
- The same with `app-db` before `openbao` and the reverse; see [findings.md](findings.md) for the StorageClass.
- The eight alerts fired in Prometheus about 17 minutes after the second merge, and cleared after the seed step (7 values from the
  live Secrets, no Pod restarted). A changed database password needs the label `cnpg.io/reload=true`.

**Not proven:** a fresh install in the new wave order, `gitops.sh down` end to end, Velero against R2 and the database's backup with the
moved keys, and that the CiliumNetworkPolicies refuse what they should.

## Time taken

The move on the lab: under three minutes from the stores' creation until all were ready. The rest was not measured.

## What to remember

- **A store in the same wave as its user never blocks:** Argo CD is told that a store or ExternalSecret is `Healthy`.
- **Every ExternalSecret has a finalizer,** even with `deletionPolicy: Retain`, and the webhook checks deletes too.

- **The controller's Pod is as good as cluster admin.** It creates and reads every Secret, so it can make a token Secret for any
  ServiceAccount and read `openbao/openbao-unseal`. Switching off `serviceAccountTokenCreate` closes the direct route only.
- **cert-manager issues the webhook's certificate:** the chart's certificate controller would read every Secret too.
- **No cluster-wide kind and no push.** Their CRDs are not installed; the CRDs of the namespaced generators are.
- **Own PodMonitor:** the chart's monitors would also reach the webhook, which only the API server may call.
