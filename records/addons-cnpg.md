# CloudNativePG: the template app's PostgreSQL, two instances, in the namespace `app`

Talos v1.14.7, Kubernetes v1.36.7, CloudNativePG chart 0.29.2 (operator 1.30.2), PostgreSQL 16.16, Kyverno 1.20, Longhorn 1.13.0.

## Goal

Run the database of the template app with the operator, not by hand: a Cluster of two instances (a primary and a streaming replica), each on its own worker, in the
namespace `app`, with the credentials made once by `gitops-up` and a network policy that lets only the app's Pods in. The app itself comes in the next task.

Decisions:

- `gitops/apps/templates/cnpg.yaml` (wave 0, namespace `cnpg-system`, restricted) and `gitops/values/cnpg.yaml`: the operator, two replicas (leader election is the chart's default; spread over the hostnames; a PodDisruptionBudget of `minAvailable 1` from `gitops/cnpg-extra`, since the chart has none), its image by digest (`1.30.2@sha256:...` as the chart's tag, signature checked with `cosign verify`).
- `gitops/apps/templates/app-db.yaml` (wave 2: it needs the operator's CRDs and webhooks) and `gitops/app-db/`: the StorageClass `longhorn-single`, the Cluster, a PodMonitor and the network policies, in the existing namespace `app`.
- **`longhorn-single`: one Longhorn replica.** CloudNativePG replicates the data itself, so Longhorn's two replicas would keep four copies; CloudNativePG's storage guidance is to let the database replicate and the storage not (<https://cloudnative-pg.io/documentation/current/storage/>). `dataLocality: best-effort` puts the replica on the instance's node.
- PostgreSQL image: `ghcr.io/cloudnative-pg/postgresql:16.16-202611300810-minimal-trixie@sha256:6b2642e8...`, the newest 16.x build at least 7 days old (8 days on 2026-12-08), `minimal` because nothing here needs the extra tools of `standard`. The tag **must** stay in front of the digest: the Cluster's webhook refuses a bare digest.
- Monitoring: `spec.monitoring.enablePodMonitor` is deprecated in 1.30 (its CRD says so), so `podmonitor.yaml` is ours (port `metrics`, 9187).
- Credentials: `gitops-up` ensures namespace `app`, then, only if neither exists, makes `app-db-credentials` (basic-auth, `username: app`) and `app-secrets` (`DB_USER`, `DB_PASSWORD`, `STATS_PASS`, for the chart in the next task) from the same random values, through stdin from a mode-600 temp file. The interface in the plan named a Secret `app-db-app` (CloudNativePG's own); with `bootstrap.initdb.secret` set, CloudNativePG makes none, so the app reads `app-secrets`. `app-db-ca` (key `ca.crt`, for `verify-full`) and `app-db-server` exist. Since 2026-12-25 both Secrets come from OpenBao through External Secrets ([openbao.md](../docs/operations/openbao.md#the-labs-own-secrets)).
- Isolation (`network-policy.yaml`): ingress to the instances only from the other instance (5432), the template's backend and migration Pods or Pods labelled `orrery.io/db-client=true` (5432), the operator (8000) and Prometheus (9187); egress only DNS, the other instance and, in a CiliumNetworkPolicy, the API server (`toEntities: kube-apiserver`, which a plain NetworkPolicy cannot select). The same CiliumNetworkPolicy lets the API server reach port 8000, for `kubectl cnpg status` (see What happened).
- The Kyverno allowlist gets the two images, each as the Pod spells it (`repository:tag`, then `@digest`).

## Commands

On branch `feat/app-db` (pushed first: Argo CD reads the branch from GitHub). `$K` is `--kubeconfig ~/.local/state/orrery/kubeconfig`.

```
make check
make gitops-lint
ORRERY_YES=1 bash -c 'yes yes | make up'
make gitops-up REVISION=feat/app-db
kubectl $K -n argocd get applications
kubectl $K get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep cnpg
kubectl $K -n app get cluster,pods,pdb -o wide
kubectl $K -n app get pods -o jsonpath='{range .items[*]}{.metadata.name}{" init="}{.spec.initContainers[*].image}{"\n"}{end}'
kubectl cnpg status app-db -n app --kubeconfig ~/.local/state/orrery/kubeconfig
```

A client with the password through `secretKeyRef` (never printed). Save this as `client.yaml` for the namespace `app`; for the refusal test use the same Pod in `default` with a dummy `PGPASSWORD` value:

```
apiVersion: v1
kind: Pod
metadata: {name: c-ok, namespace: app, labels: {orrery.io/db-client: "true"}}
spec:
  restartPolicy: Never
  securityContext: {runAsNonRoot: true, runAsUser: 999, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: c
      image: postgres@sha256:f2f98726820d0342055351c6e9d36e705f5bfffb3dd53ff556325114b08afb6d
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
      env:
        - {name: PGPASSWORD, valueFrom: {secretKeyRef: {name: app-db-credentials, key: password}}}
        - {name: PGUSER, value: app}
        - {name: PGDATABASE, value: service_template}
        - {name: PGHOST, value: app-db-rw.app.svc}
        - {name: PGCONNECT_TIMEOUT, value: "2"}
      command: [bash, -c]
      args: ["psql -tAc 'select current_user, current_database()' && echo CONNECTED"]
```

```
kubectl $K apply -f client.yaml
kubectl $K -n app logs c-ok
```

The switchover: make the loop below the Pod's `args` (an insert every 0.2 s, logging `ok` or `fail` with the time), then promote the replica.

```
psql -qc "create table if not exists sw(t timestamptz)"; for i in $(seq 1 400); do if psql -qtAc "insert into sw values (now())" >/dev/null 2>&1; then echo "$(date +%s) ok"; else echo "$(date +%s) fail"; fi; sleep 0.2; done
kubectl cnpg promote app-db app-db-2 -n app --kubeconfig ~/.local/state/orrery/kubeconfig
```

A second `make gitops-up REVISION=feat/app-db` on the same cluster, then the `c-ok` Pod again; then:

```
ORRERY_YES=1 make gitops-down
ORRERY_YES=1 bash -c 'yes yes | make down'
scripts/status.sh --check
```

## Expected

- `make gitops-lint`: 17 resources (apps), 27 (directories, with `gitops/app-db`), 408 (rendered Applications, 80 of them CRDs kubeconform skips), 8 kyverno tests passed.
- The webhook configurations are `cnpg-validating-webhook-configuration` and `cnpg-mutating-webhook-configuration`; `WEBHOOK_RE='cert-manager|longhorn-webhook|kyverno|cnpg'` matches them.
- The instance Pods' init container image is `ghcr.io/cloudnative-pg/cloudnative-pg:1.30.2@sha256:f96f6be3d81ec93819b443c665c575c609342fca840df90d4d87dae314a5b913` (exactly the allowlist entry) and the container is the PostgreSQL image above; Kyverno admitted both instances and the initdb and join Pods.
- `kubectl cnpg status`: `Cluster in healthy state`, `app-db-1` Primary on `orrery-w1`, `app-db-2` Standby (async) on `orrery-w2`, `streaming`, replication slot `active`, with the NetworkPolicies on.
- A labelled client in `app` prints `app|service_template` and `CONNECTED`; the same Pod in `default` prints `psql: error: connection to server at "app-db-rw.app.svc" ... failed: timeout expired`.
- The switchover: the write loop failed from the second after `promote` for about 4 s (15 failed attempts, last `ok` at 40 s, next `ok` at 44 s on a one-second clock), then the new primary was `app-db-2`, 2 of 2 ready.
- The second `gitops-up` printed `✓ database Secrets app-db-credentials and app-secrets kept (they exist)`, and the app user still connected.
- Working sets (kubelet summary API): `app-db-1` 40 Mi, `app-db-2` 55 Mi (Pod totals 55 and 62 Mi), operator 55 Mi; requests set to 256 Mi for each instance (limit equal; review: the instance manager and the backends share the container, and 64 MB of shared_buffers fill under load, so 128 Mi would sit at the limit) and 72 Mi for the operator (limit 144 Mi). Node memory: cp1 50 %, w1 36 %, w2 64 %.
- `gitops-down`: both final checks printed ✓ (`... postgresql.cnpg.io or argoproj.io remains`, and no webhook matching `...|cnpg`). The database's PVCs were gone before Longhorn's `longhorn-uninstall` Job started (the watcher saw no PVC, then the Job).

## What happened

- Found live: the Cluster was refused with `Can't use just the image sha as we can't detect upgrades`; the fix is the tag in front of the digest (the allowlist entry changed with it).
- Found live: `kubectl cnpg status` hung and then showed `ServiceUnavailable` for both instances while replication worked. It reads each instance through the API server's pod proxy; that traffic comes from the control plane's host network, which the isolation did not allow. One ingress rule for `kube-apiserver` on port 8000 fixed it. Replication, the operator and Prometheus needed nothing more.
- The branch's first push held the bare digest, so Argo CD could not compare the Cluster. The fix was applied by hand (server-side apply) to carry on the checks, and Argo CD's automation was switched off on `root` and `policies` for the time. In that state the `app-db` Application could not finish deleting (it cannot diff a Cluster its webhook refuses): the Cluster was deleted by hand and the Application's finalizer removed. The ordered teardown with the corrected commit pushed was not repeated.
- CloudNativePG makes no `app-db-app` Secret when `bootstrap.initdb.secret` is set.

## Time taken

`make up` about 2 min; `gitops-up` 3 min until every other Application was Healthy; the Cluster was healthy 2 min after the image fix; `gitops-down` 657 s (it waited for the stuck Application); a promote took about 4 s of write failures.

## What to remember

- The Cluster's image needs `tag@digest`; a digest alone is refused.
- A database that replicates itself wants storage that does not (`longhorn-single`), or you keep four copies.
- `kubectl cnpg status` goes through the API server, so a strict NetworkPolicy must let the API server reach port 8000; Cilium names it `kube-apiserver`.
- Check `kubectl -n app get secret -o name`, never the data; the password stays in a mode-600 file for the moment it takes `kubectl` to read it.
- The operator injects its own image into every instance Pod: the image policy of the namespace must allow it.
- Two operator replicas: after a switchover only a running operator sets the `primary` label on the new primary's Pod, and a drain of the primary's node used to take the only one ([app-disruption.md](app-disruption.md)).
