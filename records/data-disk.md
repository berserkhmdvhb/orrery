# A data disk per node, mounted for Longhorn

Talos v1.14.7, three nodes on `orrery-net`, each with a second 40 GiB disk.

## Goal

Give every VM a disk of its own for Longhorn (a later task), so storage never competes with images and logs on
the system disk, and prove it survives `make stop` and `make start`.

## Expected

- Libvirt has `orrery-cp1-data`, `orrery-w1-data` and `orrery-w2-data`: plain thin qcow2 volumes, the second
  virtio disk (`vdb`) of each VM.
- Talos formats `vdb` as xfs and mounts it at `/var/mnt/longhorn`, as the user volume `longhorn`.
- A file written there is still there after a stop and a start.
- `make down` removes the three volumes with the rest.

## Commands

The selector, from `talos/patches/*.yaml`: `disk.dev_path == "/dev/vdb" && !system_disk`. `vdb` is the data disk
by construction (`machines/main.tf`); `!system_disk` makes sure that the install disk `vda` is never chosen,
even if the names change.

```
make up
for ip in 10.231.0.11 10.231.0.21 10.231.0.22; do
  .tools/bin/talosctl --talosconfig ~/.local/state/orrery/talosconfig -n $ip get volumestatus u-longhorn
done
```

Write a file from a privileged Pod (namespace label `pod-security.kubernetes.io/enforce=privileged`, hostPath
`/var/mnt/longhorn` on `orrery-w1`), delete the Pod and namespace, then `make stop`, `make start`, and read the
file back from a new Pod. Then `make down` and check `scripts/virt.sh vol-list --pool=orrery-pool` (see
[teardown](../docs/operations/teardown.md#verify)).

## What happened

- All three nodes: `u-longhorn`, type `partition`, phase `ready`, `/dev/vdb1`, 43 GB (40 GiB), xfs, mounted at
  `/var/mnt/longhorn`. After the start, the same.
- The file `orrery-probe.txt` (`survives-stop-start`) was read back after the start.
- A second plan of both roots said `No changes`.
- `make down`: 6 destroyed (talos), 13 destroyed (machines). No `-data` volume, the pool gone, `default` untouched.

### The host's view (a Pod's view is not proof)

A file that survives a restart does not prove it is on `vdb`: `/var/mnt/longhorn` is also a plain directory on the
system partition. So a second run wrote the probe from a hostPath Pod and then asked Talos itself:

```
talosctl -n 10.231.0.21 list -l /var/mnt/longhorn
talosctl -n 10.231.0.21 get mountstatus u-longhorn
talosctl -n 10.231.0.21 usage /var/mnt/longhorn   # the host's mount table, one line per filesystem
```

- `list`: `orrery-probe.txt`, 15 bytes, is on the host at `/var/mnt/longhorn`.
- `get mountstatus`: `SOURCE /dev/vdb1`, `TARGET /var/mnt/longhorn`, `xfs`.
- `usage`: `/dev/vdb1  42.88 GB  mounted on /var/mnt/longhorn`.
- Inside the Pod, `/proc/self/mountinfo` shows `/host ... xfs /dev/vdb1`, so the kubelet's bind carries the
  user-volume mount. No kubelet extra mount is needed for a hostPath Pod. (Longhorn's own Pods are Task 5's check.)

## Time taken

`make up` to three `Ready` nodes about 90 s; `make stop` 63 s; `make start` to three `Ready` nodes 60 s;
`make down` 8 s.

## What to remember

- Select by `disk.dev_path` and `!system_disk`, never by "any other disk".
- A partition volume leaves a little room for the partition table: 43 GB is the 40 GiB disk in decimal units.
- The control plane's disk stays unused while the control plane is tainted.
- A Pod created seconds after its namespace can fail on the missing `default` ServiceAccount: wait and retry.
