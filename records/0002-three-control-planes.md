# 02. Three control planes behind a shared VIP, and growing a running cluster

## Goal

Turn the cluster of one control plane and two workers into three control plane nodes that also run workloads, behind one shared address (the VIP), without a gap a user can see. You add the second and third control plane to a running cluster, take both workers out with `scripts/nodes.sh remove`, and make the first node bigger. Then you reboot the node that holds the VIP, and rebuild everything from code.

The exercise is also about a mistake this record keeps in: the first attempt to add a node replaced the libvirt network under the running VMs and the cluster went dark for good (section *What happened*, attempt 1).

## Commands

From the repository root, in zsh. The nodes files live under the scratch directory (`${S}`); they list only the nodes that exist (name, role, vCPU, memory, disks): the MAC and IP of every slot come from the address plan `network/hosts.json`.

```
export S=/tmp/orrery-grow && mkdir -p "${S}"
export PATH="${PWD}/.tools/bin:${PATH}"
# The start: the topology of step 5 (cp1 at 6 GiB, w1 and w2 at 8 GiB), the VIP present from the first build.
cp tests/fixtures/nodes-main.json "${S}/nodes-start.json"
ORRERY_YES=1 bash -c "yes yes | make up NODES=${S}/nodes-start.json"
make gitops-up REVISION=feat/three-control-planes     # Argo CD follows the branch; the L2 policy, Kyverno at 3 and the etcd scrape arrive before any worker leaves
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig config view --minify -o jsonpath='{.clusters[0].cluster.server}'   # https://10.231.0.10:6443
make ca-export && make probe-run DURATION_SECONDS=7000 > "${S}/probe.log" &     # the probe runs through every step below
free -g                                                       # before each add
# Step 2: add cp2 (nodes-2.json = the start plus orrery-cp2 at 10240 MiB)
ORRERY_YES=1 bash -c "yes yes | make up NODES=${S}/nodes-2.json"
talosctl --talosconfig ~/.local/state/orrery/talosconfig -n 10.231.0.11 -e 10.231.0.11 etcd members
# Step 3: remove w1, then its VM
ORRERY_YES=1 scripts/nodes.sh remove orrery-w1
ORRERY_YES=1 bash -c "yes yes | make up NODES=${S}/nodes-3.json"     # nodes-2.json without orrery-w1
# Step 4: add cp3 (nodes-4.json = nodes-3.json plus orrery-cp3)
ORRERY_YES=1 bash -c "yes yes | make up NODES=${S}/nodes-4.json"
# Step 5: remove w2 (it held the database primary), then its VM
ORRERY_YES=1 scripts/nodes.sh remove orrery-w2
ORRERY_YES=1 bash -c "yes yes | make up NODES=${S}/nodes-5.json"     # cp1, cp2, cp3
# Step 6: cp1 from 6 GiB to 10 GiB (cp2 and cp3 hold the quorum while it restarts)
ORRERY_YES=1 bash -c "yes yes | make machines-up NODES=${S}/nodes-6.json"   # nodes-5.json with cp1 at 10240 MiB
# The VIP: find its holder, reboot it, poll the API through the VIP every 0.2 s
for ip in 11 12 13; do talosctl --talosconfig ~/.local/state/orrery/talosconfig -n 10.231.0.${ip} -e 10.231.0.${ip} get addresses | grep -q '10.231.0.10/32' && echo "holder .${ip}"; done
talosctl --talosconfig ~/.local/state/orrery/talosconfig -n 10.231.0.13 -e 10.231.0.13 reboot --wait=false
# From code: tear everything down, build again, and measure
ORRERY_YES=1 make gitops-down && ORRERY_YES=1 bash -c 'yes yes | make down'
ORRERY_YES=1 bash -c 'yes yes | make up' && make gitops-up REVISION=feat/three-control-planes
make probe-run DURATION_SECONDS=60
```

What each step does inside the cluster: `make up NODES=` plans the libvirt machines (the guard refuses a plan that replaces the network while VMs run), applies exactly that plan, then applies the Talos configuration: a new node boots into maintenance mode, gets its config and joins etcd as a member. `nodes.sh remove` cordons the node, moves the database off it (a switchover if it holds the primary, then `kubectl cnpg destroy` of its instance, so CloudNativePG rebuilds it elsewhere), asks Longhorn to evict the replicas, drains, makes the node leave etcd (`talosctl reset --graceful`) and deletes the Node. The VM goes away with the next `make up` whose nodes file no longer lists it.

The VIP is a `Layer2VIPConfig` document on every control plane (Talos v1.14, *Networking > Virtual (shared) IP*, <https://docs.siderolabs.com/talos/v1.14/networking/vip>, section *Configure your Talos machines*; `machine.network.interfaces[].vip` is the older form). The control planes elect its owner through etcd. Workloads run on the control planes because the taint is removed with a `KubeNodeConfig` document (<https://docs.siderolabs.com/talos/v1.14/deploy-and-manage-workloads/workers-on-controlplane>): this replaces `cluster.allowSchedulingOnControlPlanes` in v1.14. The talosconfig lists the three node IPs as endpoints, never the VIP: the VIP needs etcd and the API server healthy, and `talosctl` is what repairs them.

## Expected

The numbers are from the second run (2026-12-08), on a host with 60 GiB, `MemAvailable` 25 GiB before step 2.

| Step | What | Time | etcd members after | Probe window |
|---|---|---|---|---|
| 1 | apply the VIP to the running cluster (first run) | 22 s | 1 | 0 s; VIP `10.231.0.10/32` on cp1's `ens3`; `kubectl --server https://10.231.0.10:6443` answers |
| 2 | add cp2 | machines 11 s, cluster 52 s | cp1, cp2 | 0 s |
| 3 | remove w1 (it held no database instance) | `nodes.sh` 70 s, VM 8 s | cp1, cp2 | 0 s |
| 4 | add cp3 | machines 11 s, cluster 68 s | cp1, cp2, cp3 | 0 s |
| 5 | remove w2 (the primary `app-db-1`: switched to `app-db-2`, `app-db-1` destroyed and rebuilt on cp3) | `nodes.sh` 281 s, VM 8 s | cp1, cp2, cp3 | 6 s |
| 6 | cp1 from 6 to 10 GiB (an in-place change, the VM restarts) | 103 s | 3 (quorum held by cp2 and cp3) | 4 s |

`free -g` before each add (used / available): step 2 34 / 25, step 4 35 / 25, step 6 36 / 24; the host peaked at 40 GiB used with four VMs. On every add the guard printed `no network replace under running VMs`, because the network no longer depends on the nodes.

The VIP: the holder (cp3) was rebooted with `--wait=false`; 607 polls of `/readyz` through the VIP, one every 0.2 s, all answered (time until kubectl answers: 0 s; the VIP moved to cp1 when the node shut down gracefully, as the Talos docs describe). A first reboot, of the holder cp2 with the default `talosctl reboot` (which waits for the node), showed a probe window of 13 s.

From code at 10 GiB: machines 11 s, cluster 215 s, `gitops-up` 564 s, all 17 Applications Synced and Healthy, the probe 300 of 300 requests for 60 s, the kubeconfig's server `https://10.231.0.10:6443`.

Sizing, measuring every node's working set and its requests during a drain of each node in turn (peak per node): baseline 46 to 56 % working set and 35 to 38 % requests; during the drains the peak working set was 6667 MiB (67 % of capacity) and the peak requests 55 % of allocatable. A node's capacity is its memory minus about 313 MiB, and allocatable is 611 MiB less again. At 9 GiB that is 75 % and 62 %; at 8 GiB the working set would be 85 %. So 9 GiB (`nodes.json`: 9216 MiB). The confirming rebuild at 9 GiB: machines 11 s, cluster 140 s, `gitops-up` 693 s, all Healthy, the probe 300 of 300 for 60 s, and one drain of the node holding the database primary: 5 failed seconds (at most 10).

## What happened

**Attempt 1: adding cp2 replaced the network.** The VIP step went as planned (22 s, no failed second). Then `make up NODES=<four nodes>` planned `4 to add, 0 to change, 1 to destroy`: the one destroy was `libvirt_network.net`, "must be replaced". The network's DHCP reservations were built from the nodes file, as a list sorted by name. Inserting `orrery-cp2` before `orrery-w1` shifted every later entry, and the libvirt provider replaces a network whenever its `ips` change. The running VMs stayed attached to the destroyed bridge: `ping 10.231.0.11` got no reply, `talosctl` and `kubectl` said `no route to host`, `cluster-up` died at `the API server did not answer /readyz within 300s`, and the probe counted 329 failed seconds before it was stopped. Nothing was repaired by hand: `make down` and a rebuild.

**The fix** has three parts. The address plan `network/hosts.json` holds the MAC and IP of every slot (cp1, cp2, cp3, w1, w2), and the network's reservations come from that file alone, so no nodes file can change them (a tofu test runs two different nodes files and asserts the same reservations; a node missing from the plan fails with its name). The guard in `machines-up` reads the plan and refuses, naming the resource, any plan that deletes the network while an `orrery-` VM runs, then applies exactly the plan it read. And the kubeconfig resource is replaced when the cluster endpoint changes, so `cluster-up` writes a file whose server is the new endpoint: after the first VIP apply the file still said `https://10.231.0.11:6443`.

**Attempt 2** is the table above. Surprises: removing w2 took 281 s because it held the primary and Longhorn's instance-manager PodDisruptionBudget retried the eviction until the replicas had moved; the node reboot of the VIP holder showed no VIP gap but the Gateway counted 65 s of intermittent failures (`000` and `503`) while that node was down. We did not find out whether this is the Gateway's L2 lease moving, the Pods rescheduling, or both: it is the Gateway, not the VIP, and it is the one number here that is above the 10 s of a drain.

## Time taken

The grow, steps 2 to 6: 12.5 minutes (17:04:56 to 17:17:31). From code at 10 GiB: about 13 minutes (machines 11 s, cluster 215 s, `gitops-up` 564 s). At 9 GiB: about 14 minutes. The first attempt cost one `make down` and a rebuild.

## What to remember

- A libvirt network must not be built from the nodes that exist: any change to its DHCP reservations replaces it and cuts every running VM off. Keep the addresses in one plan; let the nodes file only say which slots are in use.
- Look at the plan before every apply on a running cluster, and let a script refuse the plan that is never safe (a replace of the network under running VMs).
- A control plane node that also runs workloads needs its taint removed, a VIP document for the shared address, the talosconfig endpoints on the node IPs (never the VIP), and every worker-only setting checked: the L2 announcement policy excluded control planes and would have left the Gateway without an address.
- Removing a node safely is a sequence: cordon, move the database, evict Longhorn, drain, leave etcd, delete the Node. `scripts/nodes.sh remove` does it and refuses when the last etcd member would go or another member is unhealthy.
