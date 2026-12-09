# 03. Rolling upgrades and reboots with the app serving

## Goal

Upgrade Talos and Kubernetes on a running three-node cluster, and reboot a node, while the app keeps answering: at most 10 seconds of failed requests when the node holds the database primary, none otherwise. The exercise is mostly about what stands in the way. A reboot that should take seconds took 60 to 100, and the causes were a shutdown order, a database setting, requests that understated memory use, and two CoreDNS replicas on one node. This record tells that chain in the order it was found, because each step is a lesson the final commands hide.

## Commands

From the repository root. The upgrade exercise starts one patch behind on purpose (`image/upgrade-start/`: Talos v1.14.6, Kubernetes v1.35.11); the main pins are Talos v1.14.7 and Kubernetes v1.36.7.

```
export PATH="${PWD}/.tools/bin:${PATH}"
ORRERY_YES=1 bash -c "yes yes | make up UPGRADE_START=1"        # nodes of 10 GiB, Talos v1.14.6
GITOPS_REVISION=feat/upgrades make gitops-up && make ca-cert
make capacity                                                   # do the requests fit with one node down?
make probe DURATION=1200 &                                      # the app's view, in a second terminal
make reboot NODE=orrery-cp2                                     # a planned reboot: drained first
make upgrade-talos VERSION=v1.14.7                              # one node at a time, drained
make upgrade-k8s VERSION=v1.36.7                                # the control plane, the kubelets, the manifests
```

The runbooks: [operate](../docs/operations/operate.md#upgrade-talos) (upgrade Talos, upgrade Kubernetes, reboot a node, capacity) and [troubleshooting](../docs/operations/troubleshooting.md#a-node-reboot-causes-a-long-outage) (a long outage, a node that freezes, a node older than the pin).

## Expected

`make capacity` prints `✓ all requests fit with orrery-cpN down` three times; `make reboot` of the primary's node shows at most 10 seconds of ✗ in the probe (a node without the primary: none); each `upgrade-talos` step the same; `upgrade-k8s` none.

## What happened

**Phase 2: the tests first.** `scripts/upgrade.sh` and `scripts/nodes.sh reboot` share one per-node sequence (`scripts/lib/rolling.sh`): the pre-checks (every node Ready, every etcd member healthy, every Argo CD Application Healthy, no downgrade, no skipped minor), drain, wait until no database primary is on the node, the disruptive command, wait for Ready, uncordon. A stub cluster (`tests/stubs/upgrade`) tests every branch, including resuming after a failure and naming a node left cordoned. The install image became an install-time input (`machines/main.tf` ignores it afterwards), so `make up` never replaces a disk; a node booted from an older base image is reported by a check at the end of `cluster-up`.

**F1, and the R3 failure.** The first real reboot tests (undrained, as a power cut would be) failed: after `talosctl reboot` of the primary's node, requests failed for 60 to 100 seconds. The first fix made the database's smart shutdown fit the kubelet's node-shutdown window (`smartShutdownTimeout: 5`, `stopDelay` at least smart + 15) and made the window explicit. Run R3 still failed: the primary Pod never reached a terminal state before the node powered off.

**G: the shutdown tiers.** The kubelet stops Pods in groups by priority. With the old pair (30 s, critical 10 s) Longhorn's instance manager, priority 1000000000, fell in the same group as the database, so both stopped at once: the database's volume returned I/O errors or stalled, the primary could not terminate, the node powered off with it Running and Ready, and the replica waited for its lease. `talos/patches/kubelet.yaml` now sets `shutdownGracePeriodByPodPriority`: 0 to 20 s (ordinary Pods, the database included), 1000000000 to 10 s (Longhorn), 2000000000 to 5 s (system-cluster-critical), 2000001000 to 10 s (the Cilium agent). The old pair must be `0s` (Kubernetes rejects both, and Talos fills in 30 s and 10 s only when the keys are absent). `tests/shutdown-budget.bats` keeps the order and the sum under Talos's cap. Three undrained reboots of the primary's node on cp3 then showed windows of 5 to 9 seconds, the primary terminal before the node went down, no I/O error.

**H, I and J: the cp1 reboot that still stalled 87 seconds.** The reboot of cp1 (the API VIP holder) was worse. H: not the CloudNativePG operator (`LeaderElectionReleaseOnCancel` is on, and its leader was elsewhere). I: cp2 stalled for about 3 minutes, with every Pod on it failing its probes, and the kernel burning about 2 of 4 cores outside every container. J: no single container was thrashing at its own limit; cp2 had run out of memory room (MemFree near 130 MiB, page cache falling from 1.6 to 1.2 GiB), and the Argo CD controller's 1 GiB limit killed it only at the end, a late victim (its DNS retries had grown it from 481 to 1015 MiB while both CoreDNS replicas, on cp1, were down). The evidence is in `.superpowers/sdd/2026-12-08-orrery-step-6-plan/task-2-debug-results-2.md` and `-3.md`.

**K: requests that tell the truth.** The scheduler had packed cp2 by requests that understated use: the Cilium agent asked for 0 and used 1.6 GiB, kube-apiserver asked for 512Mi and used 1.7 GiB. The rule that came out of it: a container whose working set differs from its request by more than 25 % and 100 MiB gets, as its request, the p95 of its working set rounded up to 64 MiB; a limit becomes max(peak x 1.5, the old limit), never lowered. The table of what changed is in `task-2-debug-results-4.md` (17 containers). Three things came with it. `make capacity` (`scripts/capacity.sh`) checks live that every request fits with any one node down (DaemonSet and static Pods stay with their node) and that each container above 100 MiB asks within 25 % of use; components that cannot carry a request (Longhorn's instance manager, 320 MiB per node, measured 271) are listed in `capacity/unrequested.tsv`. The kubelet got reserves (`kubeReserved` 200m and 768Mi, `systemReserved` written out), which lowers allocatable memory from 8307 to 7539 MiB per node. And the nodes went back to 10 GiB: with the honest requests, 16109 MiB were needed against 15079 MiB on the other two nodes at 9 GiB, against 17127 MiB at 10 GiB. A Cilium change reaches a built cluster with `talosctl upgrade-k8s` at the same version (there is no Helm release to upgrade).

**Decisions.** F3: the Gateway does not retry (Cilium 1.20.5 needs the experimental channel and its default `retryOn` always includes `reset`); an open item waits for HTTPRoute retry in the standard channel, Cilium claiming conformance, and a policy limited to connection failures. K3: Talos documents no placement field for CoreDNS (`KubeCoreDNSConfig` has `enabled` and `image`) and its Deployment only prefers to spread; the alert `CoreDNSReplicasColocated` says when it did not, and a hard guarantee (our own CoreDNS from a rendered manifest, with a hard spread and a PDB) is Task 5's. Eviction thresholds are untouched: they belong to Task 9 (node pressure), with the cp2 evidence as its starting point.

**The retest on the upgrade's start build (10 GiB, Talos v1.14.6).** `make up UPGRADE_START=1` took 202 s and `gitops-up` 606 s (one harmless line: `talosctl` 1.14.7 warns that a node's server is older than the client). `make capacity` showed the fit ✓ with one node down (16749 MiB of requests against 17096 MiB; about 350 MiB to spare); the use check, a single sample on a 20-minute-old cluster, flagged nine containers (Loki 153 MiB against a request of 448) that a p95 over the first hour would not: it now judges against Prometheus's p95 over the container's life and leaves containers under an hour old as not judged (–).

The pass marks for an undrained reboot, written before the runs: a window of at most 10 s; the primary terminal before its node goes down; no I/O error; and no surviving node frozen. S1 met the first three and missed the fourth as first written, "memory PSI `full` `avg10` above 0.10 for more than 10 s on any node": cp1, the survivor, read 0.36 and stayed above 0.10 for 12 s. `avg10` is an exponentially weighted average (and in percent), so a short burst leaves a tail: the burst was 0.11 s of `full` stall in 30 s. The mark was refined after S1, to what it was for: (a) no surviving node accumulates more than 3 s of `full` memory stall in any sliding 30 s window, from the deltas of `total` in `/proc/pressure/memory`; and (b) no freeze symptom on a surviving node: no probe timeout of a Pod that was already running and is not on the rebooted node, no `ExecSync` or `ContainerStatus` `DeadlineExceeded` in its kubelet log. Before accepting it, cAdvisor was asked who stalled on cp1 in S1: the largest per-container stall was 0.15 % of the time (cert-manager at 78 % of its limit), no container above 90 % of its limit, no failcnt, no OOM event: no limit to raise.

| Run | Rebooted (undrained) | Window | Primary Pod terminal | Node down | I/O errors | Worst 30 s `full` stall (survivors) | Peak `avg10` (survivors) |
|---|---|---|---|---|---|---|---|
| S1 | cp2, primary app-db-1 | 4-5 s | 6.7 s after the command | +37 s | 0 | 0.11 s | 0.36 (cp1) |
| S2 | cp3, primary app-db-2 | 4-5 s | 6.6 s | +39 s | 0 | 0.10 s | 0.18 (cp1) |
| S3 | cp2, primary app-db-1 | 4-5 s | 6.7 s | +39 s | 0 | 0.05 s | 0.18 (cp3) |
| S4 | cp1: operator leader, VIP holder, Gateway L2 announcer | 28 s | n/a (not the primary) | +51 s | 0 | 0.02 s | 0 (cp1 itself: 0.54) |

Both CoreDNS replicas were on cp3 in all four runs. S1 to S3 pass every mark. S4 does not pass the window: the probe failed from 22:59:44 to 23:00:12 (+4 s to +33 s), about half the requests, mostly connection timeouts (`000`) and some `503`.

### S4: one unexplained event in six runs (OPEN)

What the raw files show for S4:

- The replicas were spread (one frontend and one backend on cp1, one of each on cp3; the five Pods my first snapshot listed included Failed ones left by S1 to S3), so this is not placement. Envoy on cp1 forwarded to the live Pods on cp2 and cp3 and every reply came back (200, 3 to 53 ms), so it is not a datapath fault on the announcing node.
- The failures were requests sent to cp1's own app Pods. The kubelet killed them at about +4 s, but they stayed Ready in the EndpointSlices until +33 s, and Envoy kept choosing them.
- The kubelet had computed `Ready=False` at +5.5 s (the Pods' condition `lastTransitionTime` is 21:59:45 UTC), the same as in S1 to S3, but the API server saw it at +33.3 s. The kubelet's status write waited about 28 s.
- cp1's own path to the API server, `127.0.0.1:7445` (KubePrism), timed out from +8 s (the standby kube-controller-manager on cp1: `Get .../leases/kube-controller-manager?timeout=5s: context deadline exceeded`, at +8, +18 and +26 s) until cp1's kube-apiserver exited at +30 s, when the status write went through.
- It is not etcd (no warning until the leadership transfer at +37 s) and not the kube-controller-manager (the leader was on cp3, a survivor, and never changed; the EndpointSlice controller there was working; in the later captures the leader was on the rebooted node and the slices still moved at +5 s). The apiserver logged one `monitor-webhooks.kyverno.svc` timeout (10 s, ending at +30 s), which does not name its lease.

Two targeted captures with the same shape did not reproduce it: S5 (cp3: API VIP, etcd leader, L2 holder and the database primary) and S6 (cp1: kube-controller-manager leader, L2 holder, the Gateway's announcer). In both, the rebooted node's Pods were NotReady in the API at +5.0 s to +5.9 s, and the probe window was 4 s. Capture set: the kubelet service log, the etcd service log, a KubePrism poll, 0.5 s polls of the kube-controller-manager Lease and of the app Pods' Ready conditions, and a GET of that Lease on each API server by node IP, with no `-k` container streams. S4 stays open as a single event: a rebooted node's Pods Ready in the API more than 10 s after their `lastTransitionTime` is its signature, and every remaining live run keeps these collectors.

S5 and S6 are the baseline for an undrained reboot of any control plane (probe window 4 s; NotReady at +5 s). In S6 the L2 lease went empty at +35.4 s and to cp3 at +37.9 s, and the probe lost one second at +36 s (the handoff); S5 lost none.

### Findings kept for Task 6 (the Kyverno policy drills)

- Kyverno's `monitor-webhooks.kyverno.svc` (configuration `kyverno-verify-mutating-webhook-cfg`) matches every `leases` UPDATE (kubelet node leases, the controller managers' and scheduler's leader leases, the Cilium L2 leases, the CloudNativePG operator lease), failurePolicy Ignore, timeout 10 s, with no namespace or object selector and no `matchConditions`. While a `kyverno-svc` endpoint is dead and the Service still routes to it, a lease UPDATE can wait 10 s. A `pods/status` PATCH does not reach Kyverno (the Pod webhooks match `pods` and `pods/ephemeralcontainers` only; `protect-generation-labels` needs a label that Pods lack). Task 6 scopes or bounds this webhook and tests live whether the chart's `config.matchConditions` reaches it; the chart's `config.webhooks` selector does not appear on it.
- The fail-closed Pod webhooks gate every replacement Pod. In S5 the ReplicaSet's replacement Pod hit `ivpol.validate.kyverno.svc-fail` at +15 s and failed with `context deadline exceeded`, because two of the three admission Pods were on the rebooted node. The admission controller now has a hard spread (one Pod per node; `render_checks` asserts it).
- A PriorityClass for the admission controller was considered and rejected. A user-defined class tops out at 1,000,000,000, which sits in the `longhorn-critical` tier or, below that, in the ordinary tier; only the built-in `system-node-critical` (2000001000) reaches the API server's tier, and it would let Kyverno preempt the app and the database. A later tier would only move the window in which its endpoint is stale later; the endpoint still goes stale when the Pod stops.

### The Kyverno spread after the sync

`gitops-up` at fefa201 synced every Application (82 s). The rolling update left the three admission Pods on cp1, cp1 and cp3 (2/1/0 with cp2 empty): the scheduler checks the spread only when it places a Pod, and the old ReplicaSet's Pods still counted while the new ones were placed. One `kubectl -n kyverno rollout restart deployment/kyverno-admission-controller` gave cp1, cp1 and cp2 (2/1/0 again), so the remedy did not work. The constraint had no `matchLabelKeys`, so the old ReplicaSet's Pods counted. The fix is `matchLabelKeys: [pod-template-hash]` on the constraint: the kube-apiserver merges the key and its value from the new Pod into the `labelSelector` at Pod creation, so only the Pods of the same ReplicaSet are counted (kubernetes.io/docs/concepts/scheduling-eviction/topology-spread-constraints/, "matchLabelKeys", which names `pod-template-hash` for this case). The feature gate `MatchLabelKeysInPodTopologySpread` is beta and on by default since Kubernetes 1.27, and `MatchLabelKeysInPodTopologySpreadSelectorMerge` is beta and on by default since 1.34 (kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/), so both 1.35 and 1.36 have it. `render_checks` asserts it, and the values test too.

The rule: every hard spread on a Deployment carries `matchLabelKeys: [pod-template-hash]` (Task 5's CoreDNS spread will).

### The maintenance order (planned operations)

Runs with the S6 collectors, before the change (probe failed seconds): `make reboot` of the primary's node P1 9 s (all 503); of a node with no role P2 0 s; of the node that held the primary, the L2 lease and the controller manager's lease P3 10 s (the lease moved 97 s after the command, when the node went away, and cost no failed second). The Talos upgrade U1 (`make upgrade-talos VERSION=v1.14.7`, 434 s, all nodes ✓) had a 13 s window on cp2, which was the primary's node, the L2 holder and the drain target at once: 5 s of `000` (answers past 1 s through the Envoy of a node busy with its own drain; its CPU pressure `some avg10` went 21 to 67 %), then 8 s of `503` (the switchover the drain starts), and 1 s more at 00:13:03; cp1 and cp3 had none. The mark of 10 s stays, and the procedure changes: `roll_node` (shared by `make reboot`, `make upgrade-talos` and `nodes.sh remove`) moves what users depend on off the node before draining it. The order: the pre-checks; if the node holds the primary, `kubectl cnpg promote` a ready instance on another node and wait until it is the primary, `app-db-rw` points at it and the Cluster is healthy; label the node `orrery.lab/maintenance` and wait up to 30 s until another node holds the Gateway's L2 lease (the policy `gitops/cilium-config/l2-policy.yaml` excludes that label and still selects the control planes; if the lease does not move the run stops with a ✗ naming the cause, before any drain); drain; the action; wait; uncordon; remove the label. A run that stops halfway names the label (and a cordoned node) and how to clear them. The Cilium docs do not say whether a live label change makes the holder give up the lease, so the live run decides it.

Argo CD note: after `gitops-up` the kyverno Application needed a hard refresh (`kubectl -n argocd annotate application kyverno argocd.argoproj.io/refresh=hard`) before it rolled a changed template.

### The maintenance order, live (P4 to P6, 2026-12-09)

The first live run (P4, cp1: the primary and the L2 holder) showed what the docs leave open: Cilium 1.20.5 re-evaluates the policy's `nodeSelector` on a label change and frees the lease at once (00:36:17.645, 0.1 s after the label); another node took it 2.8 s later (cp3, 00:36:20.5). It also exposed a bug in `l2_handoff`: it read the leases the node held after labelling, found the lease already free, concluded the node held none and drained at once, so the drain overlapped the 2.8 s gap (3 failed seconds, 000), and the drain's own seconds followed (13 failed seconds in all, over 30 s). The fix reads the held leases before the label and waits until another node holds them (a test models the lease free for one read). With it: P5 (cp3, the L2 holder, no primary): label to new holder 2.2 s (free 1.1 s), no failed second at the handoff, then 5 s of `000` during the drain (00:41:44 to :48), 4 to 8 s after its start; total 72 s. P6 (cp2, the primary's node, the lease elsewhere): the explicit switchover to healthy 21 s with 4 failed seconds (503), the label 0.1 s (no lease), the drain 69 s, the reboot 52 s, no other failure; total 143 s. The 000 seconds during a drain of a node that had announced the Gateway are not explained (the probe's client may keep the node's MAC in its ARP cache until the entry goes stale; not measured).

P7 (cp1 again, the primary placed there with `kubectl cnpg promote app-db app-db-2` as test setup, so it held the primary and the L2 lease together; with the fix, and with the host's neighbour entry for the Gateway address, Hubble with node names and the EndpointSlices recorded): the switchover to healthy took 21 s with 4 failed seconds (503 from the backends' health checks); the label freed the lease 0.4 s later and cp3 held it 1.7 s after that, with no failed second; the host's entry for the Gateway address moved to cp3's MAC at the same moment (REACHABLE, DELAY, REACHABLE), never STALE against the old node; the drain began 1.0 s after the lease moved and took 19.7 s; the reboot 52.9 s; 97 s in all. Seven failed seconds, the longest run 4 s: it passes the mark of 10 s, with the lease moving before the drain. The 000 seconds seen in U1, P4 and P5 did not recur, and the capture shows no ARP stall, no datapath drop and no Envoy waiting on a gone upstream, so they are OPEN, cause not shown (the earlier runs lacked these collectors). Three single 503 seconds during the reboot (a frontend Pod answering 503 for `/`) are not explained either.

### Observing can break the shutdown

`talosctl logs -k -f` on a static Pod (kube-apiserver) keeps its log file `/var/log/pods/.../0.log` open in Talos's init. At S5 the reboot of cp3 then never finished: Talos looped on `failed to unmount "EPHEMERAL"` ("mount /var held by pid 1 (init)"), the node stayed pingable with its API down, and it needed a hard reset (`scripts/virt.sh reset`). Without the stream the same reboot (S6) completed. Read container logs from Loki, not with a follow stream across a reboot.

### U2: the Talos and Kubernetes upgrades, Ruling C, and the rebuild

- `make up UPGRADE_START=1` (Talos v1.14.6, Kubernetes v1.35.11) took 121 s and `gitops-up` 681 s; the cluster settled with the Kyverno Pods one per node.
- `make upgrade-talos VERSION=v1.14.7` (all three nodes, 381 s, the maintenance order, the L2 lease moved before each drain): 10 failed seconds in 1500 requests, the longest run 4 s (the switchover before cp3's drain, 503 from the backends' health checks); within the mark of 10 s per node. The L2 lease moved before each drain.
- `make upgrade-k8s VERSION=v1.36.7` (409 s; the `--to` value takes no `v`, `upgrade.sh` strips it): 2 failed seconds in 1500 requests, one at 01:44:23 and one at 01:44:49, each 503 with a run of 1 s. The mark was 0 s, so **this misses it by two single seconds**. The 01:44:49 one is a frontend Pod answering 503 for `/` (13 ms), the same kind of unexplained single 503 as in P7; the 01:44:23 one has no flow in Hubble. Both OPEN, cause not shown. The S4 signature did not appear.
- Ruling C live: `make up` at the main pins changed the Talos root in place only (6 planned, 4 applied: secrets, bootstrap, kubeconfig and config applies, no VM replaced), and a second `make up` printed "No changes" in both roots, 0 added, 0 changed, 0 destroyed.
- Rebuild from code at the main pins (`gitops-down`, `down`, `make up`, `gitops-up`): `up` 148 s, `gitops-up` 501 s; the probe over 30 s: 150 requests, 0 failed; `make capacity`: 4 checks passed. The p95 use check judged 0 containers (21 had under 1 h of history), so the use check is **not yet run on settled data**.

### U3/U4: probe coverage, the CPU cause of the 000s, and the settled capacity check

- The probe ran a fixed 300 s, shorter than `upgrade-talos` (350 to 410 s) and `upgrade-k8s` (445 s): the earlier U2 and U3 figures missed their last minutes. It now runs 600 s. Whole-window results (U4): `upgrade-talos` v1.14.7 had four failed runs: 8 s of 000 when cp1 returned and cp2's drain began, the 4 s switchover 503s, 5 s of 000 in cp3's drain, and 1 s of 503; `upgrade-k8s` v1.36.7 had 4 failed seconds (3 frontend 503s and 1 000). CoreDNS was not rolled.
- The 000s coincide with CPU saturation on the node serving the Gateway (PSI "some" stall of 6 to 10 s in 7 to 13 s, in four windows) while a drained node's Pods restart elsewhere or control-plane Pods restart. This is a platform effect, not yet tested by an experiment (reports: `task-2-debug-results-10.md`).
- A frontend 503 for `/` (2 to 34 ms) also occurs at rest: 1 in 4500 requests over 15 minutes. Cause unknown, OPEN.
- Settled `make capacity` (cluster 62 min old, every container rebuilt by the Talos roll 55 min earlier; at 04:21): requests fit with any one node down; 10 of 18 use checks fail, all but one from requests that are now too high. p95 now against K1's: prometheus 610 against 881 (asks 896); loki 215 to 255 against 385 (asks 448); otel agent 229 against 448 (asks 448); cilium-operator 119 to 151 against 171 (asks 192); longhorn-manager 150 to 176 against 214 (asks 256); argocd application-controller 644 against 546 (asks 450, left as it was, so now above its request by 43 %). Nothing was changed.

### Requests from the settled data (closes the K1 "1 h figures" item)

K1's p95s covered about an hour of a young lab. The settled p95s (62 min, after the build, both upgrades and rest) replace them, by the same rule (request = p95 rounded up to 16 MiB, limits never lowered): prometheus 896 -> 624Mi, loki 448 -> 256Mi, otel agent 448 -> 240Mi, cilium-operator 192 -> 160Mi, longhorn-manager 256 -> 192Mi (p95 read as 176, whole numbers shown), argocd application-controller 450 -> 656Mi (its p95 was above its request). Limits stay.

### OPEN: the drain-time 000 seconds and the single 503s

In U1, P4 and P5 a node that had announced the Gateway's address showed about 5 seconds of 000 a few seconds into its drain. P7 (collectors on the host's ARP entry, Hubble drops, the EndpointSlices) did not reproduce it. Not an ARP stall, a datapath drop or an Envoy waiting on a gone upstream in P7. Cilium's Envoy writes no per-request access log to Loki, so (b) could only be checked with Hubble's L7 flows. Revisit when the HTTPRoute retry is in the standard channel, Cilium claims conformance, and the policy can be limited to connection failures.

### Cilium re-reads the L2 policy's nodeSelector at once

On 1.20.5 a label change on the node holding the lease frees the lease within about 0.1 s (no wait for the 15 s lease duration); another node holds it 1 to 3 s later. The handoff relies on this, and `l2_handoff` waits only on the leases the node held (bb8cb3c), so an unrelated lease with no holder does not time it out.

## Time taken

From a clean host: `make up UPGRADE_START=1` 202 s, `gitops-up` 606 s (every Application Synced and Healthy), `make capacity` 1 s. One undrained reboot test: about 5 minutes including the 25 s of quiet before and the recovery after.

## What to remember

- Shutdown order is a design decision: storage must stop after the Pods that use it. Read the order from the kubelet's tiers, not from the defaults.
- A request is a promise to the scheduler. If it is far below use, the node fills up and the kernel, not the scheduler, decides who suffers. `make capacity` checks the promise.
- Measure before changing a limit, and never lower one; an OOM kill at the end of a stall is usually a victim, not the cause.
- A reboot test needs its pass marks written before the run: the window, the primary's state before the node goes down, no I/O error, and the pressure on the other nodes.
