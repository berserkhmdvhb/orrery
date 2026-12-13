# 09. A storage node lost under writes, and the decision about synchronous replication

## Goal

Cut the power of the node that runs the `app-db` primary while the request probe and the database writer run, bring the node back with **empty disks**, and measure what the cluster does by itself and what a person must do. Then decide, by a rule written beforehand, whether `app-db` should replicate synchronously. Exercise 9 of step 6. The runs were done on 2026-12-10 (UTC); the numbers below are from them. The runbook is [operate.md](../docs/operations/operate.md#recover-a-lost-node-unplanned).

## Commands

Each run: `scripts/virt.sh destroy <node>` (a power cut) 60 s into a 480 s probe (through the gateway VIP, 5 requests a second) and writer (an in-cluster Pod, one `psql` insert every 200 ms, kept off the node to be cut; `make probe-run`, `make writer-run`, `make writer-check`). The node that held the primary was cut each time. Recovery was the eleven steps of [the runbook](../docs/operations/operate.md#recover-a-lost-node-unplanned): the lost node came back with both libvirt volumes replaced (a reviewed `scripts/tofu.sh machines` plan), then its Talos config applied again (a reviewed `scripts/tofu.sh talos` plan; never the bootstrap, never the secrets).

Three runs, each with a different setting, plus a rolling-restart comparison with no node lost:

- Run 1: asynchronous replication, the Barman Cloud plugin on one replica.
- Run 2: asynchronous, the plugin on two replicas (the fix for F1).
- Run 3: synchronous (`any 1`, `preferred`), two plugin replicas.

## Expected

### Rolling restarts (no node lost), probe and writer 300 s

| | restart method (async) | switchover method (sync on) |
|---|---|---|
| rolled in | 34 s | 100 s |
| probe failed seconds | 16 (45/1500, all 503) | 7 (17/1500, all 503, partial seconds) |
| writer failed seconds | 21 (100 failed attempts) | 7 (29 failed attempts) |
| acknowledged writes lost | 0 of 1403 | 0 of 1473 |

### The three lost-node runs

| | Run 1: async, plugin 1 replica | Run 2: async, plugin 2 replicas | Run 3: sync (any 1, preferred) |
|---|---|---|---|
| node cut | cp2 (primary app-db-1, gateway VIP, the only plugin Pod) | cp1 (primary app-db-2, gateway VIP, 1 of 2 plugin Pods, 2 of 3 CoreDNS) | cp1 (primary app-db-2; VIP on cp2) |
| T0 | 08:43:01 | 09:29:05 | 09:59:25 |
| VIP moved | +8 s | +6.8 s | not cut |
| Node NotReady | +66 s | +67 s | +46 s |
| new primary | about +6 min 23 s (FailingOver only at 08:49:24, after the plugin Pod's 300 s eviction) | +91 s (app-db-1) | +67 s (app-db-1) |
| probe failed seconds | 403 (1224/2400) | 100 (375/2400), one run 09:29:05 to 09:30:44 | 71 (212/2400), one run |
| writer failed seconds | 404 (2014 failed attempts) | 116; longest run 95 s; then sporadic single failures (F4) | 71, all in one run |
| acknowledged writes | 390, **0 lost** | 1909, **0 lost** | 2050, **0 lost** |
| lost instance rebuilt (cnpg destroy, then 2 streaming) | 100 s after the destroy, 587 s from T0 | 47 s after the destroy | 42 s after the destroy, 586 s from T0 |
| Talos apply, then etcd 3 voting / Node Ready / Longhorn disk schedulable / all apps green (from VM start) | +22 s / +53 s / +104 s / +104 s | +22 s / +74 s / +140 s / +140 s | +22 s / +68 s / +150 s / +150 s |
| T0 to everything healthy | 20 min 51 s | 19 min 54 s | 15 min 19 s |

Synchronous replication was live during run 3: `synchronous_standby_names = ANY 1 ("app-db-2")`, the standby `quorum`.

## What happened

Four findings, each with its fix or an open item.

- **F1 (fixed in PR #41):** the Barman Cloud plugin ran one replica, on the lost node.
  - From +70 s the CloudNativePG operator logged `Error loading plugins ... connection error`, and the Cluster phase was "Cluster cannot proceed to reconciliation due to an error while interacting with plugins". **No failover** until the taint manager evicted the plugin Pod (the default 300 s `unreachable` toleration) and a new one started.
  - Fix: two replicas, a hard hostname spread, a PodDisruptionBudget with minAvailable 1. Live check: 2/2 on different nodes; deleting the leader archived WAL 3 s after a switch, failed_count 0, no operator plugin errors. Run 2 proves it: failover at +91 s with one plugin Pod lost. Troubleshooting: [the plugin entry](../docs/operations/troubleshooting.md#the-cluster-says-it-cannot-proceed-to-reconciliation-due-to-an-error-while-interacting-with-plugins).
- **F2 (fixed by the order of the runbook):** Longhorn refuses to delete its node object for a lost machine.
  - While `allowScheduling` is true, even with 0 replicas (run 1: "1 replica, 3 engine running on it", KubernetesNodeGone).
  - While failed replicas are still on the node (run 2; deleting those replicas lets the 2-replica volumes rebuild healthy in under 30 s).
  - While the Kubernetes Node object still exists (run 3: refused for 90 s, gone once the Node was deleted).
  - The order that works: delete the Node, delete the node's failed Longhorn replicas, set `allowScheduling=false`, delete the Longhorn node. [Troubleshooting](../docs/operations/troubleshooting.md#longhorn-refuses-to-delete-the-node-of-a-lost-machine).
- **F3 (fixed by the out-of-service taint, a human step):** Pods with Longhorn volumes stay in ContainerCreating.
  - Without the taint (run 1), Prometheus, Loki and Tempo stayed "waiting for detach": the VolumeAttachments to the deleted node kept attached=true until the attach-detach controller force-detached after 6 min (08:51:56 to 08:58:00). Monitoring was down about 15 min from T0.
  - With `node.kubernetes.io/out-of-service=nodeshutdown:NoExecute` (non-graceful node shutdown; runs 2 and 3) the VolumeAttachments were gone and no non-DaemonSet Pod was left on the node within 10 s (run 3). DaemonSet Pods tolerate the taint and stay until the Node is deleted.
  - Longhorn's `node-down-pod-deletion-policy` stays `do-nothing`: force-deleting Pods on a node that is only partitioned could put two writers on one volume. The human confirms the machine is off, then taints. [Troubleshooting](../docs/operations/troubleshooting.md#pods-with-longhorn-volumes-stay-containercreating-after-a-node-is-lost-waiting-for-detach).
- **F4 (rebalance by hand; OPEN: automatic):** CoreDNS skew after a rejoin.
  - CoreDNS (3 replicas, hard hostname spread, maxSkew 1, matchLabelKeys pod-template-hash) does not rebalance when a node rejoins. In run 1 the Node cp2 was deleted, so the spread allowed 2 + 1 on cp1 and cp3, and they stayed there.
  - Run 2 cut cp1 and so 2 of 3 CoreDNS. `kube_pod_status_ready`: both went not-ready at 09:31:00, and one CoreDNS served alone until a replacement was Ready at 09:36:30. The writer's sporadic single failures (about 1 %, 4 of 5 attempts succeeding in a second, every 10 to 40 s) fell in exactly 09:31:10 to the end of the run. The probe had none (the app keeps pooled connections and resolves rarely). Run 3 had no CoreDNS on the cut node and no late failures.
  - **The exact DNS failure mode is not proven**: the CoreDNS rcode and CPU-throttling series were empty for the window. It is a correlation over two runs.
  - After the out-of-service taint a replacement stayed Pending, because the tainted Node still counts as a spread domain (`nodeTaintsPolicy` defaults to Ignore) until the Node is deleted.
  - Fix: step 11 of the runbook. OPEN: `nodeTaintsPolicy: Honor` on the hard spreads, and a descheduler (RemovePodsViolatingTopologySpreadConstraint). [Troubleshooting](../docs/operations/troubleshooting.md#sporadic-failed-connections-or-dns-timeouts-after-a-node-loss) and [the Pending entry](../docs/operations/troubleshooting.md#a-replacement-pod-stays-pending-after-the-out-of-service-taint-topology-spread).

### Decision 5: synchronous replication

The rule, agreed beforehand: keep synchronous replication only if async lost acknowledged writes, sync lost none, and the window did not grow.

- Async lost 0 acknowledged writes (runs 1 and 2), so **synchronous replication is reverted** and `app-db` stays asynchronous.
- Sync had no measured cost: its window was 71 s against 100 s, a difference that is NotReady-detection variance (+46 s against +67 s), not replication.
- **The limit:** at about 5 writes a second on a two-instance cluster, the async standby's lag at the cut was too small to show a loss. A heavier write load could lose a write; the decision applies to this load.
- **`primaryUpdateMethod: switchover` stays:** a rolling restart's errors fell from 16 to 7 probe seconds, and from 21 to 7 writer seconds.

### Rebalance, tested after run 3 (step 11)

After the rejoin: coredns 2 on cp2, 1 on cp3, 0 on cp1, and kyverno-admission-controller the same. The two-replica spread Deployments (the app's backend and frontend, the cnpg operator, the plugin) were 1 + 1, within maxSkew, and need nothing. Deleting one Pod on the overloaded node: coredns 1/1/1 Ready in 7 s; kyverno-admission-controller 1/1/1 in 36 s. The Argo CD apps kyverno and root were Progressing briefly; all green within a minute.

## Time taken

Recovery from the cut, run 3 (the runbook as written): T0 to everything healthy 15 min 19 s. From the VM start: etcd 3 voting members +22 s, Node Ready +68 s, Longhorn disk schedulable +150 s, every Application Synced and Healthy +150 s. Run 1 took 20 min 51 s, with F1 to F3 open; run 2 took 19 min 54 s, with F1 fixed and the taint used, but before the final order of the Longhorn steps (F2) was known. The application was down 403 s, 100 s and 71 s.

## What to remember

- A lost node needs a person, in a fixed order: confirm it is off, remove the etcd member, taint out-of-service, destroy the lost database instance, delete the Node, clean Longhorn, then the two reviewed plans. The runbook has every command.
- A plugin the Cluster uses is part of its failover path: one replica on the primary's node turned a 91 s failover into a 6 min one.
- Taint out-of-service only for a machine that is really off. For a partition it risks two writers on one volume.
- Asynchronous replication lost nothing at 5 writes a second; that is the limit of the evidence, not a proof for heavier loads.
- Nothing rebalances the spread Deployments when a node rejoins. Look at the Pods per node after every rejoin.
