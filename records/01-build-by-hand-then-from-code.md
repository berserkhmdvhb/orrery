# 01. Build by hand, then from code

## Part A: the by-hand build

### Goal

Build the three-node Talos cluster with `talosctl` alone, one command at a time, so that you see what each
step does inside the cluster. Part B (later) builds the same cluster from OpenTofu code, and you compare the
two step for step. This cluster is thrown away at the end of Part A.

Nodes (from `nodes.json`):

| Node | Role | IP |
|---|---|---|
| `orrery-cp1` | controlplane | `10.231.0.11` |
| `orrery-w1` | worker | `10.231.0.21` |
| `orrery-w2` | worker | `10.231.0.22` |

Before you start: [setup](../docs/operations/setup.md) done, nothing `orrery-` running (`make status` prints
`no orrery- domains`), and at least 22 GiB of free memory.

### Commands

Every command runs from the repository root. The secrets of this cluster live only in `S`, mode 700, and
are deleted at the end.

```
cd ~/Documents/projects/k8s/repo/orrery
export PATH="${PWD}/.tools/bin:${PATH}"
S="${HOME}/.local/state/orrery/by-hand"
mkdir -p -m 700 "${S}"
```

**1. The machines.** Creates the network, the disks and the three VMs. They boot into Talos *maintenance
mode*: running, but with no configuration and no cluster. Type `yes` when asked.

```
make machines-up
for ip in 10.231.0.11 10.231.0.21 10.231.0.22; do
  talosctl --talosconfig /dev/null version --insecure -n "${ip}" -e "${ip}"
done
```

**2. Generate the secrets.** Writes the cluster's root of trust (CA keys, tokens, the etcd and
encryption secrets) to one file. Nothing is running yet; this is only a file.

```
talosctl gen secrets --output-file "${S}/secrets.yaml"
```

**3. Generate the configs.** Turns the secrets into a machine config for control plane nodes and one for
workers, plus a `talosconfig` (the client credentials). It also fixes the cluster name, the API endpoint, the
Kubernetes version, and the disk and installer image the nodes will install.

```
talosctl gen config orrery https://10.231.0.11:6443 \
  --with-secrets "${S}/secrets.yaml" \
  --kubernetes-version "$(cat image/kubernetes-version)" \
  --install-disk /dev/vda \
  --install-image "factory.talos.dev/installer/$(cat image/schematic.id):$(cat image/talos-version)" \
  --output-dir "${S}"
chmod 600 "${S}"/*.yaml "${S}/talosconfig"
```

**4. Hostname patches.** One small patch per node, so each node's hostname is its node name. Talos 1.14 sets
the hostname with a `HostnameConfig` document (the old `machine.network.hostname` field is rejected by
`validate`).

```
for n in orrery-cp1 orrery-w1 orrery-w2; do
  printf 'apiVersion: v1alpha1\nkind: HostnameConfig\nhostname: %s\nauto: off\n' "${n}" > "${S}/${n}.patch.yaml"
done
talosctl machineconfig patch "${S}/controlplane.yaml" --patch "@${S}/orrery-cp1.patch.yaml" -o "${S}/check.yaml"
talosctl validate --mode metal --config "${S}/check.yaml"
rm "${S}/check.yaml"
```

**5. Apply the config to each node.** The node in maintenance mode accepts a config, installs Talos from the
installer image to `/dev/vda` over the internet, and reboots into the configured system. `--insecure` is
needed only now, because the node has no certificates yet.

```
talosctl apply-config --insecure --talosconfig /dev/null -n 10.231.0.11 -e 10.231.0.11 --file "${S}/controlplane.yaml" --config-patch "@${S}/orrery-cp1.patch.yaml"
talosctl apply-config --insecure --talosconfig /dev/null -n 10.231.0.21 -e 10.231.0.21 --file "${S}/worker.yaml" --config-patch "@${S}/orrery-w1.patch.yaml"
talosctl apply-config --insecure --talosconfig /dev/null -n 10.231.0.22 -e 10.231.0.22 --file "${S}/worker.yaml" --config-patch "@${S}/orrery-w2.patch.yaml"
```

**6. Point talosctl at the cluster.** Stores the API endpoint and the default node in your `talosconfig`, so
later commands need no `-n` or `-e`. Wait until the first node reports `STATE Preparing` for etcd (about
2 minutes after step 5).

```
talosctl --talosconfig "${S}/talosconfig" config endpoint 10.231.0.11
talosctl --talosconfig "${S}/talosconfig" config node 10.231.0.11
talosctl --talosconfig "${S}/talosconfig" service etcd
```

**7. Bootstrap.** Starts etcd on the first control plane node, once, which creates the cluster. Never run it
again on a cluster that exists.

```
talosctl --talosconfig "${S}/talosconfig" bootstrap
```

**8. Health.** Waits for etcd, the control plane, kubelets and every node to be up and ready.

```
talosctl --talosconfig "${S}/talosconfig" health --control-plane-nodes 10.231.0.11 --worker-nodes 10.231.0.21,10.231.0.22 --wait-timeout 15m
```

**9. Kubeconfig.** Fetches the credentials for the Kubernetes API from the control plane node.

```
talosctl --talosconfig "${S}/talosconfig" kubeconfig "${S}/kubeconfig"
chmod 600 "${S}/kubeconfig"
```

**10. Look at the nodes.** Asks the Kubernetes API who has joined.

```
kubectl --kubeconfig "${S}/kubeconfig" get nodes -o wide
```

**Clean up.** Remove the machines, then the secrets of this thrown-away cluster:

```
make machines-down
rm -rf "${HOME}/.local/state/orrery/by-hand"
make status
```

### Expected

Step 1, from a verified run (`yes` typed): `Plan: 10 to add, 0 to change, 0 to destroy.`, then `Apply
complete! Resources: 10 added`. Each node then answers (the client section is your local talosctl):

```
Server:
	NODE:        10.231.0.11
	Tag:         v1.14.7
	SHA:         55021d7c
	OS/Arch:     linux/amd64
```

Step 3: `generating PKI and tokens`, then `Created ...controlplane.yaml`, `...worker.yaml`, `...talosconfig`.

Step 4: `... is valid for metal mode`.

Step 5, three times: `Applied configuration without a reboot`. (The install and reboot follow in the background.)

Step 6: etcd shows `STATE Preparing` and a `Waiting for service "cri" to be "up"` event until the node is ready
for bootstrap.

Step 7: no output, exit 0.

Step 8 (about 1.5 minutes), ending:

```
discovered nodes: ["10.231.0.11" "10.231.0.21" "10.231.0.22"]
waiting for etcd to be healthy: OK
waiting for etcd members to be consistent across nodes: OK
waiting for etcd members to be control plane nodes: OK
waiting for apid to be ready: OK
waiting for kubelet to be healthy: OK
waiting for all nodes to finish boot sequence: OK
waiting for all k8s nodes to report: OK
waiting for all control plane static pods to be running: OK
waiting for all control plane components to be ready: OK
waiting for all k8s nodes to report ready: OK
waiting for kube-proxy to report ready: OK
waiting for coredns to report ready: OK
waiting for all k8s nodes to report schedulable: OK
```

Some lines first show a transient error (`connection refused` on port 6443, or `some nodes are not ready`)
and then `OK`. That is normal while the cluster forms.

Step 10:

```
NAME         STATUS   ROLES           AGE   VERSION   INTERNAL-IP   EXTERNAL-IP   OS-IMAGE          KERNEL-VERSION          CONTAINER-RUNTIME
orrery-cp1   Ready    control-plane   35s   v1.37.1   10.231.0.11   <none>        Talos (v1.14.7)   6.18.65-talos (amd64)   containerd://2.3.7
orrery-w1    Ready    <none>          35s   v1.37.1   10.231.0.21   <none>        Talos (v1.14.7)   6.18.65-talos (amd64)   containerd://2.3.7
orrery-w2    Ready    <none>          36s   v1.37.1   10.231.0.22   <none>        Talos (v1.14.7)   6.18.65-talos (amd64)   containerd://2.3.7
```

Clean up: `make status` prints `no orrery- domains`.

### What happened

*Fill in after your own run.*

### Time taken

Reference run (the implementer's, 2026-12-07; yours goes here): step 1 about 20 s after `yes`; steps 2 to 10
about 3 min 50 s (the nodes install and reboot in about 2 minutes, `health` takes about 1.5 minutes). Part A
is about 4 minutes in total. The 2-minute wait at step 6 is an upper bound, because part of it was the
implementer's own delay, so your install-and-reboot wait may be shorter.

*Your times:*

### What to remember

- Maintenance mode is the state before a config: `--insecure` works only there.
- `gen secrets` makes the root of trust; the same secrets file always gives the same cluster identity.
- `bootstrap` runs once per cluster, on one control plane node.
- `talosctl health` is the check that the cluster really formed; `get nodes` only shows what joined.
- The secrets, `talosconfig` and `kubeconfig` are plain files here. Delete the directory when the cluster is
  thrown away.
