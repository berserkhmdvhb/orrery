# Build the machines

The whole path in order, with these steps in their place: [end-to-end.md](end-to-end.md).

Needs [setup](setup.md) done. All commands run from the repository root:

```
cd ~/Documents/projects/k8s/repo/orrery
```

## 1. The image

```
make image-fetch
```

It asks the Talos Image Factory for the schematic (`image/schematic.yaml`), then downloads the qcow2 into
`~/.cache/orrery` and checks it against the pin. Two files pin it:

- `image/schematic.id`: the schematic ID the factory returned.
- `image/image.sha256`: the sha256 and file name of the qcow2.

*Expected:* the last line on stdout is the image path, for example
`~/.cache/orrery/talos-<schematic-id>-v1.14.7-metal-amd64.qcow2`. Notices go to stderr:
`==> downloading ...` the first time, `image.sh: reusing cached ...` afterwards, then `✓ image ready: ... (0s)`.

If you change the Talos version or the schematic, `make image-fetch` prints `image.sh: schematic ID changed from X
to Y` and `image.sh: pin changed from <old name> to <new name>`, then rewrites both pin files. Review and commit
them. A download that does not match an existing pin for the same name prints `sha256 mismatch` and exits 1.

## 2. The quick way

**Before the next `make up` (a lab built before 2026-12-14).** The OpenTofu resource names moved to the convention (`terraform_data.node_checks` is `terraform_data.this`, `libvirt_network.net` is `libvirt_network.this`, `libvirt_pool.pool` is `libvirt_pool.this`, `libvirt_domain.node` is `libvirt_domain.this`; in the talos root `talos_machine_configuration_apply.node` and `terraform_data.endpoint` too), with `moved` blocks in `machines/moved.tf` and `talos/moved.tf`. The first plan of each root shows these as "has moved to" and nothing else for them: no create, no destroy, no replace. A plan that creates or destroys any of them is wrong: stop and do not apply. The variable `cilium_inline` is now `cilium_inline_enabled` (default `true`).

```
make machines-up
```

It runs the pre-flight, then the image step, then the guard (the plan must not replace the network under running VMs), the plan's
summary line and orrery's own "apply this plan to the machines?" confirmation (`ORRERY_YES=1` answers it), then `tofu apply` of exactly that plan.
The Talos step that follows (`make cluster-up`) plans to a private file, prints one line per change (`+ create`, `~ update`, `- destroy`, `-/+ replace`, then the address; never a value) and a count, and asks orrery's own
"apply these N changes to talos (local)?"; type `yes` after reading them. Tofu itself never asks. An unattended run (an agent, a script) is `ORRERY_YES=1 make up`: no `yes |` pipe.

*Expected:* `══ machines up ══`, the `══ preflight ══` block (`✓ MemAvailable is 46 GiB, at least 37 GiB`, `✓ 10.231.0.0/16 is routed by nothing but orrery-br0`,
`✓ libvirt answers at qemu:///system`, `✓ 3 checks passed`), the image step, then `▶ .../scripts/tofu.sh machines apply`, `Plan: 13 to add, 0 to change, 0 to destroy.`, and
after `yes`, `Apply complete! Resources: 13 added` and `✓ the machines are up (6s)`. `make cluster-up` ends with `▶ chmod 600 ...talosconfig ...kubeconfig`,
`cluster.sh: ✓ wrote ...talosconfig and ...kubeconfig (mode 600)` then `==> waiting for the API and 3 Ready nodes (up to 300s)`, three `node/... condition met` lines and `✓ the cluster is up (131s)`: the check mark appears only when `/readyz` answers and all three nodes are Ready (`ORRERY_READY_TIMEOUT_SECONDS` changes the 300 s). Add `DRY_RUN=1` to see the `▶` lines without running them.

## 3. The careful way, with a saved plan

The plan is encrypted. Apply exactly what you reviewed.

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/preflight.sh
mkdir -p ~/.local/state/orrery/local
TF_VAR_image_file="$(scripts/image.sh)" scripts/tofu.sh machines plan -out="${HOME}/.local/state/orrery/local/machines.tfplan"
```

*Expected:* `Plan: 13 to add, 0 to change, 0 to destroy.` and `Saved the plan to: ...machines.tfplan`.

List what the plan will create:

```
cd ~/Documents/projects/k8s/repo/orrery
TF_VAR_image_file="$(scripts/image.sh)" scripts/tofu.sh machines show -json "${HOME}/.local/state/orrery/local/machines.tfplan" | tail -1 | python3 -I -c '
import json, sys
for rc in json.load(sys.stdin)["resource_changes"]:
    print(",".join(rc["change"]["actions"]), rc["address"], (rc["change"]["after"] or {}).get("name", ""))
'
```

*Expected:* thirteen lines starting with `create`: `terraform_data.this`, `libvirt_network.this`
(`orrery-net`), `libvirt_pool.this` (`orrery-pool`), `libvirt_volume.base`
(`orrery-talos-<id>-v1.14.7`), three `libvirt_volume.node[...]` (`orrery-cp1-disk`, `orrery-cp2-disk`,
`orrery-cp3-disk`), three `libvirt_volume.data[...]` (`orrery-cp1-data`, `orrery-cp2-data`, `orrery-cp3-data`) and three `libvirt_domain.this[...]` (`orrery-cp1`, `orrery-cp2`, `orrery-cp3`).

Check that every name starts with `orrery-` (this prints nothing when all is well):

```
cd ~/Documents/projects/k8s/repo/orrery
TF_VAR_image_file="$(scripts/image.sh)" scripts/tofu.sh machines show -json "${HOME}/.local/state/orrery/local/machines.tfplan" | tail -1 | python3 -I -c '
import json, sys
for rc in json.load(sys.stdin)["resource_changes"]:
    n = (rc["change"]["after"] or {}).get("name")
    if n and not n.startswith("orrery-"):
        print("BAD NAME", rc["address"], n)
'
```

Apply the saved plan, with the same `TF_VAR_image_file` as when you planned:

```
cd ~/Documents/projects/k8s/repo/orrery
TF_VAR_image_file="$(scripts/image.sh)" scripts/tofu.sh machines apply "${HOME}/.local/state/orrery/local/machines.tfplan"
TF_VAR_image_file="$(scripts/image.sh)" scripts/tofu.sh machines verify
```

*Expected:* `Apply complete! Resources: 13 added, 0 changed, 0 destroyed.` Then `✓ a second plan shows no changes (machines)`: `verify` is a second plan with the arguments of the first (here none beyond the plan file), and a change there is `✗ applied, but a second plan still shows changes` (troubleshooting). A different image path fails with
`Mismatch between input and plan variable value` (see [troubleshooting](troubleshooting.md)). A saved plan is
applied without asking for `yes`.

## 4. Verify

```
cd ~/Documents/projects/k8s/repo/orrery
make status
```

*Expected:* `orrery-cp1`, `orrery-cp2` and `orrery-cp3`, all `running`.

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/virt.sh net-dumpxml orrery-net
```

*Expected:* `<forward mode='nat'/>`, `<bridge name='orrery-br0' .../>`, address `10.231.0.1` prefix
`16` (netmask `255.255.0.0`), a DHCP range `10.231.0.100` to `10.231.0.199`, and five `<host>` entries, one per slot of the address plan `network/hosts.json` (the network never depends on which nodes exist: libvirt replaces a network whose DHCP reservations change, which cuts every running VM off; `machines-up` refuses such a plan while VMs run) (MACs
`52:54:00:0e:00:11`, `:12`, `:13`, `:21`, `:22`; IPs `10.231.0.11`, `.12`, `.13`, `.21`, `.22`).

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/virt.sh net-dhcp-leases orrery-net
```

*Expected:* a lease for each node on its fixed IP, a few seconds after boot.

Ask each node for its version. A fresh Talos node is in maintenance mode, so use `--insecure` and no real
talosconfig:

```
cd ~/Documents/projects/k8s/repo/orrery
for ip in 10.231.0.11 10.231.0.12 10.231.0.13; do
  .tools/bin/talosctl --talosconfig /dev/null version --insecure -n "${ip}" -e "${ip}"
done
```

*Expected:* each prints a Server section with `Tag: v1.14.7`, within about 10 s of boot. The client section
above it is the local `talosctl`. Before the node has booted you get a connection error: wait and retry.

A second plan finds nothing to do:

```
cd ~/Documents/projects/k8s/repo/orrery
TF_VAR_image_file="$(scripts/image.sh)" scripts/tofu.sh machines plan -detailed-exitcode
echo $?
```

*Expected:* `No changes. Your infrastructure matches the configuration.` and exit 0. (Exit 2 means changes;
1 means an error.)

The state is encrypted, so it has no readable resources:

```
python3 -I -c 'import json, os; print(sorted(json.load(open(os.path.expanduser("~/.local/state/orrery/local/machines.tfstate")))))'
stat -c '%a %n' ~/.local/state/orrery/local ~/.local/state/orrery/local/*
```

*Expected:* `['encrypted_data', 'encryption_version', 'lineage', 'meta', 'serial']` with no `resources` key; the
directory is `700` and the files `600`.

## 5. From code: the Talos cluster

Needs the three VMs from sections 2 to 4 (or run `make up`, which does sections 2 and 5 in one go). The
`talos/` root mirrors the by-hand build ([Part A](../../records/0001-build-by-hand-then-from-code.md); the step-for-step table and the config comparison are in [Part B](../../records/0001-build-by-hand-then-from-code.md#part-b-the-from-code-build)): secrets,
configs, one apply per node, bootstrap, kubeconfig.

```
cd ~/Documents/projects/k8s/repo/orrery
make cluster-up
```

OpenTofu shows the plan and asks you to type `yes`. *Expected:* `Plan: 7 to add, 0 to change, 0 to destroy.`,
then `Apply complete! Resources: 7 added`, then the line `wrote ...talosconfig and ...kubeconfig (mode 600)`.
The two files are written through a file, never to the terminal, into `~/.local/state/orrery/local/`:

- `talosconfig`: the `talosctl` client credentials, the three control plane IPs as endpoints (never the VIP: it needs etcd and the API server healthy, and `talosctl` is what repairs them) and the default node `10.231.0.11` already set.
- `kubeconfig`: the Kubernetes API credentials.

Both are mode 600. They are outputs of the state, so `make cluster-up` writes them again, with the same
content, whenever you run it. The apply takes seconds, but the nodes then install Talos to disk and reboot
(about 2 minutes), so wait for the health check:

```
cd ~/Documents/projects/k8s/repo/orrery
.tools/bin/talosctl --talosconfig "${HOME}/.local/state/orrery/local/talosconfig" health --wait-timeout 10m
.tools/bin/kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" get nodes
stat -c '%a %n' ~/.local/state/orrery/local/talosconfig ~/.local/state/orrery/local/kubeconfig
```

*Expected:* the same checks as Part A step 8 (`waiting for all k8s nodes to report schedulable: OK` last), three
nodes `Ready` (all three as `control-plane`), and mode `600` twice. Transient
`connection refused` lines while the cluster forms are normal. Run only after `bootstrap`: the root never runs
it twice (it is a resource in the state).

### The careful way, with a saved plan

The talos root needs no image path. Plan, read the addresses, then apply that plan:

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/tofu.sh talos plan -out="${HOME}/.local/state/orrery/local/talos.tfplan"
scripts/tofu.sh talos show -json "${HOME}/.local/state/orrery/local/talos.tfplan" | tail -1 | python3 -I -c '
import json, sys
for rc in json.load(sys.stdin)["resource_changes"]:
    print(",".join(rc["change"]["actions"]), rc["address"], (rc["change"]["after"] or {}).get("node", ""))
'
```

*Expected:* `Plan: 7 to add`, and seven `create` lines: `talos_machine_secrets.this`,
`talos_machine_configuration_apply.this[...]` for `orrery-cp1` (`10.231.0.11`), `orrery-cp2` (`10.231.0.12`) and
`orrery-cp3` (`10.231.0.13`), `talos_machine_bootstrap.this` (`10.231.0.11`) and `talos_cluster_kubeconfig.this`
(`10.231.0.11`), `terraform_data.this`, plus three `read` lines for the data sources (the two machine configs and the client
config). Apply, then write the two files the way `make cluster-up` does:

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/tofu.sh talos apply "${HOME}/.local/state/orrery/local/talos.tfplan"
scripts/tofu.sh talos verify
rm -f "${HOME}/.local/state/orrery/local/talos.tfplan"
(umask 077; scripts/tofu.sh talos output -raw talosconfig > "${HOME}/.local/state/orrery/local/talosconfig"; scripts/tofu.sh talos output -raw kubeconfig > "${HOME}/.local/state/orrery/local/kubeconfig")
```

Never run `tofu output` without `-raw` and a file: the outputs are the credentials.

A second plan finds nothing to do, in both roots:

```
cd ~/Documents/projects/k8s/repo/orrery
TF_VAR_image_file="$(scripts/image.sh)" scripts/tofu.sh machines plan -detailed-exitcode
scripts/tofu.sh talos plan -detailed-exitcode
```

*Expected:* `No changes.` twice. The talos state is encrypted like the machines state and holds the cluster
secrets: keep it with the passphrase.

## 6. The network: Cilium comes with `make up`

The control plane config carries the network. `talos/patches/controlplane.yaml` deletes Talos's default Flannel
document (`KubeFlannelCNIConfig`, `$patch: delete`) and turns kube-proxy off (`KubeProxyConfig`,
`enabled: false`); `talos/main.tf` adds `talos/manifests/cilium.yaml` as one `KubeInlineManifestConfig`
document named `cilium`. Talos applies it once the API is up, so `make up` ends with three `Ready` nodes and
no manual step. The render is the Gateway API CRDs first, then Cilium 1.20.5 from `addons/cilium`.

The Pod CIDR is `10.231.128.0/17`, set once in the file `pod-cidr`. The libvirt network is `10.231.0.0/16`, so the Pod
CIDR lies inside it; nodes, DHCP and the LoadBalancer pool stay in `10.231.0.0/24`. `talos/main.tf` puts the
file's value in the control plane's `KubeNetworkConfig` document, `machines/` checks that it is inside the
network, and a test checks that Cilium's `ipv4NativeRoutingCIDR` is the same value. Change it only with a full rebuild.

```
cd ~/Documents/projects/k8s/repo/orrery
make up
.tools/bin/kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" get nodes
```

*Expected:* the nodes are `NotReady` for the first seconds after they register, then `Ready` about 2 minutes
after `make up` started (measured: 117 s). No `kube-proxy` Pod exists, ever. The `cluster-up` plan is long
because it prints the whole manifest in the control plane's `config_patches`; the machine config itself stays
`(sensitive value)`.

Change Cilium by editing `addons/cilium/values.yaml` (or the pinned version in `addons/cilium/Chart.yaml`),
then render, review the diff and commit it. Talos only creates missing inline resources: it never updates
or deletes them, so a live cluster takes the change with `helm upgrade` or `talosctl upgrade-k8s` (the
GitOps step later takes this over).

```
cd ~/Documents/projects/k8s/repo/orrery
make addons-lock        # only after a version change: appends the new sha256 lines
make cilium-render
git diff --stat talos/manifests/cilium.yaml
make cilium-check addons-verify
```

A cluster that Talos built from the inline manifest has no Helm release, so `helm upgrade` has nothing to upgrade. The path that works is
`talosctl upgrade-k8s` at the Kubernetes version the cluster already runs: it syncs the bootstrap manifests (Cilium included) by server-side
apply, and `--dry-run` first shows the diff. `make k8s-upgrade` skips a cluster already at VERSION, so call it directly:

```
.tools/bin/talosctl --talosconfig "${HOME}/.local/state/orrery/local/talosconfig" -n 10.231.0.11 -e 10.231.0.11 \
  upgrade-k8s --from v1.36.7 --to v1.36.7 --dry-run
```

*Expected:* only the Cilium objects you changed show a diff (`< unchanged` for the rest). Run it again without `--dry-run`: the Cilium
DaemonSet rolls (`rollOutCiliumPods`), a few seconds of network blip per node, no reboot. Seen live on 2026-12-08 for the memory requests
(records/0003-upgrades.md).

*Expected:* `✓ wrote talos/manifests/cilium.yaml (9s)`, then `✓ talos/manifests/cilium.yaml is up to date`
and one `✓ <chart> <version> matches the lock` per chart, ending `✓ 8 checks passed (7s)`. These need the network, so CI runs them (job `Add-ons`), not
`make check`.

To build a cluster **without** a network, for the by-hand lesson in
[the Cilium record](../../records/addons-cilium.md), leave the manifest out:

```
cd ~/Documents/projects/k8s/repo/orrery
TF_VAR_cilium_inline_enabled=false make up
```

*Expected:* three nodes that stay `NotReady`, see [troubleshooting](troubleshooting.md#nodes-stay-notready-no-cni).

## 7. The data disk: one per node, for Longhorn

Each node has a second disk, `vdb`: a plain thin qcow2 volume `orrery-<node>-data` of 40 GiB (`data_disk_gib` in
`nodes.json`), not an overlay on the base image. `machines/main.tf` attaches it as the second virtio file disk.
Both role patches in `talos/patches/` carry a `UserVolumeConfig` named `longhorn` (xfs). Its selector is
`disk.dev_path == "/dev/vdb" && !system_disk`: only the second disk, and never the one Talos is installed on.
Talos partitions and formats it on the first boot and mounts it at `/var/mnt/longhorn`. Every node is a control plane that also
runs workloads (its NoSchedule taint is removed), so Longhorn uses all three disks (section 8).

```
cd ~/Documents/projects/k8s/repo/orrery
.tools/bin/talosctl --talosconfig "${HOME}/.local/state/orrery/local/talosconfig" -n 10.231.0.21 get volumestatus u-longhorn
```

*Expected:* `PHASE` `ready`, `MOUNTED` (see [operate](operate.md#the-data-volume)).

## 8. Argo CD: installed once, then self-managed

Needs the cluster from `make up` and the deploy key (see [setup](setup.md#5-the-argo-cd-deploy-key)).

```
cd ~/Documents/projects/k8s/repo/orrery
make gitops-up
```

What it does, in order: refuses without the key file or if its mode is not 600, and refuses a Grafana password file whose mode is not 600 (naming it), creating that file first when it is missing (see [Monitoring](#monitoring-arrives-through-make-gitops-up)); pulls the chart archive and checks it against `addons/charts.lock` (a mismatch stops everything before any
apply); when the Deployment `kube-system/coredns` does not exist (a fresh cluster: Talos no longer creates CoreDNS), applies `gitops/coredns/` server-side with the field manager `argocd-controller` and waits up to `ORRERY_GITOPS_DNS_TIMEOUT_SECONDS` seconds (default 120) for a ready `kube-dns` endpoint, printing `bootstrapped CoreDNS` (why: Argo CD's repo-server cannot resolve github.com without DNS, so Argo CD could never deploy CoreDNS; when the Deployment exists this step does and prints nothing); installs Argo CD with
`helm template | kubectl apply --server-side` (the chart version is read from `gitops/apps/templates/argocd.yaml`,
the values from `gitops/values/argocd.yaml`); creates the repository Secret `repo-orrery` from the key file
through stdin (applied server-side, so the key is not copied into a last-applied annotation); applies the
AppProjects `platform` and `default` (`gitops/apps/templates/projects.yaml`: `platform` may deploy only from this
repository and the Argo CD chart repository, into the listed namespaces; `default` allows nothing); applies the root Application; waits up to `ORRERY_GITOPS_TIMEOUT_SECONDS` seconds (default 1200) until every
Application is Synced and Healthy, and names any that is not.

The root Application creates the others in sync waves, and each wave must be Healthy before the next is created (Argo CD's `argoproj.io_Application` health check is set in
`gitops/values/argocd.yaml`; without it the waves order nothing): `coredns` is wave -2 (deleted last: Argo CD needs DNS to reach its repo-server); `longhorn` is wave -1; `argocd`, `cilium-config`, `monitoring`, `loki`, `tempo`, `otel-agent`, `otel-cluster`, `cert-manager`, `gateway`, `openbao`, `cnpg`, `kyverno` and `external-secrets` are wave 0; `monitors`, `policies`, `barman-cloud` and `velero` are wave 1; `app-db` is wave 2 and `app` wave 3.
An ExternalSecret and a SecretStore are always `Healthy` to Argo CD: one that cannot read must not hold back later waves, so look at
`kubectl get externalsecrets -A`. A failed sync of root is tried again 10 times with backoff (5 times without that setting); `make gitops-up` brings it to a running cluster.
So `gitops-up` takes longer than it did when everything started at once: measured on 2026-12-08 with the monitoring and logging add-ons only, 286 s and 217 s for two builds on the same cluster (the first has to pull the images); with every add-on and the app, a fresh cluster needs about 13 minutes, see [end-to-end.md](end-to-end.md#4-gitops). In the first, `longhorn` turned Healthy 52 s after root was created, the wave-0 Applications were created in the same second, and `monitors` was created at the second `loki` (the slowest of wave 0) turned Healthy, 3 min 15 s later. Allow the whole `ORRERY_GITOPS_TIMEOUT_SECONDS` of 1200 s on a first build.

*Expected:* `gitops.sh: ✓ every Application is Synced and Healthy`, then `✓ Argo CD is up and every Application is Synced and Healthy (8s)`, with a `▶ kubectl ... apply --server-side ...` line for each
command that changed the cluster (the repository Secret goes in by stdin, so no key is in a printed line); on a first build allow about 13 minutes (the wait is 20), see
[troubleshooting](troubleshooting.md#monitoring-stays-degraded-storage-class-longhorn-does-not-exist); `make gitops-status` lists the 22 Applications of [end-to-end.md, section 4](end-to-end.md#4-gitops). There is no Helm release: `helm list -A` shows nothing for Argo CD, because Argo CD owns its
own objects after the first sync, and a `helm upgrade` would fight it.

The repository URL contains the owner's login, so no tracked file has it: `gitops-up` reads `git remote get-url
origin`, turns it into `git@github.com:<owner>/<repo>.git` and passes it to the root Application as a Helm
parameter. To make Argo CD follow a branch instead of `main`, push the branch and set the revision:

```
make gitops-up REVISION=feat/my-branch
```

With the [deletion guard](deletion-guard.md) on the cluster, merge `main` into the branch and into your checkout first: a run without
the guard's commit would remove the protected labels, which is refused.

The address pool for LoadBalancer Services (`10.231.0.200` to `10.231.0.239`) and the layer 2 announcement
policy come from `gitops/cilium-config/`, applied by the `cilium-config` Application.

CoreDNS is in `gitops/coredns/`, applied by the `coredns` Application (three replicas, one per node, a hard spread: `kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide`). On a first build `make gitops-up` creates it before Argo CD (the step above), because Talos does not (`KubeCoreDNSConfig` `enabled: false` in `talos/patches/controlplane.yaml`) and Argo CD needs DNS to reach the repository; on the cluster that Talos built before this change, Talos had created it and Argo CD adopted the live objects. Change the Corefile or the replicas in Git, not with `kubectl edit`: Argo CD puts it back.

### Longhorn arrives through `make gitops-up`

There is no separate step: the `longhorn` Application (`gitops/apps/templates/longhorn.yaml`, chart `longhorn` 1.13.0
from `https://charts.longhorn.io`, values in `gitops/values/longhorn.yaml`) is one of the root's children, so
`make gitops-up` installs it and waits until it is Synced and Healthy. The chart archive is checked against
`addons/charts.lock` (`make addons-verify`). The namespace `longhorn-system` is created with the label
`pod-security.kubernetes.io/enforce: privileged`. Volumes keep 2 replicas and the StorageClass `longhorn` is the default.

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n longhorn-system get nodes.longhorn.io
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get storageclass
```

*Expected:* the three nodes listed as `Ready` and `true` under ALLOWSCHEDULING; `longhorn (default)` in the classes.

### Monitoring arrives through `make gitops-up`

Also no separate step. The `monitoring` Application (`gitops/apps/templates/monitoring.yaml`, chart `kube-prometheus-stack`
from `https://prometheus-community.github.io/helm-charts`, values in `gitops/values/monitoring.yaml`) installs Prometheus,
Alertmanager, Grafana, the operator, kube-state-metrics and node-exporter into the namespace `monitoring`, which is labelled
`pod-security.kubernetes.io/enforce: privileged` (node-exporter needs the host network and paths). The `monitors` Application
(`gitops/monitors/`) adds the PodMonitors for Cilium and the ServiceMonitor for Longhorn once the chart's CRDs exist; its first
sync may fail and retry (every 30 s, up to 10 times), which is normal.

**The Grafana password file.** The password lives in OpenBao ([the lab's own Secrets](openbao.md#the-labs-own-secrets));
`~/.config/orrery/grafana-admin-password` is your copy. When OpenBao, the live Secret and the file all have none, `make gitops-up`
makes one (32 random bytes, base64, mode 600) in the file and writes it into OpenBao, printing only the path. If the file exists
with another mode, `gitops-up` stops and names it:

```
chmod 600 ~/.config/orrery/grafana-admin-password
```

External Secrets makes the Secret `grafana-admin` in `monitoring` from OpenBao; Grafana waits for it. Back the file up like the
other secret files. To set a new password, [change the value](openbao.md#change-one-value).

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring get pods
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring get pvc
```

*Expected:* Prometheus, Alertmanager, Grafana, the operator and kube-state-metrics Pods `Running`, one node-exporter per node, and
one 5 Gi PVC of the `longhorn` class, `Bound`. Prometheus keeps 2 days of data (and at most 4 GiB). Where to look at it:
[operate.md](operate.md#monitoring-grafana-prometheus-and-alertmanager).

### Logs and traces arrive through `make gitops-up`

Also no separate step. Four Applications (`gitops/apps/templates/otel-agent.yaml`, `otel-cluster.yaml`, `loki.yaml`, `tempo.yaml`, values
in `gitops/values/`) install into `monitoring`: the OpenTelemetry Collector twice (chart `opentelemetry-collector` from
`https://open-telemetry.github.io/opentelemetry-helm-charts`: a DaemonSet `otel-agent` and a one-replica Deployment `otel-cluster`),
Loki and Tempo (charts from `https://grafana-community.github.io/helm-charts`). Talos sends its service logs and kernel log to the agent on
the same node through `talos/patches/logging.yaml` (both roles), so `make up` configures that too. Check:

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring get pods,pvc
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd get applications
```

*Expected:* one `otel-agent-agent` Pod per node (three, the control plane included), `otel-cluster`, `loki-0` and `tempo-0` `Running`,
two more 5 Gi `longhorn` PVCs `Bound` (`storage-loki-0`, `storage-tempo-0`), and every Application `Synced` `Healthy`.
`make gitops-lint` also validates each collector config with the pinned `otelcol-contrib` and `otelcol-k8s` binaries (`make tools`
installs them), so a wrong component name fails the PR check instead of crash-looping the Pod. Where to look:
[operate.md](operate.md#logs-events-and-traces-loki-tempo-and-grafana).

### Database backups need a file before `make gitops-up` (owner, once)

The database archives its WAL and takes a daily base backup to a Cloudflare R2 bucket, through the Barman Cloud plugin
(`gitops/apps/templates/barman-cloud.yaml`). The bucket and its credentials are not in Git: `gitops-up` reads
`~/.config/orrery/backup-s3.env` (mode 600, lines `S3_ENDPOINT=https://<account id>.r2.cloudflarestorage.com`, `S3_BUCKET=...`,
`S3_ACCESS_KEY_ID=...`, `S3_SECRET_ACCESS_KEY=...`; read as text, never run), writes the keys into OpenBao when it has none, and makes
the ObjectStore `app-db-r2` in namespace `app` after the plugin's CRD exists. External Secrets makes the Secret `app-db-backup-s3`. Create the file **before** `make gitops-up` on a fresh build:
the Cluster `app-db` names that ObjectStore, so without it `gitops-up` prints `⚠ ... WAL archiving will fail until the file exists` and
WAL piles up in `pg_wal` until the alert `DatabaseWalArchivingFailing` fires ([troubleshooting.md](troubleshooting.md#wal-archiving-fails-the-objectstore-or-its-secret-is-missing)).
The bucket and token steps are in [operate.md](operate.md#back-up-and-restore-the-database-cloudflare-r2).


## 8b. OVHcloud: the machines and the cluster (step 7)

Needs [the owner's setup](setup.md#7-ovhcloud-the-account-the-project-and-the-two-files-owner-once-step-7) (both files, mode 600) and `make tools`. The local path above is untouched. Live checks are pending: the commands are built and tested against stubs only.

```
chmod 600 ~/.config/orrery/ovh-openstack.env ~/.config/orrery/ovh.env
ORRERY_ENV=ovh make ovh-image
ORRERY_ENV=ovh make ovh-allowlist-check   # once, before the first servers (see below)
ORRERY_ENV=ovh make machines-up
ORRERY_ENV=ovh make up
ORRERY_ENV=ovh make gitops-up
ORRERY_ENV=ovh make ca-export
ORRERY_ENV=ovh make probe-run DURATION_SECONDS=60
```

- `make ovh-image` downloads the factory image (about 226 MiB), checks its sha256, uploads it as a private image and prints `orrery-talos-v1.14.7-<12 hex> <image ID>`; a second run prints `reusing` and uploads nothing. `make machines-up` runs it itself, so this step is only for a first look.
- `make ovh-allowlist-check` is the first stage of the first build, and it makes no server. The servers have no public address: the load balancer's listeners, each limited to your `OWNER_CIDRS`, are the only way in. So the first build proves that OVHcloud enforces that limit before any server exists. The script runs the preflight, asks you to type `yes`, and applies the network, router, load balancer, floating IP and listeners with no servers. It then tries every listener port from this computer (6443, 80, 443, 50001, 50002, 50003): each must answer (connect or be refused). It limits the listeners to `192.0.2.1/32`, an address that is not yours: every port must now stay silent for 5 seconds. It puts your real addresses back, even when something failed on the way, and every port must answer again. *Expected:* a `✓` line per port and phase, then `the load balancer enforces the allow-list`. If a port answers under `192.0.2.1/32`, the script exits 1 with `OVHcloud does not enforce the load balancer's allow-list: do not create servers.`: stop there ([troubleshooting.md](troubleshooting.md#ovh-allow-list-check-a-port-answered-under-19202132)). It never prints the floating IP.
- `make machines-up` runs the preflight (`✓` lines), plans, asks you to type `yes`, applies the `ovh/` root (network, three servers with one private port each, load balancer, floating IP, the `orrery-private` group) and writes `endpoints.json` into `~/.local/state/orrery/ovh/` without printing it. Billing for the servers starts here. The first apply after `ovh-allowlist-check` only adds the servers, their ports, their volumes and the load balancer members.
- **Before the first plan after 2026-12-14 (an ovh environment built earlier):** every resource of the `ovh/` root was renamed to `this` (`ovh/moved.tf` holds the 18 moves), and the variables are now `security_group_enabled` and `servers_enabled`. The first plan must show these as "has moved to" and nothing else for them; a plan that creates or destroys one of them is wrong, so stop and do not apply. `ORRERY_OVH_SECURITY_GROUP_ENABLED` and the make targets did not change.
- `ORRERY_OVH_SECURITY_GROUP_ENABLED=1|0` (default `1`), for example `ORRERY_OVH_SECURITY_GROUP_ENABLED=0 ORRERY_ENV=ovh make machines-up`. 1: the `orrery-private` group and its two rules go on every port. 0: no group is made and the ports get the project's default group. Use `0` when the project's security group quota has no room (the preflight says so). Use the same value on every `ovh` command of one build; any other value exits 2. The laptop never reads it.
- `make up` is `machines-up` then `cluster-up`: the `talos/` root renders the ovh machine configs from `endpoints.json`, applies them and writes `talosconfig` and `kubeconfig` into `~/.local/state/orrery/ovh/`. The nodes have no public address, so every Talos call goes through the load balancer: `<floating IP>:50001` reaches the first node, `:50002` the second, `:50003` the third. The load balancer member of a node in maintenance mode shows OFFLINE until its configuration is applied (health monitors), which is expected on the first build ([troubleshooting.md](troubleshooting.md#ovh-a-load-balancer-member-is-offline-while-its-node-is-in-maintenance-mode)).
- `make gitops-up` installs Argo CD with `env=ovh` in the root Application; *Expected:* every Application Synced and Healthy (not yet run live).
- `make probe-run` goes through the load balancer's floating IP, port 443, and never prints the address.

Details of what each does: [scripts.md, the ovh root](scripts.md#the-ovh-root-and-its-scripts-ovhcloud-step-7-being-built) and [the add-ons on ovh](scripts.md#the-add-ons-and-the-app-on-ovh-ovhcloud-step-7-being-built).
