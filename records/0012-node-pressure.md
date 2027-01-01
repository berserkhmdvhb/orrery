# 12. A full disk and memory pressure on one node

## Goal

Fill one control-plane node's disk, then its memory, and read what the kubelet, Talos and the app do. You learn which signals name each pressure (`DiskPressure`, the eviction manager, Talos's OOM controller), how to look at a node the Talos way, and that etcd and the API server sit on the same node and the same disk as the Pod that causes the trouble.

## Commands

Run from the repository root. Set once:

```
K=~/.local/state/orrery/kubeconfig; T=~/.local/state/orrery/talosconfig
NODE=orrery-cp1; NIP=10.231.0.11; D=~/.local/state/orrery/drills; mkdir -p "$D"
```

**0. Choose the target and record the host.** The target holds neither the database primary, nor the Gateway's L2 lease, nor the VIP (the three reads of [operate](../docs/operations/operate.md#run-a-dead-node-drill), step 2). The VM disks are files on the laptop, so write down the host's free space and the VM's allocation first:

```
make status
kubectl --kubeconfig "$K" -n app get pods -l cnpg.io/cluster=app-db -L cnpg.io/instanceRole -o wide
talosctl --talosconfig "$T" -n 10.231.0.11,10.231.0.12,10.231.0.13 get addresses | grep '10.231.0.39/32'
kubectl --kubeconfig "$K" -n kube-system get lease cilium-l2announce-gateway-system.cilium-gateway-orrery-gateway -o jsonpath='{.spec.holderIdentity}{"\n"}'
scripts/virt.sh vol-info orrery-cp1-disk --pool orrery-pool | grep Allocation
scripts/virt.sh pool-info orrery-pool | grep -E 'Allocation|Available'
df -h /var/lib/libvirt/images
kubectl --kubeconfig "$K" get --raw /api/v1/nodes/$NODE/proxy/configz | python3 -c 'import json,sys;c=json.load(sys.stdin)["kubeletconfig"];[print(k,c.get(k)) for k in ("evictionHard","evictionSoft","evictionPressureTransitionPeriod","kubeReserved","systemReserved")]'
```

**1. Start the probe, the writer and a watcher** (a watcher outside the node that deletes the drill Pod if the node is NotReady for 60 s, etcd answers with fewer than 3 members twice in a row, or an API server on another node fails for 30 s):

```
make probe-run DURATION_SECONDS=1500 > "$D/probe-np.txt" &
make writer-run DURATION_SECONDS=1500 AVOID_NODES=$NODE > "$D/writer-np.txt" &
cat > "$D/watch-np.sh" <<'EOS'
#!/usr/bin/env bash
# usage: watch-np.sh LOG POD ; stop it with: touch LOG.stop
K=~/.local/state/orrery/kubeconfig; T=~/.local/state/orrery/talosconfig; LOG=$1; POD=$2
kc() { kubectl --kubeconfig "$K" "$@"; }
bad=0; api=0; ebad=0
while [[ ! -e "$LOG.stop" ]]; do
  now=$(date +%s)
  node=$(kc --server https://10.231.0.12:6443 --request-timeout=4s get node orrery-cp1 -o jsonpath='{range .status.conditions[*]}{.type}={.status} {end}' 2>/dev/null)
  a12=$(kc --server https://10.231.0.12:6443 --request-timeout=3s get --raw /readyz >/dev/null 2>&1 && echo ok || echo FAIL)
  a13=$(kc --server https://10.231.0.13:6443 --request-timeout=3s get --raw /readyz >/dev/null 2>&1 && echo ok || echo FAIL)
  e=$(timeout 10 talosctl --talosconfig "$T" -e 10.231.0.12 -n 10.231.0.11,10.231.0.12,10.231.0.13 etcd status 2>/dev/null | awk 'NR>1 && $2 ~ /^[0-9a-f]+$/ {c++} END{print c+0}')
  echo "$(date -u +%T) $node api12=$a12 api13=$a13 etcd=$e" >> "$LOG"
  [[ $node == *Ready=True* ]] && bad=0 || { ((bad)) || bad=$now; }
  [[ $a12 == ok && $a13 == ok ]] && api=0 || { ((api)) || api=$now; }
  ((e < 3)) && ((ebad++)) || ebad=0
  if { ((bad)) && ((now - bad > 60)); } || { ((api)) && ((now - api > 30)); } || ((ebad >= 2)); then
    echo "$(date -u +%T) TRIP: deleting $POD" >> "$LOG"
    kc --server https://10.231.0.12:6443 -n drill delete pod "$POD" --grace-period=0 --force >> "$LOG" 2>&1; break
  fi
  sleep 1
done
EOS
chmod +x "$D/watch-np.sh"; "$D/watch-np.sh" "$D/watch-disk.log" fill &
```

**2. The disk.** The Pod's `emptyDir` is on the node's EPHEMERAL partition, the same XFS filesystem as etcd (`talosctl get mounts`). `fallocate` reserves blocks on XFS without writing data, so the VM's disk file does not grow on the laptop. Never fill with `dd` from `/dev/zero`. No toleration for the pressure taints, so the kubelet can evict the Pod:

```
kubectl --kubeconfig "$K" apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata: {name: drill, labels: {pod-security.kubernetes.io/enforce: privileged}}
---
apiVersion: v1
kind: Pod
metadata: {name: fill, namespace: drill}
spec:
  nodeName: orrery-cp1
  restartPolicy: Never
  terminationGracePeriodSeconds: 0
  containers:
    - name: fill
      image: busybox:1.37.0
      command: ["sleep", "7200"]
      volumeMounts: [{name: data, mountPath: /data}]
  volumes: [{name: data, emptyDir: {}}]
EOF
kubectl --kubeconfig "$K" -n drill exec fill -- sh -c 'fallocate -l 1G /data/proof && du -h /data/proof && df -h /data'   # prove fallocate, and that du counts it
avail() { kubectl --kubeconfig "$K" get --raw /api/v1/nodes/$NODE/proxy/stats/summary | python3 -c 'import json,sys;print(json.load(sys.stdin)["node"]["fs"]["availableBytes"]/2**30)'; }
for i in 1 2 3 4 5 6; do kubectl --kubeconfig "$K" -n drill exec fill -- fallocate -l 5G /data/f$i; sleep 12; avail; done   # 5 GiB steps
until [[ $(kubectl --kubeconfig "$K" get node $NODE -o jsonpath='{.status.conditions[?(@.type=="DiskPressure")].status}') == True ]]; do
  kubectl --kubeconfig "$K" -n drill exec fill -- fallocate -l 1G /data/g$RANDOM; sleep 12; avail; done   # 1 GiB steps; stop at 2.5 GiB free if it never comes
```

Diagnose while the pressure stands (it holds 5 minutes after the cause is gone):

```
kubectl --kubeconfig "$K" describe node $NODE | sed -n '/^Taints/,/^Unschedulable/p;/Conditions/,/Addresses/p'
kubectl --kubeconfig "$K" -n drill get events --sort-by=.lastTimestamp
talosctl --talosconfig "$T" -n $NIP logs kubelet | grep -E 'eviction_manager|Evict'
talosctl --talosconfig "$T" -n $NIP dmesg | tail -20
talosctl --talosconfig "$T" -n $NIP get mounts
talosctl --talosconfig "$T" -n $NIP usage /var -d1
talosctl --talosconfig "$T" -n $NIP etcd status
kubectl --kubeconfig "$K" debug node/$NODE -n drill --profile=sysadmin --image=busybox:1.37.0 -it -- sh   # df -h /host/var; du -xsh /host/var/lib/etcd
```

Clear it, and time it:

```
kubectl --kubeconfig "$K" -n drill delete pod fill --grace-period=0 --force
until [[ $(kubectl --kubeconfig "$K" get node $NODE -o jsonpath='{.status.conditions[?(@.type=="DiskPressure")].status}') == False ]]; do sleep 3; done; date -u +%T
scripts/virt.sh vol-info orrery-cp1-disk --pool orrery-pool | grep Allocation   # the VM's disk file must not have grown
df -h /var/lib/libvirt/images
```

**3. The memory.** A BestEffort Pod (no requests, no limits) keeps and touches 256 MiB a second. Prove the loop with a cap of 512 MiB first (`MAXMB=512`, then `kubectl -n drill logs hog` shows 2 lines and `cap reached`), then run it with no cap (`MAXMB=0`):

```
"$D/watch-np.sh" "$D/watch-mem.log" hog &
kubectl --kubeconfig "$K" apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata: {name: hog, namespace: drill}
spec:
  nodeName: orrery-cp1
  restartPolicy: Never
  terminationGracePeriodSeconds: 0
  containers:
    - name: hog
      image: python:3.13-alpine
      env: [{name: MAXMB, value: "0"}]   # 512 for the proof run
      command:
        - python3
        - -u
        - -c
        - |
          import os, time
          mx = int(os.environ["MAXMB"]); keep = []; n = 0
          while mx == 0 or n < mx:
              for _ in range(4):
                  keep.append(bytearray(b"\xaa") * (64 << 20)); n += 64   # memset touches every page; the list keeps them
              avail = [l for l in open("/proc/meminfo") if l.startswith("MemAvailable")][0].split()[1]
              print(time.strftime("%H:%M:%S"), "held", n, "MiB; node MemAvailable", int(avail) // 1024, "MiB", flush=True)
              time.sleep(1)
          print("cap reached; holding", flush=True); time.sleep(600)
EOF
kubectl --kubeconfig "$K" -n drill logs -f hog
```

Diagnose:

```
talosctl --talosconfig "$T" -n $NIP dmesg | grep -iE 'oom|SIGKILL|victim'
talosctl --talosconfig "$T" -n $NIP logs kubelet | grep -E 'eviction_manager'
for f in memory io cpu; do talosctl --talosconfig "$T" -n $NIP read /proc/pressure/$f; done
kubectl --kubeconfig "$K" -n drill get pod hog -o jsonpath='{.status.containerStatuses[0].state}{"\n"}'
```

**4. Clean up and verify.**

```
touch "$D/watch-disk.log.stop" "$D/watch-mem.log.stop"
kubectl --kubeconfig "$K" delete namespace drill
# after the probe and the writer end, read the writer's .acks path on its last line:
make writer-check ACKS_FILE=<the .acks file>
```

## Expected

Run on 2026-12-10 (times UTC; the probe and the writer print CET, UTC+1) on `orrery-cp1`: the replica of `app-db`, not the primary (`orrery-cp2`), not the L2 lease (`orrery-cp2`), not the VIP (`orrery-cp3`). Nodes: 11 GiB each, 57 GiB EPHEMERAL (`/dev/vda5`, XFS, shared by etcd and `/var`), Longhorn on its own `/dev/vdb1`.

**The kubelet's thresholds** (`configz`; the repo sets only the reserves): `evictionHard` `memory.available` 100Mi, `nodefs.available` 10 %, `nodefs.inodesFree` 5 %, `imagefs.available` 15 %, `imagefs.inodesFree` 5 %; no soft thresholds; `evictionPressureTransitionPeriod` 5m; `kubeReserved` 200m / 768Mi; `systemReserved` 100m / 512Mi / pid 100 / ephemeral-storage 256Mi; `enforceNodeAllocatable` only `pods`. Talos does not set `kubeReservedCgroup` or `systemReservedCgroup`, so the reserves lower what the scheduler may hand out but nothing enforces them.

**The disk.**

| Mark | UTC |
|---|---|
| probe, writer and watcher running | 05:41:2x |
| `fallocate` proof (64 MiB, then 1 GiB; `du` counted both; the VM's disk file stayed 10.43 GiB) | 05:39:32 to 05:40:01 |
| first 5 GiB step (44.6 GiB free) | 05:42:05 |
| six 5 GiB steps, then 1 GiB steps; free 14.5 GiB at 05:43:18, 8.5 GiB at 05:44:32 | 05:42:05 to 05:44:32 |
| 37 GiB reserved in all; the kubelet evicts the Pod (kubelet log `eviction_manager.go:635`) | 05:44:40 |
| `DiskPressure=True`, taint `node.kubernetes.io/disk-pressure:NoSchedule` | 05:44:41 |
| free space back at 45.3 GiB (the `emptyDir` is removed with the evicted Pod) | 05:44:41 |
| `DiskPressure=False`, the taint gone | 05:49:47 (5 min 6 s after it was set) |

- **The threshold that fired was imagefs's**: the event says `Threshold quantity: 9007949772, available: 7866216Ki`. 9007949772 bytes is 15 % of 55.9 GiB (8.39 GiB), the `imagefs.available` rule; containerd's images are on the same filesystem as `/var`, so imagefs and nodefs are the same disk and the 15 % rule fires first. The 10 % nodefs rule would have waited for 5.6 GiB free.
- **Only the drill Pod was evicted.** The kubelet's ranking put `fill` first (no request, the biggest user), then `app-db-2`, Grafana and the rest; it needed only the first. No static Pod (`kube-apiserver`, `kube-controller-manager`, `kube-scheduler`) restarted, etcd answered with 3 members in every watcher sample, and the other nodes' API servers answered. No container on `orrery-cp1` restarted in the window.
- **A debug Pod on a node under `DiskPressure` is evicted at once.** `kubectl debug node/orrery-cp1 --profile=sysadmin` created `node-debugger-orrery-cp1-d5bmm`, and the kubelet's event was `The node had condition: [DiskPressure].` The profile sets no priority, so the kubelet's admission refuses it like any BestEffort Pod. The `talosctl` reads (`get mounts`, `usage /var -d1`, `etcd status`, `logs kubelet`, `dmesg`) are the tools that work during pressure; the privileged debug Pod is for after it clears.
- `talosctl dmesg` showed no filesystem line at all: a full disk is a kubelet and API story, not a kernel log. `talosctl usage /var -d1` showed 8.8 GB in `lib` (etcd 458 MB), after the Pod's space was freed.
- Probe and writer, until the memory drill began: 0 failed seconds out of about 690.
- **The VM's disk file did not grow**: allocation 10.42 GiB before, 10.45 GiB after (+0.03); the host's free space 571.20 GB before, 570.95 GB after (the difference is other activity on the laptop).

**The memory.**

| Mark | UTC |
|---|---|
| proof run (`MAXMB=512`): 2 lines, `cap reached` | 05:50:32 to 05:50:34 |
| the drill Pod starts holding memory | 05:52:34 |
| node `MemAvailable` 1123 MiB, then 893, then 654 (Pod holds 5.9 to 6.4 GiB) | 05:53:02 to 05:53:04 |
| the Pod prints nothing for 18 s (the loop is stalled by reclaim) | 05:53:04 to 05:53:22 |
| last line: held 6656 MiB, `MemAvailable` 392 MiB | 05:53:22 |
| Talos's OOM controller kills the Pod's cgroup, exit 137 | 05:53:27 |
| probe: first and last failed seconds | 05:53:05 to 05:53:29 |

- **No eviction.** `MemoryPressure` stayed `False` for the whole run, and the kubelet's log has no eviction line. The kubelet's hard threshold is 100 MiB available, and the node never got there: `MemAvailable` stopped at 392 MiB when Talos acted first.
- **Talos killed it, not the kernel.** `talosctl dmesg` shows three `[talos]` lines: `OOM controller triggered`, `Sending SIGKILL to cgroup /sys/fs/cgroup/kubepods/besteffort/pod<uid>` and `victim processes`. There is no kernel `Out of memory` line. In Talos v1.14.7 (`pkg/machinery/constants/constants.go`, `DefaultOOMTriggerExpression`) the controller fires when the weighted memory PSI `full` total grows by more than 3000 and `full` `avg10` is above 5, at most every 5 s, and kills the cgroup with the largest `memory_current` in the BestEffort class first (`DefaultOOMCgroupRankingExpression`, strict class ordering). It reacts to stall, not to free bytes.
- **The node stalled for about 24 s.** Memory PSI on the node went from `some total` 0.70 s and `full total` 0.12 s before to 24.46 s and 12.30 s after: 12 s in which every task was stalled in reclaim. The page cache fell from 4.78 to 3.40 GiB. The node never went NotReady.
- **etcd and the API server were not touched.** No `etcd` warning in 05:52 to 05:54, the static Pods stayed at 0 restarts, the watcher saw 3 etcd members and both other API servers `ok` in every sample, and it never fired. Two containers on `orrery-cp1` did stop at 05:53:29, `longhorn-csi-plugin` (`Error`) and the `otel-agent` collector (`Completed`); both restarted.
- **The app did not keep serving cleanly.** The probe failed 23 seconds (05:53:05 to 05:53:29), each one partial (1 to 4 of 5 requests, all `000` with curl 28, a timeout at 1 s), the writer 21 seconds (3/5 and 4/5 mostly; one second 1/5). The requests the stalled node held (its backend and frontend Pods) timed out while the Gateway still counted them ready, because the node was `Ready`. The other nodes' Pods answered every time. Totals are in Expected.

**Totals for the whole 25 minutes** (both drills): the probe sent 7500 requests and 52 failed (all `000`, curl 28), 23 failed seconds, longest run 21 s, 05:53:05 to 05:53:29 (every one of them in the memory drill; the disk drill had none). The writer acknowledged 7459 inserts and 41 failed, 21 failed seconds, longest run 14 s from 05:53:14; `make writer-check` found all 7459 acknowledged numbers in the table (no acknowledged write lost). The VM's disk file after both drills: 10.48 GiB allocated (10.42 before), the host's free space 570.83 GB (571.20 before).

## What happened

Both drills ran on `orrery-cp1` the same day, 05:39 to 05:57 UTC, with the probe and the writer through both. The writer's `AVOID_NODES` kept it off the target; it ran on `orrery-cp2`.

- **The disk threshold that fired was 15 %, not 10 %.** Both rules are in `configz`, but the Pod was evicted at 8.4 GiB free by `imagefs.available<15 %`. With one filesystem for images and the node's data, the stricter rule is the one that counts.
- **A privileged debug Pod is useless during the pressure it is meant to examine.** The kubelet evicted it in under a second. A second try with a priority class that bypasses the kubelet's eviction admission (`system-node-critical`) and a third `kubectl debug` after the pressure cleared were not run here: the agent's permission system denied both, so the "look at the disk from a privileged Pod" step was done with `talosctl usage`, `get mounts` and `read /proc/...`, which need no Pod.
- **Talos's OOM controller, not the kubelet, ends a memory squeeze on this cluster.** The kubelet only measures `memory.available` every 10 s and acts at 100 MiB; the node's reclaim stalls well before. The Talos controller read the stall (PSI): the Pod stopped printing at 05:53:04 and the cgroup was killed at 05:53:27.
- **The pass mark was met for etcd and the API server and missed for the app.** The mark is "etcd and the API server survive, and the app keeps serving from the other nodes". The first half held. The second held for the Pods on `orrery-cp2` and `orrery-cp3` and failed for the share of requests that landed on `orrery-cp1`'s Pods for 24 s. That is the same mechanism as the cp2 stall found in the upgrade drills ([0003-upgrades.md](0003-upgrades.md), H to J): a node squeezed on memory stays `Ready`, so nothing reroutes, and what it hosts stalls.
- Nothing was changed in the repository's Talos patches. The rule for a change was "etcd or the API server killed, evicted or starved", and neither was.

**Proposals, not applied** (each needs its own drill):

1. A soft memory threshold, for example `evictionSoft: memory.available<1Gi` with a 30 s grace period, so the kubelet evicts by its own ranking before the node stalls; the drill went from 1123 MiB free to a stall in 2 s, so the 10 s housekeeping may be too slow to help and this must be measured.
2. A `nodefs.available` and `imagefs.available` threshold stated in the patch (today it is the kubelet's default, 15 % of 56 GiB), so that the number is not a surprise: it is 8.4 GiB, and etcd's share of the disk is 0.5 GB.
3. A memory limit on every long-running Pod in the app path, so that a node-wide squeeze does not need a kill by Talos at the end.

## Time taken

About 1 h 10 min of an agent's time in all. Disk drill: the fill 2 min 30 s, the pressure 5 min 6 s to clear. Memory drill: 55 s from start to the kill.

## What to remember

- On Talos the disk that fills is also etcd's: keep the kubelet's eviction threshold well above etcd's needs. Here it fires at 8.4 GiB free (15 % of 56 GiB, imagefs), and only the biggest user is evicted.
- `fallocate` fills a Pod's disk without writing, so a drill does not grow the VM's file on the laptop.
- Read a node under pressure with `talosctl` (`dmesg`, `logs kubelet`, `get mounts`, `usage`, `read /proc/pressure/memory`), not with a Pod: the kubelet evicts new Pods under `DiskPressure`.
- Memory squeezes end in Talos's OOM controller (PSI based), not in the kubelet's eviction; the node stays `Ready` while it stalls, so a stalled node costs the app about 24 s of partial failures.
- See the runbook entries [A node reports DiskPressure](../docs/operations/troubleshooting.md#a-node-reports-diskpressure) and [A node stalls on memory but stays Ready](../docs/operations/troubleshooting.md#a-node-stalls-on-memory-but-stays-ready), and [Node debugging the Talos way](../docs/operations/debug.md#node-debugging-the-talos-way).
