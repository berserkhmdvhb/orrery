# 05. Encrypted etcd snapshots, and recovery from them

## Goal

Take an encrypted snapshot of etcd, then recover the cluster from it twice: after a deletion on running nodes (drill A), and after every control plane lost its system disk (drill B). Pass marks: what the snapshot held is back, what was created after it is gone, every Application is Synced and Healthy with no hand step, the app's rows match, etcd has three members and none is a learner, no plaintext is left behind, and the data disks are untouched.

A GitOps cluster still needs etcd. Git holds the desired state; etcd holds everything the cluster made by itself: the Secrets generated in the cluster, CloudNativePG's credentials, Argo CD's own state (its Applications and their status), and Longhorn's volume objects. Without etcd you can rebuild the manifests from Git, but not those.

## Commands

From the repository root. The snapshots are encrypted with age, to a key that lives outside the repository.

```
make backup-keygen                        # the age key, ~/.config/orrery/backup-age.key, mode 600; never overwrites
make etcd-snapshot                        # snapshot, encrypt, remove the plaintext; prints the .db.age path
make etcd-recover SNAPSHOT_FILE=~/.local/state/orrery/etcd/<UTC time>.db.age
```

`make etcd-recover` asks you to type `yes` (`ORRERY_YES=1` answers it). It decrypts into `$XDG_RUNTIME_DIR`, resets EPHEMERAL (the /var partition, which holds etcd's data) on every control plane, runs `talosctl bootstrap --recover-from` on the first one only, and waits until etcd has three members and every Node is Ready. The machine config and the data disk stay.

Drill A: create the ConfigMap `etcd-drill-before` in `drill`, take a snapshot, then create `etcd-drill-after` and delete `etcd-drill-before`, and recover.

**Drill B: every control plane lost.** A tofu `-replace` of the machines' root volumes, a hard power-off and start, a tofu `-replace` of the Talos config applies, then the recovery. Each tofu run is wrapped so it cannot reach any cloud account.

```
export PATH="${PWD}/.tools/bin:${PATH}"
W() { CLOUDSDK_CONFIG="$(mktemp -d)" GOOGLE_APPLICATION_CREDENTIALS=/dev/null env -u GITHUB_TOKEN -u GH_TOKEN "$@"; }
make etcd-snapshot
# 1. new system disks, same data disks (read the plan first: 3 volumes, 3 domains, nothing else)
R=(); for n in orrery-cp1 orrery-cp2 orrery-cp3; do R+=(-replace="libvirt_volume.node[\"${n}\"]"); done
TF_VAR_image_file="$(scripts/image.sh)" W scripts/tofu.sh machines plan "${R[@]}"
TF_VAR_image_file="$(scripts/image.sh)" ORRERY_YES=1 W bash -c 'yes yes | scripts/tofu.sh machines apply "$@"' _ "${R[@]}"
# 2. the running VMs still hold the old disks: power off hard, then start
for n in orrery-cp1 orrery-cp2 orrery-cp3; do scripts/virt.sh destroy "${n}"; done
for n in orrery-cp1 orrery-cp2 orrery-cp3; do scripts/virt.sh start "${n}"; done
# each node answers in maintenance mode (no config yet):
talosctl --talosconfig ~/.local/state/orrery/talosconfig -n <node IP> -e <node IP> version --insecure
# 3. apply the Talos config again (bootstrap and secrets stay untouched: read the plan)
T=(); for n in orrery-cp1 orrery-cp2 orrery-cp3; do T+=(-replace="talos_machine_configuration_apply.node[\"${n}\"]"); done
W scripts/tofu.sh talos plan "${T[@]}"
ORRERY_YES=1 W bash -c 'yes yes | scripts/tofu.sh talos apply "$@"' _ "${T[@]}"
# 4. recover etcd from the snapshot
ORRERY_YES=1 make etcd-recover SNAPSHOT_FILE=~/.local/state/orrery/etcd/<UTC time>.db.age
make gitops-status
```

The runbook: [operate](../docs/operations/operate.md#back-up-and-recover-etcd) and [troubleshooting](../docs/operations/troubleshooting.md#a-replaced-system-disk-changed-nothing).

## Expected

- `make backup-keygen`: the key exists with mode 600.
- `make etcd-snapshot`: `✓ snapshot encrypted (mode 600), the plaintext removed`, then the path; the file starts with `age-encryption.org/v1`.
- Machines plan (drill B): 3 to add, 3 to change, 3 to destroy: the three root volumes and the three domains, no data volume.
- Talos plan: 3 to add, 0 to change, 3 to destroy, only the config-apply resources; no change to the bootstrap or the secrets.
- `make etcd-recover`: `etcd has 3 members, none a learner`, `every one of the 3 Nodes is Ready`, `the plaintext is removed`.
- After: the ConfigMap taken before the snapshot is back, the one created after it is gone, every Application Synced and Healthy, the app's rows unchanged, no `orrery-etcd.*` left in `$XDG_RUNTIME_DIR`.

## What happened

Times are UTC. Lab: three control planes, Talos v1.14.7, Kubernetes v1.36.7.

### Drill A: a deletion on running nodes

Baseline: 17 Applications Synced and Healthy, three etcd members, five Longhorn volumes attached and healthy, CloudNativePG `app-db` 2 of 2 healthy. The snapshot was 57507179 bytes encrypted (revision 86823, 1499 keys).

| Mark | Time | Note |
|---|---|---|
| T0 recover started | 20:26:49 | |
| T1 `make etcd-recover` exit 0 | 20:30:23 | 214 s |
| T2 every Application Synced and Healthy, stable | 20:36:12 | the first all-green poll (20:32:52) was stale |
| Time to recover, T2 - T0 | 9 min 23 s | 3 min 3 s to the first, unstable, all-green poll |

The request probe saw one window of 416 failed seconds, from 20:26:54 to 20:33:49 (about 6 min 56 s), starting 5 s after T0. The codes were 000 (curl 7, connect failed, and curl 28, timeout) and 503 (224 of the failed seconds). Nothing failed outside the window.

The ConfigMap `etcd-drill-before` was back and `etcd-drill-after` was gone. The row check was weak: the app's `items` table was empty (0 before, 0 after), and the data is on Longhorn anyway. That proved nothing about the data disks, so drill B writes rows first.

### Drill B: every control plane's system disk lost

Before the destruction: 100 rows written through the app's own `POST /api/v1/items` (no credentials), then the snapshot (revision 99477, 2383 keys), then the ConfigMap `etcd-drill-b-after`, then 100 more rows. The count was 200, but the snapshot knew only the first 100. Rows live on Longhorn, not in etcd, so all 200 must survive: a restore that rolled the data back would show 100.

Plan summaries. Machines: 3 to add, 3 to change, 3 to destroy (the root volumes replaced, the domains changed in place). Talos: 3 to add, 0 to change, 3 to destroy, only the config-apply resources, before the restart and again after it.

| Mark | Time |
|---|---|
| T0 machines apply started | 20:44:06 |
| Machines apply exit 0 ("3 added, 0 changed, 3 destroyed") | 20:44:12 |
| T0b hard power-off | 20:47:00 |
| Talos apply exit 0 ("3 added, 0 changed, 3 destroyed") | 20:49:38 |
| T1 `make etcd-recover` exit 0 | 20:53:11 |
| T2 every Application Synced and Healthy, stable | 20:59:45 |
| Time to recover, T2 - T0b | 12 min 45 s (T2 - T0: 15 min 39 s) |

The probe (second run, after the power-off) sampled 873 seconds and 647 failed, from 20:47:00 to 20:57:46 (about 10 min 46 s, nearly contiguous): 337 seconds with 000 (curl 28 or 7) and 311 with 503. Nothing failed outside the window.

After: `etcd-drill-before` present, `etcd-drill-b-after` gone, three members and none a learner, 200 rows, five Longhorn volumes with the same IDs as before (the data disks were not touched), eight replicas, five engines. `make capacity-check`: all requests fit with any one node down (17.5 GiB of requests against 19.1 GiB allocatable). The Talos plan never touched the bootstrap, and drill A's ConfigMap came back, so no new etcd was created.

**Review Focus 4: etcd older than the volumes.** The restored etcd described an older state than the volumes. Observed, all healed with no hand step:

- Longhorn, 20:55:39: three volumes `detaching` and `faulted`, four replicas and two engines in `error` (the restored etcd described the old attachment; the instance managers were restarting). 20:57:20: two `attached` and `degraded`, one `detached` and `unknown`. 20:59:00: all five `attached` and `healthy`.
- CloudNativePG, 20:57:20: the Cluster "Waiting for the instances to become active" (`app-db-1` PodInitializing). 20:59:00: healthy, 2 of 2.
- Argo CD at 20:57:20: `app`, `app-db`, `loki`, `monitoring`, `root` and `tempo` Progressing or Degraded, and Kyverno's admission Pods PodInitializing at 20:55. All healed by 20:59:45.

In drill A the same kind of transient showed in `app-db`, `loki`, `tempo`, `monitoring` and `root` at 20:34:32, and healed by itself too.

### Findings

- **A root-volume `-replace` under a running VM takes effect only at restart.** The new domain keeps the same disk path, so the domain plan became a no-op, and QEMU kept the unlinked old disk open: the nodes kept serving. Power the VM off and start it again (a hard power-off here, the data is being replaced anyway), then the node boots blank, in maintenance mode.
- **`make gitops-status` showed a stale all-green after a restore.** For about 4 minutes (20:51 to 20:54:43) every Application read Synced and Healthy, because the restored API serves the status stored in the snapshot. It then dropped to 11 or 12 of 17 (20:56:25, 20:58:05) before healing. Do not trust green until every Application's status was reconciled after the recovery (`status.reconciledAt` later than T1).
- **The data disk is not formatted by a fresh system disk.** Talos finds it by a selector, `disk.dev_path == "/dev/vdb" && !system_disk`, in a UserVolumeConfig named `longhorn` (`talos/patches/common.yaml`), and the config has no wipe option. A blank system disk therefore mounts the existing partition; the 200 rows and the volume IDs prove it.

## Time taken

Drill A: 9 min 23 s from the start of the recovery to every Application stable (the command itself 214 s). Drill B: 15 min 39 s from the machines apply to a stable cluster: the machines apply 6 s, 2 min 48 s to the power-off, 2 min 38 s from the power-off to the Talos apply's exit (the restart and the maintenance-mode wait included), 3 min 33 s from the Talos apply's exit to `make etcd-recover`'s exit, then 6 min 34 s to every Application stable. The snapshot takes about a second.

## What to remember

- Git is not a backup of the cluster: etcd holds the generated Secrets, the database credentials, Argo CD's state and Longhorn's objects. Snapshot it, encrypted, with the key kept off this computer too.
- Recovery restores the snapshot's moment: whatever the cluster made after it is gone. The data on Longhorn is not in etcd and is not rolled back.
- After a restore, Longhorn and CloudNativePG show faulted, degraded or waiting states for a few minutes, and heal alone. Wait; do not repair by hand.
- Green right after a recovery can be the snapshot's own status. Wait until every Application was reconciled after it.
- A `-replace` of a root volume under a running VM does nothing until the VM restarts. Replace, power off, start, re-apply the config, then recover.
- A table with rows written after the snapshot proves the data disks; an empty table proves nothing.
