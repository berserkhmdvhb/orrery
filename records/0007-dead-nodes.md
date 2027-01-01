# 07. Nodes lost without warning

## Goal

Power a control-plane node off without warning (`virsh destroy`, like a power cut) while the app is serving and a Pod writes to the database, and measure what the cluster does by itself: when the node is marked NotReady, when the database gets a new primary, when `kubectl` through the VIP answers again, how many requests fail, and whether any acknowledged write is lost. Then find out why each delay is as long as it is, and fix what a setting can fix.

Pass marks (from the plan, the numbers are seconds from T0, the moment of the power-off):

- **Drill A, the node that holds the database primary (not the VIP):** recovery with no hand step within 90 s (a new primary, writes accepted, probe and writer answering). Then start the node and record when the instance is a replica again.
- **Drill B, the node that holds the VIP (not the primary):** `kubectl` through the VIP answers within 60 s, the probe shows 0 failed seconds, and etcd keeps quorum.
- **Every drill:** no acknowledged write is lost.

Two of the marks were not met, and this record says why (see "What stays unmet").

## Commands

Everything here is read from the repository root. The step-by-step runbooks are in [operate](../docs/operations/operate.md#run-a-dead-node-drill) (the drill), [operate](../docs/operations/operate.md#the-vip-does-not-answer-after-a-node-loss) (the VIP) and [troubleshooting](../docs/operations/troubleshooting.md#after-a-control-plane-node-dies-the-api-through-the-vip-is-down-for-about-a-minute).

The tools the drills used:

- **The writer** (`make writer-run DURATION_SECONDS=1200 AVOID_NODES=<target>`, `make writer-check ACKS_FILE=<.acks>`): a Pod in `app` that starts one insert into the table `writer_drill` every 200 ms and writes each acknowledged number to a file. It prints one line per second (`✓ HH:MM:SS 5/5`, or `✗` with fewer than 5 acknowledged), and a result line. `writer-verify` reads the table on the current primary and counts the acknowledged numbers it lacks. `AVOID` keeps the writer off the node about to be killed.
- **The probe** (`make probe-run DURATION_SECONDS=1200`): five requests a second through the Gateway, alternating `/api/v1/health` (the backend, which reports 503 when it has no database) and `/` (the frontend), one line per second, 1 s per request.
- **The timeline:** a throwaway loop, every 1 to 2 s, of read-only `kubectl` calls with a UTC stamp: each node's Ready state and taints, the Pod count in `app`, and the database Cluster's `currentPrimary` and `readyInstances`. It gives the times of NotReady, of the Pods marked not Ready and of the failover.
- **The API watcher:** a loop, every second, of `kubectl get --raw /readyz` through the VIP with a 2 s timeout. Its first and last failed samples are the VIP's outage.
- **The sampler through a survivor's own API server:** the same reads as the timeline, plus the leader election Leases, every node's heartbeat Lease (`renewTime`) and the EndpointSlices of the app and of `kube-dns`, every 1.5 to 2 s, through a copy of the kubeconfig whose server is a surviving node's IP, so it keeps working while the VIP moves. The copy lives in `$XDG_RUNTIME_DIR` with mode 600 and is deleted after the drill. The runbook has the commands.

A drill, in short (the full commands and the expected output are in the runbook):

```
make probe-run DURATION_SECONDS=1200 > ~/.local/state/orrery/drills/probe.txt &
make writer-run DURATION_SECONDS=1200 AVOID_NODES=orrery-cp3 > ~/.local/state/orrery/drills/writer.txt &
scripts/virt.sh destroy orrery-cp3
scripts/virt.sh start orrery-cp3
make writer-check ACKS_FILE=<the .acks file the writer printed>
```

## Expected

For each drill the times are UTC on 2026-12-10 and seconds after T0. The probe and the writer print the laptop's local time (CET, UTC+1); the tables are converted.

### Drill A: the primary's node, orrery-cp2 (first run)

Why this target: the database primary was on cp2, the VIP on cp1. The writer ran on cp1.

| Mark | UTC | T0+ |
|---|---|---|
| T0 `virt.sh destroy orrery-cp2` | 00:27:55 | 0 |
| app Pods lost the Ready condition | 00:28:26 | 31 s |
| node NotReady, `unreachable` taints | 00:28:45 | 50 s |
| CloudNativePG `FailingOver` | 00:28:47 | 52 s |
| new `currentPrimary` app-db-2 | 00:29:07 | 72 s |
| writer last failed second | 00:29:10 | 75 s |
| probe last failed second | 00:29:13 | 78 s |
| the 300 s toleration expires, replacements of the stateless Pods | 00:33:48 | 5 min 53 s |
| T2 `virt.sh start orrery-cp2` | 00:36:39 | |
| node Ready | 00:36:56 | T2+17 s |
| app-db-1 back as a replica, `readyInstances` 2 | 00:38:34 | T2+1 min 55 s |

- **Recovery within 90 s, no hand step: met** (writer 75 s, probe 78 s, primary 72 s). Everything came back after the start with no hand step: met.
- Probe: 6000 requests, 288 failed (curl 28 timeouts x243, 503 x45), 81 failed seconds, none outside 00:27:54 to 00:29:13. Writer: 5624 acknowledged, 379 failed, 0 lost.
- Longhorn did not move the two volumes attached to cp2: they sat attached/unknown for 5 min, then detached/faulted, until cp2 returned. app-db-1 and Prometheus's Pod stayed Terminating on the dead node, with no replacement, so the database ran on one instance for about 8 min (`node-down-pod-deletion-policy` is `do-nothing`; CloudNativePG's Pods are owned by the Cluster, so the policy would not cover them anyway).

### B0: one measured switchover

Drill B needed the primary off the VIP's node, so the replica was promoted first, with the probe and the writer running: `kubectl cnpg promote app-db app-db-1 -n app`, 00:49:33 (the plugin ignores `--kubeconfig`, so `KUBECONFIG` must be exported: [troubleshooting](../docs/operations/troubleshooting.md#kubectl-cnpg-psql-reaches-the-wrong-cluster-it-ignores---kubeconfig)).

- The new primary at 4 s, `readyInstances` 2 and the Cluster healthy at 15 s.
- Probe: 5 failed seconds, all 503. Writer: 24 failed writes in 5 s, 2076 acknowledged, 0 lost.
- A controlled switchover costs 5 s of 503 and no lost write, against 32 s for an in-place primary restart (record [06](0006-certificates.md)).

### Drill B: the VIP's node, orrery-cp1 (first run)

Why this target: cp1 held the VIP, the primary was on cp2. The writer ran on cp2.

| Mark | UTC | T0+ |
|---|---|---|
| T0 `virt.sh destroy orrery-cp1` | 00:56:43 | 0 |
| L2 lease moved to cp3 (read later; the holder before was inferred) | 00:57:02 | 19 s |
| API through the VIP: first failed / last failed sample | 00:56:45 / 00:57:34 | 2 / 51 s |
| API answers again, VIP on cp3 | 00:57:36 | 53 s |
| new controller-manager leader (cp3) | 00:57:36 | 53 s |
| node NotReady, endpoints removed | 00:58:27 | 104 s |
| probe last continuous failed second | 00:58:28 | 105 s |
| T2 `virt.sh start orrery-cp1` | 01:02:05 | |
| node Ready | 01:02:23 | T2+18 s |

- **API through the VIP within 60 s: met** (53 s). **etcd keeps quorum: met** (2 of 3, leader cp3 throughout).
- **Probe 0 failed seconds: not met.** 105 failed seconds, 308 of 6000 requests (curl 28 x279, 503 x29), in two runs of 65 s and 40 s. The first 18 s were total failures (5 of 5), then about half the requests failed until NotReady.
- Writer: 5735 acknowledged, 267 failed (the longest run 34 s), 0 lost. The database primary was on cp2 and healthy; the writer failed because it resolves `app-db-rw` through CoreDNS, and one of the two CoreDNS Pods was on cp1.

### B2: drill B again, after the first three fixes (orrery-cp3)

The fixes live: the HTTP/2 environment on the controller-manager, the scheduler and Cilium; the L2 lease 5 s / 3 s / 1 s. Why this target: the primary was on cp2, so the target was cp1 or cp3; cp3 held the controller-manager leader and the VIP, which exercises the first fix. cp1 held the L2 lease, so the L2 fix was not exercised (cp1 kept it).

| Mark | UTC | T0+ |
|---|---|---|
| T0 `virt.sh destroy orrery-cp3` | 02:04:11.96 | 0 |
| new controller-manager leader (cp2) | 02:04:29.2 | 17.3 s |
| API through the VIP: first ok sample / VIP on cp2 | 02:05:14 / 02:05:14.4 | 62 / 62.4 s |
| node NotReady | 02:05:20 | 68 s (takeover + 50.8 s) |
| probe last failed second | 02:05:21 | 69 s |
| T2 start | 02:09:26.5 | |
| node Ready | 02:09:43 | T2+17 s |

- Takeover at or before T0+20 s: **met** (17.3 s, it was 53 s). NotReady at or before takeover + 50 s: missed by about 1 s (the taint time has 1 s resolution).
- **API through the VIP within 60 s: not met** (62 s). **Probe 0 failed seconds: not met**: 71 failed seconds, all partial (1 to 4 of 5 failed), none total, ending at NotReady. **etcd quorum: met.**
- Probe: 6000 requests, 175 failed. Writer: 5812 acknowledged, 191 failed, longest run 21 s, 0 lost.
- The survivors' heartbeats (`kube-node-lease` `renewTime`) had a largest gap of 10.4 s. That one sample is what the 30 s grace period was built on (see "The 30 s grace").

### A2: drill A again, after all the fixes (orrery-cp2)

The target rule (the primary's node) gave cp2 again, and cp2 also held the controller-manager leader, the scheduler leader and the VIP. The L2 lease was on cp1. The grace period was 30 s at this time.

| Mark | UTC | T0+ |
|---|---|---|
| T0 `virt.sh destroy orrery-cp2` | 03:48:38.7 | 0 |
| new controller-manager leader (cp1) | 03:48:53.3 | 14.6 s |
| new scheduler leader (cp1) | 03:48:58.8 | 20.1 s |
| node NotReady | 03:49:24 | 45.3 s (takeover + 30.7 s) |
| CloudNativePG `FailingOver` | 03:49:26 | 47.3 s |
| new `currentPrimary` app-db-2 | 03:49:44.1 | 65.4 s (NotReady + 20.1 s) |
| probe last failed second | 03:49:48 | 69.3 s |
| T2 start / node Ready | 03:53:39.0 / 03:53:57.5 | T2+18.5 s |
| `readyInstances` 2 | 03:55:13 | T2+94 s |

- **Recovery within 90 s: met** (70 s). Expected clean at about T0+60 s: missed by about 10 s.
- Probe: 211 of 6000 failed, 71 failed seconds, all partial (3 of 5 every second), because the backend answered 503 until the database had a primary. Writer: 5641 acknowledged, 0 lost.
- The survivors' heartbeats: the largest gap was **37.5 s on cp1** (03:48:37.0 to 03:49:14.5), above the 30 s grace. cp1 stayed Ready only because the new controller-manager leader started its clocks at 14.6 s. The sampler crashed at 03:49:27 and was restarted at 03:51:13 (my script's bug), so samples are missing from that window.

### B3: drill B again, the L2 lease's node (orrery-cp1)

The primary was on cp1, which also held the L2 lease, so one switchover (as B0) moved it to cp2 first (04:08:44.7, new primary in 3 s). Then cp1 held the L2 lease, the controller-manager leader, the scheduler leader, the VIP and the etcd leader.

| Mark | UTC | T0+ |
|---|---|---|
| T0 `virt.sh destroy orrery-cp1` | 04:10:21.5 | 0 |
| etcd: new leader cp2 | 04:10:22.6 | 1.1 s |
| API through the VIP: first failed / last failed / first ok | 04:10:23 / 04:11:22 / 04:11:23 | 2 / 60.5 / 61.5 s |
| **L2 lease moved to cp2** | 04:10:38.5 | **17.0 s** |
| new controller-manager leader (cp2) | 04:10:38.7 | 17.2 s |
| new scheduler leader (cp3) | 04:10:41.8 | 20.3 s |
| node NotReady | 04:11:10 | 48.5 s (takeover + 31.3 s) |
| VIP on cp3 | 04:11:23.9 | 62.4 s |
| T2 start / node Ready | 04:15:21.8 / 04:15:40.0 | T2+18 s |
| `readyInstances` 2 | 04:17:39 | T2+2 min 17 s |

- **API through the VIP within 60 s: not met** (62.4 s). **Probe 0 failed seconds: not met**: 50 failed seconds, 17 total (T0 to T0+16, ending at the L2 move) and 33 partial (ending at NotReady). **etcd quorum: met** (a new leader in 1.1 s).
- L2 lease expected to move by T0+7 s: **not met** (17.0 s). The first total-failure window is the 17 s of the L2 move, not the 7 s the 5 s lease promised.
- Probe: 167 of 6000 failed. Writer: 5901 acknowledged, 0 lost.
- The survivors' heartbeats: largest gap **40.7 s on both cp2 and cp3**. They stayed Ready because the new leader had taken over at 17.2 s and the renewals came back by T0+39 s, 8 s before its own grace would have ended.

### The comparison

| | A (cp2) | A2 | B (cp1) | B2 (cp3) | B3 (cp1) |
|---|---|---|---|---|---|
| Time to NotReady | 50 s | 45.3 s | 104 s | 68 s | 48.5 s |
| NotReady after the leader's takeover | n/a (the leader survived) | +30.7 s | not measured | +50.8 s | +31.3 s |
| Controller-manager takeover | none | 14.6 s | not measured (about 53 s) | 17.3 s | 17.2 s |
| L2 move | none | none (cp1 kept it) | not measured (about 19 s) | none (cp1 kept it) | 17.0 s |
| API through the VIP | not affected | about 49 s | 53 s | 62.4 s | 62.4 s |
| Probe failed seconds (total / partial) | 81 (not split) | 71 (0 / 71) | 105 (not split) | 71 (0 / 71) | 50 (17 / 33) |
| Writer failed seconds | longest run 76 s | 70 in a row, then 10 single | longest run 34 s, 267 writes | 84, all partial | 61, no total run, then 13 single |
| Acknowledged writes lost | 0 | 0 | 0 | 0 | 0 |

Acknowledged writes, verified against the table after each drill (`writer-verify`): A 5624, B0 2076, B 5735, B2 5812, A2 5641, B3 5901. **None missing in any drill.**

## What happened

Lab: three control planes (Talos v1.14.7, Kubernetes v1.36.7), the app with two backends and two frontends, CloudNativePG `app-db` with two instances, Cilium L2 announcements for the Gateway, 18 Applications. Every drill began with 3 nodes Ready, every Application Synced and Healthy, three etcd members and 60 s of all-green probe and writer lines.

### The mechanisms, in the order they were found

1. **The controller-manager took 53 s to take over (drill B).** etcd was not the cause: it kept quorum and its leader. The old leader's 15 s lease ran out at about T0+15 s, but the new leader's reads of the lease went through KubePrism (`127.0.0.1:7445`, Talos's local API load balancer) and timed out from T0+5 s until 00:57:36. A client-go client checks an idle HTTP/2 connection with a ping: the read-idle time is 30 s and the ping timeout 15 s, so a connection to a dead API server is kept for about 45 s. That, plus a retry, is the 53 s. The two environment variables `HTTP2_READ_IDLE_TIMEOUT_SECONDS` and `HTTP2_PING_TIMEOUT_SECONDS` (read in `SetTransportDefaults`) shorten it.
2. **NotReady = takeover + grace period.** The node lifecycle controller of a newly elected leader logs `Missing timestamp for Node. Assuming now as a timestamp`, so every node's grace clock restarts at the takeover. In B the node was NotReady at 00:58:27, which is 00:57:37 + 50 s. In A the leader survived, so the 50 s ran from the node's last heartbeat (T0+50 s). Everything the drills measured that depends on NotReady (endpoints removed, Pods marked not Ready, CloudNativePG's failover, the end of the probe's partial failures) waits for it.
3. **The Gateway's L2 lease.** The Gateway's address is announced by one node at a time with a Cilium L2 lease. When that node dies, requests to the address fail completely until another node takes the lease: 19 s with the first values (lease 15 s, renew deadline 10 s, retry 2 s).
4. **Dead endpoints until NotReady.** After the L2 move the address is served by a live node's Envoy, but the Services still list the dead node's Pods, and CoreDNS's Pod on it, as endpoints until the node is NotReady. About half of all requests (and DNS lookups, so the writer too) went to a dead address and timed out. The failures ended 1 to 2 s after NotReady in every drill.
5. **The VIP's etcd session TTL.** The Talos VIP is held by an etcd lease. In Talos v1.14.7 the session is made with `concurrency.NewSession` and no TTL, so etcd's default 60 s applies (the code's own comment says "until the lease expires (60s)"). No machine config field changes it. The Talos documentation says a failover after a crash "typically takes up to a minute". Measured: 53 s, 62.4 s, 62.4 s.
6. **KubePrism keeps dead connections.** KubePrism stops sending new connections to an upstream whose health check fails (checks every 20 s, 15 s timeout), but it does not close the connections it already proxied. Its upstream sockets use a TCP keepalive of 30 s and a TCP user timeout of 30 s. The control-plane kubelets reach the API through KubePrism, so the survivors' heartbeats stalled for 37 to 41 s (A2, B3) instead of the usual 10 s. (Talos's source says the controller-manager uses the local API port; the drill logs showed `127.0.0.1:7445`, and the logs are what this record follows.) Talos 1.15 lists faster KubePrism recovery and a readiness check; it was not tried.
7. **Fail-closed webhooks with an endpoint on the dead node stall creates for 10 s.** Until the node is NotReady, the Service `kyverno-svc` (and Longhorn's `longhorn-admission-webhook`) still lists the dead node's Pod. A webhook call that picks it waits for its 10 s timeout, and a webhook whose failurePolicy is Fail then refuses the request. A2, kube-apiserver on cp1, 03:49:27: `Failed calling webhook, failing closed ivpol.mutate.kyverno.svc-fail: failed calling webhook "ivpol.mutate.kyverno.svc-fail": failed to call webhook: Post "https://kyverno-svc.kyverno.svc:443/ivpol/mutate/app-images?timeout=10s": context deadline exceeded`. B3, kube-apiserver on cp3, 04:10:53 (twice): `Failed calling webhook, failing closed validator.longhorn.io: failed calling webhook "validator.longhorn.io": failed to call webhook: Post "https://longhorn-admission-webhook.longhorn-system.svc:9502/v1/webhook/validation?timeout=10s": context deadline exceeded`. Kyverno's image policy only matches namespace `app`, so other namespaces were not slowed; Longhorn's validator sees Longhorn objects. The cost ends at NotReady. Shortening it with Kyverno's `--webhookTimeout` was rejected: the flag is global, so it would also cut the image-verification calls, which fail closed and do registry lookups.
   - **Kyverno's `monitor-webhooks` is not part of this.** It was suspected of delaying every Lease update (node heartbeats, Cilium's L2 leases, leader elections). It does not: the webhook (`kyverno-verify-mutating-webhook-cfg`, built by Kyverno itself, failurePolicy Ignore, 10 s) has a hard-coded objectSelector `app.kubernetes.io/name=kyverno`, and one Lease in the cluster carries it, `kyverno/kyverno-health`. No `matchConditions` or `config.webhooks` value reaches it (Kyverno v1.20.0, chart 3.10.0). Decision: no change. While a Kyverno Pod sits on a dead node it fails open once: B3, kube-apiserver on cp3, 04:10:33.465: `Failed calling webhook, failing open monitor-webhooks.kyverno.svc: ... Post "https://kyverno-svc.kyverno.svc:443/verifymutate?timeout=10s": context deadline exceeded`; Prometheus shows one call over 10 s (sum of durations 10.98 s over 47 calls) and `apiserver_admission_webhook_fail_open_count` 1 on that apiserver. B2 shows none (50 of 51 calls within 5 ms); A2's series was lost with the dying apiserver. It is harmless.

### The fixes, each with its evidence and effect

1. **HTTP/2 environment on the controller-manager and the scheduler** (`talos/patches/controlplane.yaml`: read idle 10 s, ping timeout 5 s, so 15 s instead of 45 s). Evidence: mechanism 1. Effect: the takeover went from 53 s to 17.3 s (B2), 14.6 s (A2) and 17.2 s (B3).
2. **The L2 lease 5 s / 3 s / 1 s** (`addons/cilium/values.yaml`; before 15 s / 10 s / 2 s). Evidence: B's 18 s of total failure. Effect: not shown. B3 is the only drill that moved the L2 lease after it, and it took 17.0 s, not about 5 s (see the open questions).
3. **The same HTTP/2 environment on the Cilium agent and operator** (`extraEnv`), the same exposure through KubePrism. Effect: not isolated; it is part of what B3 measured.
4. **CoreDNS from GitOps, three replicas, one per node** (`gitops/coredns/`: a hard spread on `kubernetes.io/hostname` with `matchLabelKeys: [pod-template-hash]`, a PodDisruptionBudget with `maxUnavailable: 1`). Evidence: in B one of two CoreDNS Pods was on the dead node and the writer's failures matched the probe's window; the Deployment was Talos's, with no placement setting. Effect: a node loss now leaves two of three CoreDNS Pods; the handover itself had 0 failed seconds on the probe and the writer and never fewer than 2 ready `kube-dns` endpoints. A dead node's DNS Pod still answers nothing until NotReady, so some lookups are still lost for that time, fewer than with two Pods.
5. **Talos stops rendering CoreDNS** (`KubeCoreDNSConfig` `enabled: false`). Talos's `upgrade-k8s` deletes every object of its inventory (ConfigMap `kube-system/talos-bootstrap-manifests-inventory`) that it no longer renders, so a plain run would have deleted all six CoreDNS objects; the one-time removal of the six inventory keys is in [operate](../docs/operations/operate.md#one-time-coredns-moved-to-argo-cd-done-on-2026-12-10). Also, `make gitops-up` now applies `gitops/coredns/` itself when the Deployment is missing, because a fresh cluster with no CoreDNS would have no DNS for Argo CD to reach the repository (a rebuild deadlock found in review).
6. **Not a fix, but a handover:** the Argo CD root Application tracked a merged feature branch, not `main`. `make gitops-up REVISION=main` re-pointed it.

### The 30 s grace period: tried, reverted

After B2, every drill's failures ended at NotReady, so `node-monitor-grace-period` was set to 30 s (from 50 s). Why: B2's survivors' heartbeat gap was at most 10.4 s, so a 30 s grace looked safe. The cluster ran with it from 02:35 UTC. A2 and B3 then showed survivors' heartbeat gaps of 37.5 s and 40.7 s, above the 30 s. Those nodes stayed Ready only because the leader had also died, which restarted the clocks. With a leader that survives a stall of that size, the same grace would have marked healthy nodes NotReady, and CloudNativePG and the endpoints would have reacted to it. The flag was removed again (default 50 s, comment in `talos/patches/controlplane.yaml`), applied at 04:36 UTC; the 60 s writer after it had 303 of 303 acknowledged.

The lesson: **one sample is not a bound.** B2's 10.4 s was a lucky sample of a distribution whose tail is set by KubePrism's 30 s timeouts. The grace period has to stay above the survivors' stall (about 41 s), and 50 s only just does.

### The accepted trade-off: the L2 lease and `upgrade-k8s`

A 5 s lease with a 3 s renew deadline can drop during an `upgrade-k8s`, because the API restarts for about 8 s. Then the Gateway's address changes node for about 5 s. The lease was kept at 5 s / 3 s / 1 s on purpose: faster L2 failover against a possible blip during an upgrade. The one measurement so far (a same-version `upgrade-k8s`, 36 s, with the probe running) showed 1 failed second, during the Cilium rollout, not during the API restart. **Re-measure it at the next Kubernetes upgrade**, and revert to 15 s / 10 s / 2 s or a middle value if the probe shows a gap.

### What stays unmet, and why

- **The API through the VIP within 60 s.** It took 53 s, 62.4 s and 62.4 s. The Talos VIP's etcd session TTL is 60 s by design and cannot be changed. In-cluster clients use KubePrism, not the VIP, so only an administrator waits. The way round it is to use a survivor's own IP while the VIP moves (the runbook). A fair mark is "the VIP within about 65 s (the 60 s TTL plus a retry), and a survivor's IP at once".
- **The probe at 0 failed seconds.** The Gateway's address is announced by one node (the L2 lease), and every Service lists the dead node's Pods until NotReady. Until the lease moves, requests fail completely; until NotReady, about half of them do. With a 50 s grace period, the best case is a few tens of failed seconds (A2 and B2: 71; B3: 50). Further ways to shorten it (not done): the kubelet's HTTP/2 environment through Talos's machine environment; Talos 1.15's KubePrism fixes; retries for dead backends in the Gateway or the template's HTTPRoute.

### Open questions

- **Isolated single writer failures after recovery:** B2 19, A2 10, B3 13, each one failed write in a second, from T0+64 to T0+308. They are not explained. The 300 s toleration expiring at about T0+300 is a guess that fits only some of them.
- **B3's L2 move at 17.0 s against a 5 s lease.** The controller-manager (17.2 s) and the scheduler (20.3 s) moved in the same 17 to 20 s, while etcd had re-elected in 1.1 s. The 15 s HTTP/2 detection (10 s + 5 s) on the Cilium agent's connection fits, but it was not isolated.

## Time taken

All on 2026-12-10, UTC.

| Drill | Power-off | Node back (T2+) | All green again |
|---|---|---|---|
| A | 00:27:55 | Ready at T2+17 s | about 00:40 |
| B0 | 00:49:33 | n/a (a switchover) | 00:49:48 |
| B | 00:56:43 | Ready at T2+18 s | 01:08 |
| B2 | 02:04:12 | Ready at T2+17 s | 02:13:30 |
| A2 | 03:48:39 | Ready at T2+18.5 s | 03:55:26 |
| B3 | 04:10:21 | Ready at T2+18 s | 04:18:03 |

"All green" is nodes Ready, every Longhorn volume attached and healthy, every Application Synced and Healthy, three etcd members and no learner. A node was off for about 5 min in each drill (A: 8 min 44 s), the probe and the writer ran 1200 s.

## What to remember

- A dead node is noticed in steps: the API's clients drop the dead connection (15 s with the HTTP/2 environment, 45 s without), a new controller-manager leader takes over, then NotReady comes one grace period later. Nothing downstream of NotReady (endpoints, Pods, database failover) can be faster than that sum.
- A new controller-manager leader restarts every node's grace clock. Do not lower `node-monitor-grace-period` below the survivors' longest heartbeat stall, about 41 s through KubePrism.
- One sample is not a bound. Take the distribution (here, every renewal of every survivor over the whole drill) before changing a timeout that protects healthy nodes.
- The Talos VIP needs up to about 60 s after a crash. During that time use a surviving node's own IP for `kubectl` and `talosctl`.
- The database lost no acknowledged write in any drill, even with the primary's node gone. What users see (503, timeouts) is the cost, and it ends at NotReady plus the failover.
