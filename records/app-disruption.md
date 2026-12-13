# The app under a worker drain: a request probe, the network policies and the memory

## Goal

Prove what a user sees while a worker is drained and the database switches over, with a probe that sends five requests a second through the Gateway and counts every failure. Then check the two network-policy promises (the database is closed to other namespaces, the backend has no egress to the internet) and measure the memory of every container in `app`, `cnpg-system` and `kyverno` under that load.

This record is the first run (2026-12-08, the branch before the Longhorn change). It found two things the plan did not expect: the drain blocks on Longhorn's instance-manager PodDisruptionBudget, and the app's `/api/v1/health` stayed 503 for 88 s after the database had switched over in 4 s. Both are in *What happened*.

## Commands

From the repository root, in zsh, with the cluster up (`make up`, `make gitops-up REVISION=main`):

```
export PATH="${PWD}/.tools/bin:${PATH}"
export KUBECONFIG=~/.local/state/orrery/kubeconfig
make ca-export                                              # the lab CA the probe trusts
kubectl cnpg status app-db -n app                         # who is the primary, and on which worker
make probe-run DURATION_SECONDS=300 > /tmp/probe.out &                # the probe: 5 requests a second for 300 s, one line per second
sleep 30
kubectl drain orrery-w2 --ignore-daemonsets --delete-emptydir-data --timeout=10m   # w2 held the primary app-db-1
kubectl uncordon orrery-w2                                # after the drain finished or timed out
```

What each step does in the cluster: the probe resolves `app.orrery.test` to the Gateway's address and alternates `/api/v1/health` (the backend, which reads the database) and `/` (the frontend). `kubectl drain` cordons the worker and evicts its Pods through the Eviction API, which the PodDisruptionBudgets can refuse. CloudNativePG sees its primary on an unschedulable node and switches over to the other instance.

Network policies (a throwaway Pod in `default`, and the backend itself):

```
kubectl -n default run np-db --rm -i --restart=Never --image=docker.io/library/busybox:1.37 --command -- sh -c 'nc -z -w 5 app-db-rw.app.svc 5432; echo "nc exit $?"'
kubectl -n default run np-ctl --rm -i --restart=Never --image=docker.io/library/busybox:1.37 --command -- sh -c 'wget -q -T 8 -O /dev/null https://example.com; echo "wget exit $?"'
kubectl -n app exec deploy/app-your-service-name-backend -- python3 -c "
import urllib.request
try:
    urllib.request.urlopen('https://example.com', timeout=8); print('reached')
except Exception as e: print('refused:', type(e).__name__, e)"
```

Memory: every 15 s, `kubectl get --raw /api/v1/nodes/<node>/proxy/metrics/cadvisor`, the lines `container_memory_working_set_bytes` of the namespaces `app`, `cnpg-system` and `kyverno` (the cluster has no metrics-server), and the maximum per container.

## Expected

The probe's lines (times are the local clock of the run; the clock of the cluster's events is one hour behind, UTC):

```
✓ 12:03:48 5/5
✓ 12:03:49 5/5
✓ 12:03:50 5/5
✗ 12:03:51 0/5 (000 ×5)
✗ 12:03:52 2/5 (000 ×3)
✗ 12:03:53 3/5 (000 ×2)
✗ 12:03:54 2/5 (000 ×3)
✓ 12:03:55 5/5
✓ 12:03:56 5/5
✗ 12:03:57 2/5 (503 ×3)
✗ 12:03:58 2/5 (503 ×3)
✗ 12:03:59 2/5 (503 ×3)
✗ 12:04:00 2/5 (503 ×3)
✗ 12:04:01 2/5 (503 ×3)
✗ 12:04:02 2/5 (503 ×3)
✗ 12:04:03 2/5 (503 ×3)
✗ 12:04:04 2/5 (503 ×3)
✗ 12:04:05 2/5 (503 ×3)
✗ 12:04:06 2/5 (503 ×3)
✗ 12:04:07 2/5 (503 ×3)
✗ 12:04:08 2/5 (503 ×3)
✗ 12:04:09 2/5 (503 ×3)
✗ 12:04:10 2/5 (503 ×3)
✗ 12:04:11 2/5 (503 ×3)
✗ 12:04:12 2/5 (503 ×3)
✗ 12:04:13 2/5 (503 ×3)
✗ 12:04:14 2/5 (503 ×3)
✗ 12:04:15 2/5 (503 ×3)
✗ 12:04:16 2/5 (503 ×3)
✗ 12:04:17 2/5 (503 ×3)
✗ 12:04:18 2/5 (503 ×3)
✗ 12:04:19 2/5 (503 ×3)
✗ 12:04:20 2/5 (503 ×3)
✗ 12:04:21 2/5 (503 ×3)
✗ 12:04:22 2/5 (503 ×3)
✗ 12:04:23 2/5 (503 ×3)
✗ 12:04:24 2/5 (503 ×3)
✗ 12:04:25 2/5 (503 ×3)
✗ 12:04:26 2/5 (503 ×3)
✗ 12:04:27 2/5 (503 ×3)
✗ 12:04:28 2/5 (503 ×3)
✗ 12:04:29 2/5 (503 ×3)
✗ 12:04:30 2/5 (503 ×3)
✗ 12:04:31 2/5 (503 ×3)
✗ 12:04:32 2/5 (503 ×3)
✗ 12:04:33 2/5 (503 ×3)
✗ 12:04:34 2/5 (503 ×3)
✗ 12:04:35 2/5 (503 ×3)
✗ 12:04:36 2/5 (503 ×3)
✗ 12:04:37 2/5 (503 ×3)
✗ 12:04:38 2/5 (503 ×3)
✗ 12:04:39 2/5 (503 ×3)
✗ 12:04:40 2/5 (503 ×3)
✗ 12:04:41 2/5 (503 ×3)
✗ 12:04:42 2/5 (503 ×3)
✗ 12:04:43 2/5 (503 ×3)
✗ 12:04:44 2/5 (503 ×3)
✗ 12:04:45 2/5 (503 ×3)
✗ 12:04:46 2/5 (503 ×3)
✗ 12:04:47 2/5 (503 ×3)
✗ 12:04:48 2/5 (503 ×3)
✗ 12:04:49 2/5 (503 ×3)
✗ 12:04:50 2/5 (503 ×3)
✗ 12:04:51 2/5 (503 ×3)
✗ 12:04:52 2/5 (503 ×3)
✗ 12:04:53 2/5 (503 ×3)
✗ 12:04:54 2/5 (503 ×3)
✗ 12:04:55 2/5 (503 ×3)
✗ 12:04:56 2/5 (503 ×3)
✗ 12:04:57 2/5 (503 ×3)
✗ 12:04:58 2/5 (503 ×3)
✗ 12:04:59 2/5 (503 ×3)
✗ 12:05:00 2/5 (503 ×3)
✗ 12:05:01 2/5 (503 ×3)
✗ 12:05:02 2/5 (503 ×3)
✗ 12:05:03 2/5 (503 ×3)
✗ 12:05:04 2/5 (503 ×3)
✗ 12:05:05 2/5 (503 ×3)
✗ 12:05:06 2/5 (503 ×3)
✗ 12:05:07 2/5 (503 ×3)
✗ 12:05:08 2/5 (503 ×3)
✗ 12:05:09 2/5 (503 ×3)
✗ 12:05:10 2/5 (503 ×3)
✗ 12:05:11 2/5 (503 ×3)
✗ 12:05:12 2/5 (503 ×3)
✗ 12:05:13 2/5 (503 ×3)
✗ 12:05:14 2/5 (503 ×3)
✗ 12:05:15 2/5 (503 ×3)
✗ 12:05:16 2/5 (503 ×3)
✗ 12:05:17 2/5 (503 ×3)
✗ 12:05:18 2/5 (503 ×3)
✗ 12:05:19 2/5 (503 ×3)
✗ 12:05:20 2/5 (503 ×3)
✗ 12:05:21 2/5 (503 ×3)
✗ 12:05:22 2/5 (503 ×3)
✗ 12:05:23 2/5 (503 ×3)
✗ 12:05:24 4/5 (503 ×1)
✓ 12:05:25 5/5
✓ 12:05:26 5/5
✓ 12:05:27 5/5
```

The whole run: 1500 requests, 275 failed (`000` x13, `200` x1225, `503` x262), and `✗ ... longest failed run 88 s; first failed 12:03:51, last failed 12:05:24`. Everything before 12:03:51 and after 12:05:24 is ✓ 5/5.

The timeline (cluster time shown as local, +1 h from the events):

| Time | What |
|---|---|
| 12:03:50 | `kubectl drain orrery-w2` starts; the primary `app-db-1` is on w2 |
| 12:03:51 | the backend and frontend on w2 are stopped (`Killing`); their replacements stay Pending (spread constraints, w2 is cordoned); the probe sees `000` for 4 s (12:03:51 to 12:03:54) |
| 12:03:57 | CloudNativePG: `SwitchingOver: Current primary is running on unschedulable node orrery-w2, switching over from app-db-1 to app-db-2` |
| 12:04:01 | `app-db-2` is the primary (promotion time 11:04:01 UTC): 4 s after the switchover began |
| 12:03:57 to 12:05:24 | the probe's `/api/v1/health` answers 503 every time (3 of the 5 requests a second; `/` is 200), the backend logs `Readiness check failed (database_unreachable)` |
| 12:05:24 | the 503s stop; `app-db-1`, which restarted as a standby, had been Running on w2 until 12:05:28 when it was evicted |
| 12:05:30 | `app-db-1` Pending (its required anti-affinity forbids w1); Cluster status `Waiting for the instances to become active` |
| 12:03:50 to 12:08:00 | the drain keeps printing `Cannot evict pod ... longhorn-system/instance-manager-f1a73dea...: ... would violate the pod's disruption budget`; the `kubectl drain` was cut by `timeout 250` at 12:08:00 |
| 12:08:05 | `kubectl uncordon orrery-w2` |
| 12:08:06 to 12:08:19 | `app-db-1` Init then Running on w2, as a standby (`streaming`, async); the backend and frontend replacements run on w2; the Cluster is `healthy` |

The PodDisruptionBudgets held: `app-db-primary` (minAvailable 1) refused to evict `app-db-1` until the switchover, the backend and frontend (minAvailable 1 of 2) kept one Pod each on w1 throughout (`kubectl -n app get pdb` showed ALLOWED DISRUPTIONS 0 once the other Pod was Pending).

Network policies:

- from `default`, `nc -z -w 5 app-db-rw.app.svc 5432` exits 1 (refused or timed out): closed;
- from `default`, `wget https://example.com` exits 0 (the control: the Pod can reach the internet);
- from the backend, `urllib` to `https://example.com`: `refused: URLError <urlopen error [Errno 101] Network is unreachable>`.

Memory: the peak working set per container over the run (Mi), and the requests they gave (before and after the retune of this task):

| Container | Peak | Request before | Request after |
|---|---|---|---|
| backend | 121 | 160 | 160 |
| frontend | 171 | 384 | 384 (kept: earlier runs peaked at 243 and 271 under 60 requests a second, and one sample here is not enough to lower it) |
| app-db-1 postgres (standby) | 70 | 256 | 256 (the limit is the OOM line and `shared_buffers` is not yet full) |
| app-db-2 postgres (primary) | 96 | 256 | 256 |
| cnpg operator | 62 | 72 | 80 |
| kyverno admission | 120 | 96 | 152 |
| kyverno background | 68 | 40 | 88 (limit 192) |
| kyverno cleanup | 81 | 80 | 104 |
| kyverno reports | 98 | 68 | 128 (limit 256) |

Node working sets read after the drain (the memory the kubelet reports, against the node's capacity): `orrery-cp1` 2963 of 5908 Mi (50 %), `orrery-w1` 4724 of 7924 Mi (60 %), `orrery-w2` 3743 of 7924 Mi (47 %). Every node is under 80 %. The memory requests on `orrery-w1` are 71 % of its allocatable memory, before the retune.

## What happened

- **The drain did not finish.** CloudNativePG reacted to the cordon with a switchover as its documentation says, and the app's PodDisruptionBudgets held. But the Longhorn instance-manager's PodDisruptionBudget (`kubectl -n longhorn-system get pdb`) refused the eviction for the rest of the run: the database volumes have one replica each (`longhorn-single`), and Longhorn's `node-drain-policy` is `block-if-contains-last-replica`. The fix of this task is `defaultSettings.nodeDrainPolicy: allow-if-replica-is-stopped` in `gitops/values/longhorn.yaml`: CloudNativePG keeps the data on the other instance, the evicted instance's volume detaches so its replica stops, and it returns with the node. This run did not have it; it is the reason to rerun after the change is on `main`.
- **The window was 88 s, not 4 s.** The switchover itself took 4 s (12:03:57 to 12:04:01), but `/api/v1/health` stayed 503 (`database_unreachable`) until 12:05:24. The investigation of the next session (below, "The root cause") found why: the database was ready, but the Service `app-db-rw` had no endpoint, because CloudNativePG could not set the `primary` label on the new primary's Pod. The `000` for 4 s at the start was CoreDNS (below).
- The evicted Pods went to w1 or stayed Pending: the monitoring, cert-manager, Kyverno, Cilium operator and Longhorn Deployments moved to w1 (w1 working set 4724 Mi); the backend, the frontend and `app-db-1` waited Pending (topology spread and required anti-affinity) until the uncordon, as expected.
- The first run of the memory sampler showed Kyverno's four controllers above their requests (admission 120 Mi against 96 Mi, background 68 Mi against 40 Mi); the retune raises them. The cnpg operator stays well under its limit.

### The root cause (investigation, tests C and C2, 2026-12-08)

Run 1's configuration, sampled every 0.3 to 0.5 s with the logs of both instances and of the operator (UTC, drain of `orrery-w2`, which held the primary, the CloudNativePG operator Pod and the Gateway's L2 lease; probe window 101 s):

| Time | What |
|---|---|
| 12:14:35.7 | `kubectl drain orrery-w2`; evictions go out at once for the primary `app-db-2`, the operator, Kyverno's only admission controller, CoreDNS and the app Pods |
| 12:14:35.97 | `Cannot evict pod as it would violate the pod's disruption budget` for `app/app-db-2`: the PDB `app-db-primary` selects the Pod labelled `cnpg.io/instanceRole=primary` |
| 12:14:37.57 | operator: `Primary is running on an unschedulable node, will try switching over`; 38.83 `Setting primary label to unhealthy in the old primary during failover`: the PDB stops covering the old Pod |
| 12:14:40.4 | the operator Pod is evicted (it has no PDB); 12:14:41.6 the single Kyverno admission controller is evicted |
| 12:14:43.9 to 12:14:47.1 | old primary: fast shutdown (`ShutDownFastImmediate`), `Releasing primary lease`; `app-db-1`: `Acquired primary lease` 44.4, `server promoted` 46.8, `Finished setting myself as primary` 47.1. The database is ready 7.4 s after the demotion began |
| 12:14:50.4 | the new operator Pod starts on the other worker (10 s without an operator) and tries `Setting primary label {app-db-1}` |
| 12:14:51.4 to 12:15:35.0 | every attempt fails: `failed calling webhook "ivpol.mutate.kyverno.svc-fail": ... Post "https://kyverno-svc.kyverno.svc:443/ivpol/mutate/app-images?timeout=10s": dial tcp 10.110.91.246:443: connect: no route to host`, with exponential backoff (0.15 s doubling to 21 s) |
| 12:15:52 | the replacement Kyverno admission Pod is Ready (two image pulls on a worker that never ran it) |
| 12:16:16.07 | the next operator attempt (41 s after the last) succeeds; `app-db-rw` has the new primary at 12:16:16.24; the probe is green again at 12:16:16 |

The webhook `ivpol.mutate.kyverno.svc-fail` belongs to the ImageValidatingPolicy `app-images`, has `failurePolicy: Fail`, and sees every Pod update in the namespace `app`, including the operator's label patch. With one admission controller, a drain that takes its node blocks the patch, and with no `primary` label the rw Service has no endpoint. In run 1 the operator and Kyverno were evicted together as well, which also explains why the old primary kept refusing eviction (it kept the `primary` label).

Two more observations. (1) Test C (drain of the node that did not hold the operator or Kyverno): window 10 s, the `000`s were CoreDNS: both replicas were on the drained node, there was no PodDisruptionBudget, and the drain evicted both together, so for 8 s no name resolved (the backend's health check resolves `app-db-rw.app.svc`, so it timed out instead of answering 503). (2) In test C2 the Gateway answered nothing for 9 s from 0.2 s after the cordon, on both paths; the L2 lease did not move and the cause was not found (open item).

**The fixes** (each its own commit): two Kyverno admission replicas with a PodDisruptionBudget of `minAvailable 1` and the chart's preferred anti-affinity (the background, cleanup and reports controllers stay at one: none is in a request path); two CloudNativePG operator replicas (leader election is the chart's default), spread over the hostnames, with a PodDisruptionBudget from `gitops/cnpg-extra` (the chart has none); a CoreDNS PodDisruptionBudget (`gitops/cilium-config/coredns-pdb.yaml`; the open item is to spread CoreDNS over the nodes, which Talos does not let us configure); and an egress policy for `orrery.io/db-client` Pods (DNS and 5432), because the chart's default-deny had blocked them. The final run with these fixes is the next section.

### The final run, with the fixes (2026-12-08, `GITOPS_REVISION=feat/probe`)

Fresh `make up` (133 s) and `gitops-up` (506 s), every Application Synced and Healthy. Placement before the drain (the preferred spread worked): Kyverno admission `...-8zzjt` on w2 and `...-slmmq` on w1; operator `...-p28rh` on w2 and `...-mj4zp` on w1; the database primary `app-db-1` on **w2**, replica on w1; backends and frontends one each per worker; both CoreDNS Pods on w2 (Talos gives no spread knob: the open item). The L2 lease was held by w1. The primary's worker therefore held one of each pair, and both CoreDNS replicas.

The drain of w2 (`kubectl drain orrery-w2 --ignore-daemonsets --delete-emptydir-data --timeout=10m`, started 12:49:10.4) finished in 40 s with rc 0 (Longhorn's `allow-if-replica-is-stopped` took effect); uncordon 12:49:52.2. The probe (every second, UTC) around the switchover:

```
✓ 12:49:07 5/5
✓ 12:49:08 5/5
✓ 12:49:09 5/5
✓ 12:49:10 5/5
✗ 12:49:11 3/5 (503 ×2)
✗ 12:49:12 1/5 (000 ×2, 503 ×2)
✗ 12:49:13 0/5 (000 ×5)
✗ 12:49:14 0/5 (000 ×5)
✗ 12:49:15 0/5 (000 ×4, 503 ×1)
✗ 12:49:16 2/5 (503 ×3)
✗ 12:49:17 2/5 (503 ×3)
✗ 12:49:18 4/5 (000 ×1)
✗ 12:49:19 4/5 (000 ×1)
✓ 12:49:20 5/5
✓ 12:49:21 5/5
✓ 12:49:22 5/5
✓ 12:49:23 5/5
```

Whole probe run (it was cut at 12:51:58 by my driver, 2 min after the uncordon): 214 seconds, **9 failed seconds, all consecutive (12:49:11 to 12:49:19)**: pass (at most 10). Every other second was 5/5.

What the window was made of (UTC):

| Time | What |
|---|---|
| 12:49:10.46 | operator (leader, on w2): `Primary is running on an unschedulable node, will try switching over`; 10.78 `Setting primary label to unhealthy in the old primary`; the PDB `app-db-primary` refuses `app-db-1` once at 10.23 and lets it go once relabelled |
| 12:49:11.2 / 13.7 | Kyverno admission `...-8zzjt` and the operator `...-p28rh` are evicted from w2; **the other replica of each stayed up** |
| 12:49:11.5 | `app-db-rw` has no endpoint; the client's first `ConnectionRefused` at 11.8 (no `gaierror`: CoreDNS stayed up, because its PDB made the drain evict one replica at a time, 12:49:10.4 then 18.7, after the replacement was Started at 14.4) |
| 12:49:15.5 | the operator on w1 acquires the leader lease (`LeaderElection`), 1.8 s after the old leader stopped |
| 12:49:17.7 | the new primary `app-db-2` is promoted; 17.68 `Setting replica label`, **17.81 `Setting primary label` (the label patch, no webhook error)**; the rw EndpointSlice has the new primary at 18.68; the client's first answer from it at 18.84 |
| 12:49:18 to 19 | the last two failed seconds: one `000` each (the Gateway, see below), health 200 again from 12:49:19 |
| 12:49:23.1 | `app-db-1` (old primary) evicted; 12:50:18 back as a replica and Ready after the uncordon |

The label patch was done 0.1 s after the promotion, with Kyverno's webhook answered by the surviving admission controller: the 85 s of run 1 and C2 are gone. The remaining window is the database switchover itself (demotion 12:49:10.5 to promotion 12:49:17.7, 7.2 s) plus the Gateway second.

**The Gateway silence, again.** Probe seconds 12:49:12 to 12:49:15 show `000` x2, x5, x5 and x4 (all paths, curl timeouts), 12:49:18 and 19 one each; the body loops saw one `000` (12:49:12.5, `/`). This time the L2 lease holder (w1) was **not** the drained node and held it before, during and after (`fast-l2lease.txt`), so the lease holder is not the cause. Sampled every 0.3 to 0.5 s and unchanged through the window: the Gateway Service (`10.231.0.210`, LoadBalancer), its EndpointSlice, the `CiliumEnvoyConfig` `cilium-gateway-orrery-gateway` (`resourceVersion` 6925 throughout, so the listener configuration was not rewritten); the `cilium-envoy` log of the lease node has no line between 12:46:52 and the end; no Cilium drop except the router solicitation. What did happen on that node: its Cilium agent logged about 30 lines a second between 12:49:10 and 12:49:17, mostly new endpoints (it received the Pods evicted from w2; one `warn` about a CEP revision conflict at 12:49:21) and one of the two `cilium-operator` replicas (w2) was evicted, its replacement on `orrery-cp1` Ready at 12:49:21.9. The cause is not found; the evidence points to load or endpoint churn on the node that carries the VIP and receives the evicted Pods rather than to any object that changed.

Memory after the run (kubelet working set at the node root, and the sum of memory requests, with the two Kyverno and two operator replicas): `orrery-cp1` 3127 of 5908 Mi (53 %), requests 23 %; `orrery-w1` 4561 of 7924 Mi (58 %), requests 5702 Mi = 76 % of allocatable; `orrery-w2` 2545 Mi (32 %), requests 17 %. Every node is under 80 % for both. `orrery-w1` holds nearly everything after the drain, so its 76 % requests is the figure to watch: one more 80 Mi replica there would not fit under 80 %.

## Time taken

- First run: `make up` 133 s, `gitops-up` 535 s, the probe and the drain 300 s, the teardown (`gitops-down` and `down`) about 4 min. Final run: `make up` 133 s, `gitops-up` 506 s, the drain 40 s, the probe window 9 s.

## What to remember

- A worker drain on this platform needs three things to agree: the app's PodDisruptionBudgets (they hold), CloudNativePG's switchover (it works within 4 s), and Longhorn's drain policy (it must be `allow-if-replica-is-stopped` because the volumes have one replica).
- The database switching over is not the same as the app recovering: measure with a probe through the Gateway, not with `kubectl cnpg status`.
- Anything on the path of a switchover must survive the drain too: the label patch of the operator goes through Kyverno's webhook (failurePolicy Fail), so both need two replicas on two nodes and a PodDisruptionBudget.
- `make probe-run DURATION_SECONDS=300` prints one line per real second; its result line gives the longest failed run, the window.
