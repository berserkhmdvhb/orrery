# Build the machines

Needs [setup](setup.md) done. All commands run from the repository root:

```
cd ~/Documents/projects/k8s/repo/orrery
```

## 1. The image

```
make image
```

It asks the Talos Image Factory for the schematic (`image/schematic.yaml`), then downloads the qcow2 into
`~/.cache/orrery` and checks it against the pin. Two files pin it:

- `image/schematic.id`: the schematic ID the factory returned.
- `image/image.sha256`: the sha256 and file name of the qcow2.

*Expected:* the last line on stdout is the image path, for example
`~/.cache/orrery/talos-<schematic-id>-v1.14.7-metal-amd64.qcow2`. Notices go to stderr:
`image: downloading ...` the first time, `image: reusing cached ...` afterwards.

If you change the Talos version or the schematic, `make image` prints `image: schematic ID changed from X
to Y` and `image: pin changed from <old name> to <new name>`, then rewrites both pin files. Review and commit
them. A download that does not match an existing pin for the same name prints `sha256 mismatch` and exits 1.

## 2. The quick way

```
make machines-up
```

It runs the pre-flight, then the image step, then `tofu apply`. OpenTofu shows the plan and asks you to type
`yes`.

*Expected:* `Plan: 10 to add, 0 to change, 0 to destroy.`, then after `yes`, `Apply complete! Resources: 10
added`.

## 3. The careful way, with a saved plan

The plan is encrypted. Apply exactly what you reviewed.

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/preflight.sh
mkdir -p ~/.local/state/orrery
TF_VAR_image_path="$(scripts/image.sh)" scripts/tofu.sh machines plan -out="${HOME}/.local/state/orrery/machines.tfplan"
```

*Expected:* `Plan: 10 to add, 0 to change, 0 to destroy.` and `Saved the plan to: ...machines.tfplan`.

List what the plan will create:

```
cd ~/Documents/projects/k8s/repo/orrery
TF_VAR_image_path="$(scripts/image.sh)" scripts/tofu.sh machines show -json "${HOME}/.local/state/orrery/machines.tfplan" | tail -1 | python3 -I -c '
import json, sys
for rc in json.load(sys.stdin)["resource_changes"]:
    print(",".join(rc["change"]["actions"]), rc["address"], (rc["change"]["after"] or {}).get("name", ""))
'
```

*Expected:* ten lines starting with `create`: `terraform_data.node_checks`, `libvirt_network.net`
(`orrery-net`), `libvirt_pool.pool` (`orrery-pool`), `libvirt_volume.base`
(`orrery-talos-<id>-v1.14.7`), three `libvirt_volume.node[...]` (`orrery-cp1-disk`, `orrery-w1-disk`,
`orrery-w2-disk`) and three `libvirt_domain.node[...]` (`orrery-cp1`, `orrery-w1`, `orrery-w2`).

Check that every name starts with `orrery-` (this prints nothing when all is well):

```
cd ~/Documents/projects/k8s/repo/orrery
TF_VAR_image_path="$(scripts/image.sh)" scripts/tofu.sh machines show -json "${HOME}/.local/state/orrery/machines.tfplan" | tail -1 | python3 -I -c '
import json, sys
for rc in json.load(sys.stdin)["resource_changes"]:
    n = (rc["change"]["after"] or {}).get("name")
    if n and not n.startswith("orrery-"):
        print("BAD NAME", rc["address"], n)
'
```

Apply the saved plan, with the same `TF_VAR_image_path` as when you planned:

```
cd ~/Documents/projects/k8s/repo/orrery
TF_VAR_image_path="$(scripts/image.sh)" scripts/tofu.sh machines apply "${HOME}/.local/state/orrery/machines.tfplan"
```

*Expected:* `Apply complete! Resources: 10 added, 0 changed, 0 destroyed.` A different image path fails with
`Mismatch between input and plan variable value` (see [troubleshooting](troubleshooting.md)). A saved plan is
applied without asking for `yes`.

## 4. Verify

```
cd ~/Documents/projects/k8s/repo/orrery
make status
```

*Expected:* `orrery-cp1`, `orrery-w1` and `orrery-w2`, all `running`.

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/virt.sh net-dumpxml orrery-net
```

*Expected:* `<forward mode='nat'/>`, `<bridge name='orrery-br0' .../>`, address `10.231.0.1` netmask
`255.255.255.0`, a DHCP range `10.231.0.100` to `10.231.0.199`, and three `<host>` entries (MACs
`52:54:00:0e:00:11`, `:21`, `:22`; IPs `10.231.0.11`, `.21`, `.22`).

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/virt.sh net-dhcp-leases orrery-net
```

*Expected:* a lease for each node on its fixed IP, a few seconds after boot.

Ask each node for its version. A fresh Talos node is in maintenance mode, so use `--insecure` and no real
talosconfig:

```
cd ~/Documents/projects/k8s/repo/orrery
for ip in 10.231.0.11 10.231.0.21 10.231.0.22; do
  .tools/bin/talosctl --talosconfig /dev/null version --insecure -n "${ip}" -e "${ip}"
done
```

*Expected:* each prints a Server section with `Tag: v1.14.7`, within about 10 s of boot. The client section
above it is the local `talosctl`. Before the node has booted you get a connection error: wait and retry.

A second plan finds nothing to do:

```
cd ~/Documents/projects/k8s/repo/orrery
TF_VAR_image_path="$(scripts/image.sh)" scripts/tofu.sh machines plan -detailed-exitcode
echo $?
```

*Expected:* `No changes. Your infrastructure matches the configuration.` and exit 0. (Exit 2 means changes;
1 means an error.)

The state is encrypted, so it has no readable resources:

```
python3 -I -c 'import json, os; print(sorted(json.load(open(os.path.expanduser("~/.local/state/orrery/machines.tfstate")))))'
stat -c '%a %n' ~/.local/state/orrery ~/.local/state/orrery/*
```

*Expected:* `['encrypted_data', 'encryption_version', 'lineage', 'meta', 'serial']` with no `resources` key; the
directory is `700` and the files `600`.
