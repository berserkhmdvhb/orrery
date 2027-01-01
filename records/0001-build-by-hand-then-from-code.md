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

**11. Save the configs for the comparison (optional).** Part B compares the configs the nodes really run.
Save each node's effective machine config now, to files only (mode 700 directory, never printed):

```
(
  umask 077
  mkdir -p -m 700 "${HOME}/.local/state/orrery/compare/a"
  for n in cp1:11 w1:21 w2:22; do
    talosctl --talosconfig "${S}/talosconfig" -n "10.231.0.${n#*:}" -e 10.231.0.11 \
      get machineconfig -o yaml > "${HOME}/.local/state/orrery/compare/a/orrery-${n%:*}.yaml"
  done
)
```

**Clean up.** Remove the machines, then the secrets of this thrown-away cluster (the `compare` directory stays
until Part B is done):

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

Reference run (the implementer's, 2026-12-07, fresh VMs, run back to back with Part B; yours goes here):

| Step | Time |
|---|---|
| 1. Machines (saved plan, apply) | 6 s; all three answer in maintenance mode after 12 s |
| 2. Generate secrets | under 1 s |
| 3. Generate configs | 1 s |
| 4. Hostname patches and validate | under 1 s |
| 5. Apply config to three nodes | under 1 s (the install and reboot follow in the background) |
| 6. Point talosctl, wait for etcd `Preparing` | 3 s |
| 7. Bootstrap | under 1 s |
| 8. Health (includes the install and reboot) | 70 s |
| **Steps 2 to 8 (to `health` passing)** | **74 s** |

Steps 9 and 10 take under 1 s. The earlier reference of about 4 minutes (and 233 s, from Task 5) was an upper
bound: it included the implementer's own delays. Seconds are the resolution of these timings, and it is one
run on one day, so differences of about 10 s between runs are noise.

*Your times:*

### What to remember

- Maintenance mode is the state before a config: `--insecure` works only there.
- `gen secrets` makes the root of trust; the same secrets file always gives the same cluster identity.
- `bootstrap` runs once per cluster, on one control plane node.
- `talosctl health` is the check that the cluster really formed; `get nodes` only shows what joined.
- The secrets, `talosconfig` and `kubeconfig` are plain files here. Delete the directory when the cluster is
  thrown away.

---

## Part B: the from-code build

### Goal

Build the same cluster from OpenTofu code, then compare it with Part A: step for step, and in the configs
the nodes really run. Part A's cluster is gone; this one is the `talos/` root's. It is thrown away at the end
of this record.

### Commands

`make up` does everything: it asks for `yes` twice (once for the machines, once for the cluster) and writes
the two client files. If you used the saved-plan form instead, run `make cluster-up` afterwards to write the
two files. Then the checks:

```
cd ~/Documents/projects/k8s/repo/orrery
make up
.tools/bin/talosctl --talosconfig "${HOME}/.local/state/orrery/talosconfig" health --wait-timeout 15m
.tools/bin/kubectl --kubeconfig "${HOME}/.local/state/orrery/kubeconfig" get nodes
```

`make up` is `make machines-up` (pre-flight, image, apply of `machines/`), then `make cluster-up` (apply of
`talos/`, then `talosconfig` and `kubeconfig` written to files, mode 600). The saved-plan form of both is in
[build.md](../docs/operations/build.md) sections 3 and 5; the timed run below used it, because a plan that is
reviewed before it is applied is the careful way.

Save the same configs from this cluster, then compare them with Part A's:

```
(
  umask 077
  mkdir -p -m 700 "${HOME}/.local/state/orrery/compare/b"
  for n in cp1:11 w1:21 w2:22; do
    .tools/bin/talosctl --talosconfig "${HOME}/.local/state/orrery/talosconfig" -n "10.231.0.${n#*:}" -e 10.231.0.11 \
      get machineconfig -o yaml > "${HOME}/.local/state/orrery/compare/b/orrery-${n%:*}.yaml"
  done
)
python3 -I scripts/compare_configs.py "${HOME}/.local/state/orrery/compare/a" "${HOME}/.local/state/orrery/compare/b"
```

Clean up with `make down` (or the saved-plan form in [teardown.md](../docs/operations/teardown.md)), then
`rm -rf "${HOME}/.local/state/orrery/compare"`: the saved configs hold the clusters' secrets.

Each resource in `talos/main.tf` is one step of Part A:

| OpenTofu resource | Part A step |
|---|---|
| `libvirt_network`, `libvirt_pool`, `libvirt_volume` (base and nodes), `libvirt_domain` in `machines/` | 1. The machines |
| `talos_machine_secrets.this` | 2. `talosctl gen secrets` |
| `data.talos_machine_configuration.controlplane` and `.worker` (with `patches/common.yaml`, `controlplane.yaml`, `worker.yaml`) | 3. `talosctl gen config` |
| the `HostnameConfig` patch in `talos_machine_configuration_apply.node[...]` | 4. The hostname patches |
| `talos_machine_configuration_apply.node["orrery-cp1"]`, `["orrery-w1"]`, `["orrery-w2"]` | 5. `talosctl apply-config --insecure`, one per node |
| `data.talos_client_configuration.this` (output `talosconfig`) | 6. Point talosctl at the cluster |
| `talos_machine_bootstrap.this` | 7. `talosctl bootstrap` |
| no resource: `talosctl health` is run by you | 8. Health |
| `talos_cluster_kubeconfig.this` (output `kubeconfig`) | 9. `talosctl kubeconfig` |

### Expected

`Plan: 10 to add` and `Apply complete! Resources: 10 added` for the machines, then `Plan: 6 to add` (plus
three `read` data sources) and `Apply complete! Resources: 6 added` for the cluster. Health ends as in Part A
step 8, and `get nodes` shows three `Ready` nodes (`orrery-cp1` as `control-plane`). The comparison prints one line per difference and ends with
`summary: 0 structural differences, 44 redacted value differs (3 nodes)` (exit 0). That line is the real one from
two from-code builds of 2026-12-07, compared with each other: it has the same structure as Part A against
Part B (different secrets, the same config). The 44 paths are 20 on `orrery-cp1` and 12 on each worker (every
path appears twice, once under each of the node's two config resources, `persistent` and `v1alpha1`), and each
is a token, a CA, the cluster ID or secret, the issuing CA, the etcd encryption secret or the service-account
private key. Nothing else differed. A capture with `-o json` into `.json` files works too: it parsed to the same
result as `-o yaml` (zero differences when compared), but a `spec` held as a string still needs PyYAML.

### What happened

*Fill in after your own run.* The implementer's run of 2026-12-07 went through with no failure and no retry:
the machines, then the cluster, then `health` passed on the first call. Nothing needed a manual wait, because
`talos_machine_bootstrap` retries until the node is ready.

### Time taken

The implementer's run, 2026-12-07, right after the Part A run above on the same machine, from fresh VMs, both
timed from the start of the secrets step (step 2 or `plan` of `talos/`) to `talosctl health` passing:

| Phase | Part A, by hand | Part B, from code |
|---|---|---|
| Machines (apply of the saved plan) | 6 s | 5 s |
| Secrets, configs, patches, apply to nodes, bootstrap (steps 2 to 7) | 4 s | 13 s (plan 2 s, reading it 2 s, apply 5 s, files 4 s) |
| Health, including the install and reboot | 70 s | 50 s |
| **End to end, to `health` passing** | **74 s** | **63 s** |

Part B was 11 s faster, but that is inside the noise of a single run each (the two health waits began at slightly different points of the node reboot). The honest
reading: both take about a minute; typing the commands by hand costs you reading and typing time that these
timings do not include. Your times:

### The configs the nodes really run

`scripts/compare_configs.py` is the tool that made this comparison. It reads each node's effective machine
config (`talosctl get machineconfig -o yaml`), expands the `spec` string into its documents, and prints one
line per difference: `<node> <path> <kind>`, the kind being `value differs`, `redacted value differs`,
`only in A` or `only in B`. It never prints a value of a redacted field: it hashes the two values in memory
and reports only whether they differ. A value is redacted when its key, in lower case, is one of `key`, `crt`,
`cert`, `token`, `secret`, `ca`, `id`, `privatekey`, `issuingca`, `clusterid`, `clustersecret`, `aescbc`,
`secretbox`, `secretboxencryptionsecret`, `bootstraptoken`, `encryptionkey` or `acceptedcas`, or ends in
`secret`, `token`, `key` or `ca`, or when it is a string over 40 characters that looks like base64. Names are
matched whole, so `localAPIServerPort` and `provider` are never masked. `/metadata/created` and
`/metadata/updated` are ignored unless you pass `--with-timestamps`. Exit 0 means no structural difference
(redacted differences alone do not count, because two clusters always have different secrets), 1 means a
structural difference, 2 a usage or input error.

In the reference run (2026-12-07), the diff was read by eye, node by node, before anything went into this
record. The expected differences (hostname form, ordering, install document) did not appear: **there is no
structural difference at all.** The reference run used a first version of the redaction (key-name substrings
instead of whole names, same idea); the tool above is the tested version.

- `HostnameConfig` is patched into both builds (Part A step 4, the `config_patches` of
  `talos_machine_configuration_apply.node`), so the hostname form is the same.
- Both builds produce the install settings as a `UnattendedInstallConfig` document with the same installer
  image and `diskSelector` (`talosctl` v1.14.7 and the provider's Talos SDK v1.14.0 write the same form).
- Documents come out in the same order, so there is no ordering difference.

The only differences:

| Where | Kind | Cause |
|---|---|---|
| `/metadata/created` and `/metadata/updated`, in both resources of every node (2 paths in each of the 2 resources of a node, so 4 per node) | timestamps (ignored by default) | the two clusters were created at different times |
| Redacted fields, 10 distinct paths on `orrery-cp1`, 6 on each worker (the tool lists each twice, once per config resource): `spec[0]/machine/token`, `spec[0]/machine/ca`, `spec[0]/cluster/token`, `spec[0]/cluster/etcd/ca` (control plane only), the `DiscoveryIdentityConfig` identity and secret, the API server and aggregator CA documents, the etcd encryption `providers` entry and the service-account issuer key (control plane only) | the values differ | each build ran its own `gen secrets`, so each cluster has its own certificates, tokens and keys. The redacted fields that stayed equal (`/metadata/id` and `spec[0]/machine/certSANs`) are names, not secrets. The record lists paths only. |

Everything else, from the Kubernetes version to the discovery, install and hostname documents and the
`orrery-w1` / `orrery-w2` differences (only the hostname and the node IP), was identical. So the code build
is the by-hand build, written down.

### What to remember

- By hand: use it to learn, once, and to debug (each command's output is the cluster talking to you). Never to
  repeat: you cannot review it, and a typo in step 5 or 7 is invisible afterwards.
- From code: use it every time after that. The plan shows what will change before it changes, the state
  remembers `bootstrap` ran (so it runs once), and a rebuild is the same commands again.
- Prove an equivalence by looking at the result, not the recipe: the configs the nodes run were identical
  except for secrets and time, which is a stronger statement than "the steps are the same".
- Both builds take about a minute from the secrets to a healthy cluster, once the VMs exist. The cost of
  by-hand is not time but repeatability.
- Redact before you diff and read the diff yourself: a secret in a diff is a secret in the record.
