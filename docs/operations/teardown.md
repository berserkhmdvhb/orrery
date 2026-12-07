# Teardown

Removes everything orrery made in libvirt. It never touches the `default` network or any other VM.

```
cd ~/Documents/projects/k8s/repo/orrery
```

## The quick way

```
make machines-down
```

OpenTofu shows the plan and asks you to type `yes`. It needs no image download (the image path is a
placeholder for destroy).

*Expected:* `Plan: 0 to add, 0 to change, 10 to destroy.`, then `Destroy complete! Resources: 10 destroyed.`

## The careful way, with a saved plan

```
cd ~/Documents/projects/k8s/repo/orrery
TF_VAR_image_path=/nonexistent/destroy-placeholder.qcow2 scripts/tofu.sh machines plan -destroy -out="${HOME}/.local/state/orrery/machines.tfplan"
TF_VAR_image_path=/nonexistent/destroy-placeholder.qcow2 scripts/tofu.sh machines show -json "${HOME}/.local/state/orrery/machines.tfplan" | tail -1 | python3 -I -c '
import json, sys
for rc in json.load(sys.stdin)["resource_changes"]:
    print(",".join(rc["change"]["actions"]), rc["address"], (rc["change"]["before"] or {}).get("name", ""))
'
```

*Expected:* exactly ten lines, all `delete`: `terraform_data.node_checks`, the network `orrery-net`, the pool
`orrery-pool`, the base volume, the three node volumes and the three domains. Anything else: stop.

Apply with the same placeholder:

```
cd ~/Documents/projects/k8s/repo/orrery
TF_VAR_image_path=/nonexistent/destroy-placeholder.qcow2 scripts/tofu.sh machines apply "${HOME}/.local/state/orrery/machines.tfplan"
```

*Expected:* `Destroy complete! Resources: 10 destroyed.`

## Verify

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/virt.sh list --all | grep orrery-
scripts/virt.sh net-list --all | grep orrery-
scripts/virt.sh pool-list --all | grep orrery-
ip -o link show orrery-br0
scripts/virt.sh net-list --all
```

*Expected:* the three greps print nothing; `ip` fails with `Device "orrery-br0" does not exist.`; and the
`default` network is as before (normally `active`, autostart `yes`).

## Clean up

```
rm -f "${HOME}/.local/state/orrery/machines.tfplan"
```

What stays, and why:

- `~/.local/state/orrery/machines.tfstate`: the encrypted record of the (now empty) state. Keep it with the
  passphrase; a later `make machines-up` reuses it.
- `~/.cache/orrery`: the downloaded image, so the next build needs no download. Delete it only to free
  space (`rm -rf ~/.cache/orrery`); `make image` fetches it again and checks it against the pin.
- `~/.config/orrery/state-passphrase`: never delete it while a state file exists.
