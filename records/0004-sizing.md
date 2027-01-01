# 04. Sizing the nodes and every request from measurement

## Goal

Size the three nodes from the laptop's measured memory budget, and give every long-running container a request taken from its measured use. With any one node down, all the requests must still fit on the other two. Both upgrades must still meet their marks at the chosen size: Talos at most 10 seconds of failed requests per node (the database switchover), Kubernetes none. The work ran in phases, each one a measurement, a ruling and a fix, and this record keeps that order.

## Commands

From the repository root. The exercise uses the upgrade start (Talos v1.14.6, Kubernetes v1.35.11) as in record 03.

```
export PATH="${PWD}/.tools/bin:${PATH}"
make host-watch OUTPUT_FILE=/path/to/watch.tsv                          # sample the laptop every 5 s; stop with Ctrl-C
make host-report WATCH_FILE=/path/to/watch.tsv                        # the budget for the VMs, and the host checks
ORRERY_YES=1 bash -c "yes yes | make up UPGRADE_START=1"       # nodes of memory_mib from nodes.json
make gitops-up REVISION=feat/sizing && make ca-export
scripts/probe.sh run 2400 &                                     # the app's view, in a second terminal
make talos-upgrade TO_VERSION=v1.14.7
make k8s-upgrade TO_VERSION=v1.36.7
make capacity-check                                                   # fit with one node down, and requests against the 24 h p95
```

The node size is `memory_mib` in `nodes.json` (11264 at the end). `make host-report` prints the budget as RAM minus the host's own peak, minus the scratch peak, minus a margin (7 GiB here), shared over three nodes. The runbooks: [operate](../docs/operations/operate.md) (the host's budget, capacity, the request formula) and [troubleshooting](../docs/operations/troubleshooting.md) (the control-plane VIP).

## Expected

- `make host-report`: both host checks pass (swap-in near zero, memory pressure low), and the peak VM memory fits the budget.
- `make capacity-check`: `✓ all requests fit with orrery-cpN down` three times, and no container whose 24 h memory p95 is above its request.
- `upgrade-talos`: at most 10 failed seconds per node, all at the database switchover, none with curl code 000.
- `upgrade-k8s`: 0 failed seconds. No agent's "Fallback node addresses updated" line names the VIP.

## What happened

**The host budget.** The laptop has 61 GiB of RAM. A measured run (build, both upgrades, one idle hour; 1147 samples) gave a budget of 37.3 GiB: 60.9 minus 11.6 (the host's peak) minus 5.1 (scratch) minus 7 (margin). The first version of the report counted the tmpfs scratch twice, inside the host's use and again as a reserve. It now counts the scratch once. The budget changes from day to day, so the ceiling uses the worst of two measurements: 60.9 - 12.3 - 8.0 - 7 = 33.6 GiB. That is 11.2 GiB of VM memory per node, so at most 11 GiB nodes. 10 GiB nodes were the starting size.

**Phase B: the first measured run.** The Cilium agent's working set was 1.55 to 1.73 GiB, of which about 1370 MiB was kernel memory for BPF maps. The cause was Cilium's map sizing (`bpf.mapDynamicSizeRatio 0.08` with distributed LRU on): the maps are sized as a ratio of node RAM, so they grow with the node. Nine of 18 containers had a p95 above their request. `upgrade-k8s` failed 1 second (curl code 000).

**Phase C2: Cilium's default map sizing.** With the ratio back at 0.0025 and distributed LRU off, the agent's working set was 252 to 464 MiB (p95 492 MiB) and its kernel memory about 100 MiB. The peak map fill was 7.4 % (`ct4_global`), and a map-pressure alert now exists. The agent's request became 544Mi (1.1 times 492, rounded up to 16 MiB): a re-baseline, not a lowering, because the old 1664Mi had measured the fixed allocation that the change removed. Talos passed (4 s each on two nodes, all 503s at the database switchover, no 000). `upgrade-k8s` still failed 1 second. Cilium's L2 announcement lease renew deadline (10 s instead of 5 s) removed the lease gap but not that second.

**Phases C3a and C3b: raises, one verdict per container, the VIP.**

- The formula: a memory request is 1.1 times the highest replica's 24 h p95 (working set), rounded up to 16 MiB. Every long-running container also got a CPU request. `make capacity-check` now fails a container whose p95 is above its request at any size (the old 100 MiB floor hid three of them) and warns when a request is above 1.5 times the use.
- The check takes the highest series per container, so a restarted container is judged once. First suspected as double counting, this was withdrawn: the old series were real use (kube-controller-manager at 122 and 173 MiB on the old version). Its request went to 192Mi, kube-scheduler's to 96Mi.
- The upgrade output now carries a UTC time on every line.
- **The failed second.** Talos releases the control-plane VIP whenever the holder's kube-apiserver Pod is destroyed, so the kubelet step moves it once per node. Cilium gives the VIP an address row, and picks its "fallback" node address as the lowest address on the device. Our VIP sat just below the node IPs, so on the holder the fallback flipped from the node IP to the VIP and back. Any change in those rows forces Cilium to re-initialise the datapath. On the node holding the gateway's L2 address, the one failed request fell inside that re-initialisation (its log lines span about 10 s); the exact step that drops the request was not isolated. The VIP now sits above every node IP (a test enforces it), so it never becomes the fallback.
- A first version lowered four requests from a lab history of only 1.7 h: argocd-server 128 to 80 MiB, loki 448 to 304, otel-cluster 256 to 96 and tempo 145 to 80. The review reverted all four, because the repo's rule is to lower only from a window of at least 24 h: Loki and Prometheus fill up over hours, so a short window understates them.

**The owner's choice: 11 GiB nodes** (11264 MiB). At 10 GiB, phase B's one-node-down fit was 16539 of 17096 MiB (about 0.5 GiB spare), and the raises still to come projected about 0.2 GiB. At 11 GiB the projection was about 2.2 GiB.

**Phase D: rebuilt at 11 GiB.**

- Host: peak VM RSS 33.1 GiB against a 38.6 GiB budget. Lowest MemAvailable 16.9 GiB. No swap-in. Full memory pressure 0.29 %.
- `upgrade-talos`: 807 s; cp1 4 s, cp2 4 s, cp3 0 s, all 503 at the database switchover, none 000. The old drain-time 000s did not come back in C2 or D.
- `upgrade-k8s`: 0 failed seconds of 449 (C2 had 1). The VIP is in 0 of 77 fallback lines, no BPF template compile follows the four VIP moves, and no lease was lost.
- Capacity: the three one-node-down lines pass (worst, cp3 down: 16857 of 19112 MiB). Eight checks failed: CoreDNS twice (expected, see open items) and six more. These were not a leak. At 11 GiB there is less memory pressure, so the kernel kept more file pages active, and the working set counts active page cache. For example the Prometheus operator had RSS 23 MiB and a working set of 101 MiB; notifications 23 and 83; Alertmanager 16 and 57. The kubelet ranks evictions by working set against request, so the measure stays. Five requests were raised by the formula: Alertmanager 80Mi, Prometheus operator 128Mi, CloudNativePG 112Mi, notifications 96Mi, Cilium operator 192Mi (+256 MiB in all).

**Phase C3c.** Those five raises, with the notifications limit going from 128 to 144Mi. A comment on the Cilium map sizing had been rewritten to show a figure scaled to 11 GiB (1.5 GiB) as if measured; it now keeps the measured 1.36 GiB at 10 GiB and marks the other as scaled.

**Phase D2: the last run.** A rebuild at the final values, no upgrades, 65 minutes idle. Host: peak VM RSS 33.2 GiB against 38.5 GiB; lowest MemAvailable 16.9 GiB. The three one-node-down lines pass (worst 17113 of 19112 MiB), and the five new requests pass. CoreDNS dropped to about 21 MiB (p95; 94 in D): the same page-cache effect in the other direction. One check failed: the kube-apiserver on cp1 asked 1728 MiB, p95 1750 MiB (RSS 1704, cache 174, peak 1806). In D its p95 per node had been 1701, 1574 and 1674 MiB, so the request sat at the edge everywhere.

**Phase C3d: kube-apiserver 1936Mi.** This use is anonymous memory, not page cache, so the rule that cache-only failures wait for the 24 h review does not apply. The formula gave 1936Mi (1.1 times 1750, rounded up to 16 MiB). No further run was needed: the one-node-down fit is arithmetic over requests (17113 + 3 x 208 = 17737 of 19112 MiB, a margin of 1.34 GiB), and 1936 is above the measured peak of 1806. The first `make capacity-check` after the next rebuild confirms it.

### Open items carried forward

- CoreDNS is Talos's built-in. Its configuration offers only `disabled` and `image`, so its request cannot be set from here. Task 5 moves it to GitOps and sets the request from measurement.
- The 24 h lowering review (Task 10): lowering warnings stay visible until a window of at least 24 h exists, and the five page-cache raises may come down then.
- S4 (the unexplained event of record 03) remains open.
- Gateway retries (F3) remain open, as in record 03.

## Time taken

Phase D, from a clean host: `make up` 175 s, `gitops-up` 490 s, `upgrade-talos` 807 s, `upgrade-k8s` 430 s. Phase D2: a 65-minute idle before `make capacity-check` and `make host-report`.

## What to remember

- The working set counts active page cache, so it depends on node size and memory pressure. A request sized at one node size can be wrong at another: look at RSS and cache apart before deciding that a container grew.
- A VIP numerically below the node IPs became Cilium's fallback node address, and each VIP move re-initialised the datapath. Keep the VIP above every node IP.
- Requests are raised from any window of at least 1 h, but lowered only from 24 h. A request at exactly the p95 flips the check on the next run's noise, so the formula adds 10 %.
- Size to the worst host measurement you have, not today's: the host's own use and the scratch vary by day.
- The one-node-down fit is arithmetic over requests, not over use. When a request changes, redo the sum instead of a rebuild.

## The 24 h review (2026-12-10)

The lowering review that "Open items" promised ran after a full day. The first run of `make capacity-check` over 24 h failed 13 of 27 containers: each had a working set p95 above its memory request.

**Method.** `make capacity-check` after a day, then, for each failing container, three Prometheus queries through the API server's proxy: `container_memory_working_set_bytes`, `container_memory_rss` and `container_memory_cache` (the p95 over 24 h, and over the last 11 h). Values in MiB, the highest among a workload's Pods (current and replaced):

| Container | Request | WS p95, 24 h | WS p95, last 11 h | RSS p95, 24 h | WS now | RSS now |
|---|---|---|---|---|---|---|
| kube-system/hubble-ui backend | 48 | 76 | 76 | 8 | 24 | 8 |
| kube-system/hubble-relay | 48 | 82 | 82 | 12 | 29 | 12 |
| cert-manager controller | 64 | 86 | 86 | 25 | 32 | 24 |
| argocd-redis redis | 48 | 72 | 72 | 31 | 27 | 24 |
| argocd-server | 128 | 129 | 129 | 30 | 68 | 27 |
| coredns | 70 | 94 | 94 | 20 | 25 | 19 |
| cilium-agent | 544 | 562 | 561 | 170 | 334 | 165 |
| grafana | 768 | 990 | 937 | 262 | 385 | 254 |
| app backend | 176 | 171 | 171 | 86 | 98 | 85 |
| prometheus | 896 | 1359 | 1274 | 1002 | 1164 | 941 |

**Two causes.**

- *Page cache charged to the first reader.* The working set counts active page cache. The kernel charges it to the first Pod that read a file, and can reclaim it. One Grafana Pod read 989 MiB: 261 of RSS and 796 of cache. Minutes later the same containers read 24 to 68 MiB.
- *A drill inside the window.* The lost-node drill ran about 02:00 to 05:00Z. The cilium-agent Pods read 476 to 565 MiB then and 233 to 323 after; the app backend 167 to 171 then and 84 to 98 after.

Summed over the cluster the working set is about 10.9 GiB (cp1 1298, cp2 3944, cp3 5619 MiB) against 20.8 GiB of requests (allocatable 9556 MiB per node). Raising every request to its working set p95 would add about 1.75 GiB, and the cluster would no longer fit with one node down (about 19.4 GiB of 19.1).

**What changed.** A request covers the container's RSS, the anonymous memory the kernel cannot reclaim without swap. So `make capacity-check` now fails on the RSS p95 and only warns when the working set alone is over the request (a container with no RSS series is judged on its working set).

- Prometheus is the exception: its cache is its own TSDB and an eviction costs a WAL replay, so its request covers its working set: 896Mi to 1408Mi, limit 1400Mi to 2096Mi (1.5 x the 1395 MiB peak, rounded up to 16). It holds 177,974 head series, half from the API server job.
- Argo CD application-controller: CPU request 115m to 215m (p95 194 m, in the drill's reconciles), limit 1528Mi to 1552Mi (RSS peak 1028 MiB x 1.5).
- CPU requests, from the 24 h p95: app database 50m to 80m (70 m), otel-agent 35m to 45m (37 m), cilium-agent 150m to 210m (186 m), longhorn-global-manager 10m to 15m (10 m).
- With these, one node down needs about 18.2 GiB of 19.1.

**Why nothing was lowered.** Replaced Pods ran higher than the current ones: otel-cluster 206 MiB then, 31 now; prometheus-operator up to 102; cilium-operator up to 165; longhorn-manager up to 228. The lowering warning looks at current replicas only, so it would have invited a cut to 48 MiB for otel-cluster. That gap is an open item.

**To remember.** Size a request from the RSS, and use the working set for the lowering side only. Measure outside drills, or read the hours: 3 h of a drill in 24 h is 12 %, more than the 5 % tail the p95 ignores.
