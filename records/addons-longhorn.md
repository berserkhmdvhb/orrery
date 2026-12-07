# Longhorn: block storage on the data disks, installed by Argo CD

Talos v1.14.7, Kubernetes v1.36.7, Longhorn chart 1.13.0, Argo CD v3.6.3, two schedulable workers.

## Goal

Give Pods volumes that survive a Pod, a node restart and `make stop` / `make start`, using the 40 GiB data disk
of each worker ([the data disk record](data-disk.md)). Longhorn is installed by GitOps, so it is a file in this
repository, not a command. The record also covers its teardown, because a storage system that cannot be removed
cleanly is not finished.

## Expected

- `make gitops-up` ends with `longhorn` Synced and Healthy, next to `argocd`, `cilium-config` and `root`.
- `nodes.longhorn.io` shows both workers Ready and schedulable, with disk path `/var/mnt/longhorn`.
- A 1 GiB PVC gets 2 replicas on different workers; data survives `make stop` and `make start`.
- `make gitops-down` removes Longhorn completely: no namespace stuck Terminating and no `*.longhorn.io` CRD left.

## Files

- `gitops/apps/templates/longhorn.yaml`: the Application (chart `longhorn` 1.13.0 from `https://charts.longhorn.io`,
  values from this repository). The namespace `longhorn-system` is created with the label
  `pod-security.kubernetes.io/enforce: privileged`, because Longhorn's pods need host access. Server-side apply,
  because the CRDs are large. Three finalizers (see "The uninstall" below).
- `gitops/values/longhorn.yaml` and why:
  - `defaultSettings.defaultDataPath: /var/mnt/longhorn`: where Talos mounts the data disk.
  - `defaultSettings.defaultReplicaCount: 2` and `persistence.defaultClassReplicaCount: 2`: the two workers are the
    only schedulable nodes (the control plane is tainted). A third replica would have nowhere to go.
  - `persistence.defaultClass: true`: the StorageClass `longhorn` is the cluster default. The chart also makes a
    second, non-default class, `longhorn-static`.
  - `preUpgradeChecker.jobEnabled: false`: Longhorn's Argo CD install guide sets it.
  - memory requests (see "Memory").
- `gitops/apps/templates/projects.yaml`: the `platform` project may use `https://charts.longhorn.io` and the
  namespace `longhorn-system`.
- `scripts/gitops.sh`: `down` sets Longhorn's `deleting-confirmation-flag` and finishes the teardown (below).
- `addons/charts.lock`: the sha256 of the chart archive.
- Talos needs no change: the kubelet already mounts `/var/mnt` into its container, and the Talos v1.14 Longhorn
  guide uses no extra mount. (An `extraMounts` patch was tried and rejected: Talos v1.14 validates the kubelet as
  its own document, which has no `extraMounts`; `tests/talos-validate.bats` now runs `talosctl validate` over the
  patches so such a mistake fails in CI.)

## Commands

All from the repository root, with `make up` done.

```
GITOPS_REVISION=feat/longhorn make gitops-up
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n argocd get applications
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n longhorn-system get nodes.longhorn.io
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n longhorn-system get nodes.longhorn.io orrery-w1 \
  -o jsonpath='{range .status.diskStatus.*.conditions[*]}{.type}={.status}{"\n"}{end}'
talosctl --talosconfig ~/.local/state/orrery/talosconfig -n 10.231.0.21 usage /var/mnt/longhorn
```

Then a 1 GiB PVC in the namespace `lh-test` and a Pod that mounts it (image pinned by digest: the Kubernetes test
images' `busybox`), a file written with `head -c ... /dev/urandom`, its sha256 noted, and:

```
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n longhorn-system get volumes.longhorn.io,replicas.longhorn.io
make stop
make start
```

At the end: `make gitops-down`, `make down`, `scripts/status.sh --check`.

## What happened

- **Install.** `gitops-up` took 255 to 287 s over three runs, ending `every Application is Synced and Healthy`.
  Both workers: `Ready=True`, `Schedulable=True`, disk `/var/mnt/longhorn`, 42880466944 bytes. From the host,
  `usage /var/mnt/longhorn` shows `/dev/vdb1 42.88 GB`, and `list /var/mnt/longhorn/replicas` shows the replica
  directory, so the data is on the data disk and not on the system disk.
- **Volume.** The PVC was Bound at once; the volume was `attached`, with 2 replicas, on `orrery-w1` and
  `orrery-w2`. A new volume is `degraded` for a few seconds while the second replica is built.
- **Stop and start.** `make stop` took 134 s and 104 s, `make start` brought three Ready nodes in about 60 s, and
  the volume was `healthy` again, with the Pod running, 139 s and 118 s after the start. A 10 MiB random file
  written before the stop had the same sha256 after the start. (A first test with a file the Pod rewrote itself
  on every start proved nothing; write the file by hand, outside the Pod's command.)
- **Memory** (kubelet summary API, working set, MiB). First run, after two stop/start cycles: longhorn-manager
  154 and 140, instance-manager 136 and 129, each CSI sidecar 54 to 81; 730 and 716 in all on the two workers.
  Verification run on a fresh cluster: longhorn-manager 65 and 70, instance-manager 50 and 68, CSI sidecars
  4 to 43; 262 and 286 in all. The requests in the values come from the first (higher) run plus 25 %, so they are
  on the generous side. Nodes stayed under 3 GiB of about 5.9 GiB. Nothing runs on the control plane.
- **Resource knobs.** Chart 1.13.0 can set memory only for longhorn-manager, the global manager and the CSI
  sidecars (through the setting `systemManagedCSIComponentsResourceLimits`). It has no setting for longhorn-ui, the
  driver deployer, the instance manager or the engine image, so those run without requests or limits.

### The uninstall, and the bug found there

Removing Longhorn goes through Longhorn's own uninstall Job, a Helm `pre-delete` hook. Argo CD maps it to a
`PreDelete` hook and runs it before it deletes the Application's resources, **but only if the Application carries
the finalizers `pre-delete-finalizer.argocd.argoproj.io` and `.../cleanup`**. The Job also refuses to run unless
the setting `deleting-confirmation-flag` is `true`, which `gitops.sh down` now sets first.

The first teardown hung: `longhorn-system` stayed `Terminating`, with the condition
`failed calling webhook "validator.longhorn.io" ... service "longhorn-admission-webhook" not found`, and
finalizers `longhorn.io` on the node, engine image and backup target objects. No Job had run.

Cause, shown by the controller log of a second run: the controller adds the pre-delete finalizers by itself, but
the root Application re-applies the manifest of the `longhorn` Application, and that manifest listed only
`resources-finalizer`. So the finalizers flap: added, stripped, added. If root is deleted while they are missing,
Argo CD deletes Longhorn's manager and webhook Service without running the uninstall, and the webhook
configuration (failure policy `Fail`) then blocks everything. In the second run the finalizers happened to be
there, 2 s before the delete: the Job ran, and Longhorn removed its webhooks and objects (`Uninstallation
completed ... runtime=1m7s`).

Fix: the Application manifest lists the three finalizers itself, so root keeps them. `gitops.sh down` also
refuses, before changing anything, when they are missing; it bounds the namespace delete, prints the namespace
conditions and the finalizer-holding objects when it times out; and it deletes the `*.longhorn.io` CRDs at the end
(the chart marks them `helm.sh/resource-policy: keep`, so neither the Job nor Argo CD removes them).

Verification run with the fix: both Applications Synced for more than 5 minutes with no `OutOfSync` line for root
in the controller log; the three finalizers on `longhorn`; `gitops-down` in 112 s: flag patched, `PreDelete hook
resource: {batch Job longhorn-system longhorn-uninstall}`, the Job's pod started 1 s later and finished after
1m7s, `namespace "longhorn-system" deleted`, then the 28 CRDs; no namespace Terminating, no `*.longhorn.io` CRD
left. Then `make down` (8 s) and `scripts/status.sh --check` exit 0.

The Longhorn UI port-forward in [operate](../docs/operations/operate.md#longhorn-the-ui-and-volume-health) was not
exercised in these runs (only the `kubectl get` commands were).

## Time taken

`gitops-up` 255 to 287 s; volume healthy after a start 118 to 139 s; `gitops-down` 112 s; `make down` 8 s.

## What to remember

- A volume's replicas are the safety, not the Pod: 2 replicas on 2 workers means one worker can be down and the
  volume is `degraded`, not lost. With one worker down there is nowhere to rebuild, so it stays degraded.
- Never remove a finalizer first. Tear Longhorn down through its uninstall Job; only then are CRDs and namespace safe.
- Whatever an Application's controller adds to its own metadata, the parent that applies it can strip. Put the
  finalizers you need in the manifest.
- A restart test must write the data from outside the container's own start command, or it proves nothing.
- `make up` can return before the API server answers; `gitops-up` now waits for `/readyz`.
