# Operate day to day

```
cd ~/Documents/projects/k8s/repo/orrery
```

## Stop the nodes

```
make stop
```

It asks each running node to shut down, then waits `ORRERY_STOP_TIMEOUT` seconds (default 60). Any node
still running is powered off hard, with a warning. A Talos node in maintenance mode ignores ACPI, so expect
the forced power-off. With a configured, healthy cluster (one run, Talos v1.14.7), all three nodes were still running 60 s after the request and were forced off, and `make stop` took about 3 min 20 s in total. Why is not known yet: it may be a slow graceful shutdown rather than an ignored request. After `make start`, `talosctl health` passed in about 60 s, and all three nodes were `Ready`.

*Expected:* `orrery-cp1 did not shut down in 60s; forcing power off ...` for each node, then `stop: orrery-cp1
is off` and so on, in about a minute. Nodes already off print `stop: ... is already off`. Exit 1 if a node is
still running.

For a faster stop: `ORRERY_STOP_TIMEOUT=10 make stop`.

## Start the nodes

```
make start
```

It starts only the nodes that are not running, and runs the pre-flight only if one needs starting.

*Expected:* `start: <node> is already running` for running nodes. Otherwise the pre-flight passes silently and
the other nodes start. If everything runs already, it exits 0 with no pre-flight. Allow about 10 s before
`talosctl` answers.

## Status

```
make status
```

*Expected:* the `orrery-` lines of `list --all`, or `no orrery- domains`.

More detail:

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/virt.sh dominfo orrery-cp1
scripts/virt.sh domstate orrery-cp1
scripts/virt.sh net-dhcp-leases orrery-net
```

## The console

```
virt-viewer --connect qemu:///system orrery-cp1

Until you log in again after joining the libvirt group, run it as `sg libvirt -c "virt-viewer --connect qemu:///system orrery-cp1"`.
```

*Expected:* a window with the Talos dashboard. The console listens on 127.0.0.1 only. Keys:

- F1 Summary (state, IP, services)
- F2 Monitor
- F3 Network Config
- F4 Resources
- `/` filters the log (for example `/` then `virtio`)

## Screenshots without a window

`virt.sh` refuses a file argument, so this uses virsh directly, on an `orrery-` domain:

```
cd ~/Documents/projects/k8s/repo/orrery
sg libvirt -c "virsh -c qemu:///system screenshot orrery-cp1 ${HOME}/.local/state/orrery/cp1.png"
sg libvirt -c "virsh -c qemu:///system send-key orrery-cp1 KEY_F2"
sg libvirt -c "virsh -c qemu:///system screenshot orrery-cp1 ${HOME}/.local/state/orrery/cp1-f2.png"
```

*Expected:* `Screenshot saved to ...cp1.png, with type of image/png`. The file is a PNG whatever the name. Screenshots go to `~/.local/state/orrery`, outside the repository; open one with `xdg-open "${HOME}/.local/state/orrery/cp1.png"`. Switch
tabs with `KEY_F1` to `KEY_F4`. Delete them when done.

## Recreate one node's disk

This gives a node a clean disk on the base image. Plan the replacement and read it:

```
cd ~/Documents/projects/k8s/repo/orrery
TF_VAR_image_path="$(scripts/image.sh)" scripts/tofu.sh machines plan -replace='libvirt_volume.node["orrery-cp1"]' -out="${HOME}/.local/state/orrery/machines.tfplan"
```

*Expected:* the volume `orrery-cp1-disk` is replaced, and the domain `orrery-cp1` with it (it uses the
volume's path). Nothing else changes. Then apply with the same image path:

```
cd ~/Documents/projects/k8s/repo/orrery
TF_VAR_image_path="$(scripts/image.sh)" scripts/tofu.sh machines apply "${HOME}/.local/state/orrery/machines.tfplan"
rm -f "${HOME}/.local/state/orrery/machines.tfplan"
```

*Expected:* `Apply complete!` with the volume and the domain each added and destroyed, and the node boots from a fresh disk.

## Where state lives

`~/.local/state/orrery`, directory mode 700, files mode 600. It holds `machines.tfstate` (encrypted),
saved plans (encrypted) and, later, the `talosconfig` and `kubeconfig`. It is outside the repository so a
`git add` can never pick it up, and the mode keeps other users out. The cache of the downloaded image is in
`~/.cache/orrery` (not secret).
