# The template app: signed images by digest, production's shape, behind the Gateway

Talos v1.14.7, Kubernetes v1.36.7, the template chart `your-service-name` 4.5.2 (signed, from `ghcr.io/lodestar-platform/fullstack_template/charts`), Cilium 1.20.5, Kyverno 1.20, CloudNativePG 1.30.2.

## Goal

Run the template app the way its own production values describe it (two backend and two frontend replicas, PodDisruptionBudgets, `verify-full` to the database, default-deny network policies), differing only where a three-worker lab must: no identity provider, no External Secrets Operator, the autoscalers off, smaller requests. It is reached at `https://app.orrery.test` (10.231.0.210) through the Gateway.

## Decisions

- **Application `app`** (`gitops/apps/templates/app.yaml`): wave 3 (needs the Gateway, the policy `app-images` and the database `app-db`), namespace `app` (made by `policies`), value files `values.production.yaml` (inside the chart) then `gitops/values/app.yaml`. Three sources: the chart, this repository (`ref: values`), and `gitops/app-extra`, as a source rather than its own Application: same project, same wave, one sync, one health.
- **Project `apps`**: this repository and the chart's repository as sources, namespace `app` as the only destination, `clusterResourceWhitelist: []`. The app is a workload: it must not be able to change the cluster. `gitops-down` deletes it with `platform` and `default` (all three are `Delete=false`).
- **Lab differences** (each commented in `gitops/values/app.yaml`): images by digest from the public registry (no pull secret); `AUTH_MODE: none` with `ALLOW_ANONYMOUS: "true"` (the lab has no identity provider and is reachable only from the host); `LOG_LEVEL: INFO` (production's WARNING hides the request lines); `secrets.existingSecret: app-secrets` and no ExternalSecret; the HorizontalPodAutoscalers off with 2 replicas each; requests from measurement.
- **Secrets**: `app-secrets` comes from OpenBao through External Secrets (`gitops/app-extra/external-secrets.yaml`).
- **Database**: `app-db-rw.app.svc`, database `service_template`, user `app`, `DB_SSLMODE: verify-full` (production's), the CA from `app-db-ca` (`ca.crt`). CloudNativePG's server certificate names `app-db-rw.app.svc` among its SANs (`app-db-rw`, `.app`, `.app.svc`, `.app.svc.cluster.local`, and the `-r` and `-ro` forms). The interface in the plan named `app-db-app`; CloudNativePG makes none when `bootstrap.initdb.secret` is set, so the app reads `app-secrets` (`DB_USER`, `DB_PASSWORD`, `STATS_PASS`).
- **Network**: the chart's default-deny stays. Cilium's CIDR rules do not match Pod IPs, so the chart's required `externalDatabase.egressCIDR` is `192.0.2.1/32` (TEST-NET-1, matches nothing) and the real allow is by selector (`backend.networkPolicy.extraEgress`, `networkPolicy.migrationExtraEgress`: Pods `cnpg.io/cluster: app-db`, TCP 5432). `gitops/app-extra/cilium-network-policy.yaml` adds `app-from-gateway` (the Gateway's Envoy is the reserved identity `ingress`, which no NetworkPolicy can select) and `app-backend-to-otlp` (`toEntities: [host]`, 4318).
- **Traces**: the chart cannot pass `HOST_IP`. The node agent gets a Service (`service.enabled: true` in `gitops/values/otel-agent.yaml`; the collector chart defaults to `internalTrafficPolicy: Local` in daemonset mode), so a backend sends to the agent on its own node: `http://otel-agent.monitoring.svc:4318`. The `host` entity alone was enough.
- **Migration Job name** (chart 4.5.2; see the last section for 8.0.0): `app-your-service-name-migrate-r1`, always `-r1` under Argo CD (the chart names it by `Release.Revision`). An upgrade would collide with the kept Job. **The upgrade is not run here.** It waits for the template release that adds `migration.jobName: checksum` and `migration.ttlSecondsAfterFinished`; orrery will then set `migration.jobName: checksum` and `migration.ttlSecondsAfterFinished: null` in `gitops/values/app.yaml`, and the upgrade test (an old release, a request loop, the new release, zero failures) is done then.

## Commands

On branch `feat/app` (pushed first: Argo CD reads the branch from GitHub). `$K` is `--kubeconfig ~/.local/state/orrery/kubeconfig`.

```
make check
make gitops-lint
make addons-verify
ORRERY_YES=1 bash -c 'yes yes | make up'
make gitops-up REVISION=feat/app
kubectl $K -n argocd get applications
kubectl $K -n app get pods,jobs
make ca-export
curl --cacert ~/.local/state/orrery/orrery-ca.crt --resolve app.orrery.test:443:10.231.0.210 https://app.orrery.test/api/v1/health
curl --cacert ~/.local/state/orrery/orrery-ca.crt --resolve app.orrery.test:443:10.231.0.210 -X POST -H 'content-type: application/json' -d '{"name":"smoke","description":"orrery"}' https://app.orrery.test/api/v1/items
curl --cacert ~/.local/state/orrery/orrery-ca.crt --resolve app.orrery.test:443:10.231.0.210 https://app.orrery.test/api/v1/items
```

The smoke flow is the template's own sample route (`tests.apiPath: /api/v1/items`). Which policy admitted the Gateway's traffic (cilium agent of the node of a frontend Pod; read the selectors of the realized ingress rules of port 3000):

```
kubectl $K -n kube-system exec <cilium-pod> -c cilium-agent -- cilium-dbg endpoint list -o json
```

## Expected

- `app` Synced and Healthy in project `apps` with no condition; backend, frontend (2 each) Running; the Job `app-your-service-name-migrate-r1` Complete (55 s, most of it the wait-for-db init container while the database started). The first readiness answers are 503 `database_unreachable` and `schema_missing`, then OK.
- `/` 200, `/api/v1/health` 200 `{"status":"ok"}`, `http://` 301 to `https://app.orrery.test:443/`. The item POST answers 201; the list shows it (`total` 1).
- Prometheus: `up{job="app-your-service-name-backend"}` 1 for both backends. Loki: `{k8s_namespace_name="app"} |= "<request id>"` finds the backend's line, which carries `trace_id`; Tempo `/api/traces/<trace_id>` returns the spans (`GET /api/v1/items`, two `SELECT`), resource `k8s.namespace.name=app`.
- The two ingress selectors of port 3000 on a frontend: the namespace selector of the chart's own policy (`app-your-service-name-allow-to-frontend`, never matches Envoy) and `reserved:ingress` from `app-from-gateway` only. The chart's Gateway-namespace peer is therefore irrelevant here; the Cilium rule is what admits the traffic.
- Isolation: a Pod in `default` gets a timeout (curl exit 28) to the backend and the frontend, and reaches `https://example.com` (control); the backend's `urllib` to `https://example.com` and `http://1.1.1.1` fails; a Pod in `app` without the backend or migration label gets `no response` from `app-db-rw:5432` (and from the Service IP).
- Measured working sets under 2 minutes of the fastest request loop: backend 91 and 111 Mi, frontend 208 and 243 Mi (271 Mi in the clean rerun), wait-for-db 3 Mi; requests set to 160 Mi (backend) and 384 Mi (frontend), with the limit equal; peak CPU 70 and 90 m. Nodes at 56, 59 and 68 % memory in use. About 28 % of that loop's requests were 429: the app's rate limiter, not a failure.
- A second `gitops-up`: both database Secrets kept, 17 Applications Synced and Healthy in 8 s, Pods unchanged.

## What happened

- The first install went through with no fix: Kyverno admitted the backend, the frontend and the migration Job (its init container is the allowlisted `postgres@sha256:f2f9...`), `verify-full` worked on the first connection (the backend's `/api/v1/health` reads the database, and the migration completed).
- **The migration Job under Argo CD** is a plain Job with `helm.sh/resource-policy: keep` and `ttlSecondsAfterFinished: 86400`. Argo CD shows it Synced, and it is part of the Application's resources, so it is pruned and self-healed like any other object. Not run for 24 h here: after the TTL Kubernetes deletes it and self-heal is expected to recreate it, which runs the migration again. This is for the template's GitOps notes (the fix under way is `migration.ttlSecondsAfterFinished` and a Job name that does not depend on the revision).
- **Found in the database's own policy (Task 4)**: Cilium's drop monitor shows `app-db-1` to `app-db-2` on port 8000 denied (the instance manager's status port; the policy allows 8000 only from the operator and the API server). The Cluster stays healthy and the replica streams; whether a switchover needs that flow is not tested here.
- Requests were set after the first install from the measurement above; that values change was verified by render only.

## Time taken

`make up` 163 s; `gitops-up` 427 s to everything Synced and Healthy (the app about 3 minutes in, after the database).

## What to remember

- The chart's schema refuses unknown top-level keys, so a YAML-anchor helper key fails: write the database egress rule in both places.
- A Cilium cluster needs the `ingress` entity for the Gateway and the `host` entity for a host-network collector; a chart's namespace selectors reach neither.
- The memory limit equals the request in this chart: set requests from the working set with headroom, not from the average.
- The migration Job's name is `-r1` forever under Argo CD; the upgrade waits for `migration.jobName: checksum`.

## Chart 8.0.0 (2026-12-29 rendered and compared; 2026-12-30 rehearsed on kind)

The sections above describe chart 4.5.2. Changed: chart `app` 8.0.0, `values.prod.yaml`, both digests of 8.0.0, the names kept with
`fullnameOverride`, `nameOverride` and `serviceAccount.name`, `migration.jobName: checksum` with no time limit, and the traces'
`service.name` kept with `observability.tracing.serviceName`.

What only 8.0.0 needs is in `gitops/values/app-chart-8.yaml`, committed before the chart and read by the new spec alone.
In one file with the rest, going back failed on kind: Argo CD rendered the old spec (chart 8.0.0) with the reverted values, named
everything `app-*`, made that second set, removed the first and made it again; the app answered 404 and 503 for 39 s.

Rendered with the old and the new values, for local and ovh: the same objects, no Deployment's name or selector differs, and there is no
object with data among them (the database is `gitops/app-db`, not part of the chart). Changed: both Deployments roll (images,
`environment: prod`, `checksum/config`, a topology spread per ReplicaSet, group 10001); the ConfigMap (`ENV: prod`, `BACKEND_ENTRY`,
`BACKEND_GRACEFUL_TIMEOUT_SECONDS`); the NetworkPolicies also select `app.kubernetes.io/instance` and drop the rule to a database
namespace that orrery does not have; the migration Job is a new object. A server-side dry run of the new objects over the old ones on kind
was accepted (without the HTTPRoute and the ServiceMonitor). The migration revision is the same (`0001`).

### Rehearsal on kind (2026-12-30)

Kubernetes 1.36.1, four nodes, Cilium 1.20.5 with orrery's values, Argo CD, Kyverno with three admission replicas, CloudNativePG with two
instances, the Gateway, Argo CD reading a Git server in the cluster. A request a second from outside; a checksum of every table.

- The signer commit: no object changed, no Pod restarted, no request failed.
- The chart commit (twice more after the value file was split off): 40 objects before and after, only the migration Job replaced; the
  data the same; no request failed. About 60 s from the first new Pod to the last old one, after up to 2.5 minutes until Argo CD acts.
- **An old backend container that restarts during the update does not come back**: it reads the new ConfigMap (`BACKEND_ENTRY`) and
  ends with `ModuleNotFoundError: No module named 'app'`. Stopped on purpose, it crash-looped until the rollout removed it; one request
  got 503 in that second. Should both old backends restart before a new one is ready, the app would be down until then.
- The way back: 4.5.2 starts on the database 8.0.0 left (the schema revision is the same), the data is the same, no request failed.
- With Kyverno's admission unreachable, Argo CD can't compare: `app` and `policies` show `Unknown` with `ComparisonError ... failed
  calling webhook`, nothing is applied and the app keeps running. It goes on by itself when admission is back.
- Network rules before and after: a client with the database label and the backend reach the database; a Pod without label reaches
  neither database nor backend, the frontend not the database.

Not rehearsed: Talos, netkit and BPF host routing (the laptop's kind nodes need veth and the node's own rules), OpenBao and External
Secrets (Secrets made by hand), the lab CA through OpenBao, Longhorn, the database's backups and plugin, monitoring, traces, drains.

### In the lab (2026-12-30)

The signer was merged first, then a database backup taken, then the chart. A probe of five requests a second ran through the Gateway.

- Argo CD took the chart 60 s after the merge; the first new Pods came 90 s after it, the last old Pod was gone 80 s later.
- No request failed. The migration Job ran once (22 s). No old backend restarted.
- Afterwards all 22 Applications were Synced and Healthy and `make status` passed its 6 checks.
- The new Pods were admitted by the shared signer's rule, with Talos, OpenBao, External Secrets and Longhorn as the lab has them.

- The data: no rows were counted before the update, so the database's own counters answer afterwards. `pg_stat_user_tables` shows 0 rows
  inserted, changed or deleted in both tables since the server started a day earlier (`items` 0 rows, `alembic_version` 1 row, revision
  `0001`). These counters do not show a TRUNCATE. Next time: count the rows of each table before the merge and after it.

Not checked here: the way back.
