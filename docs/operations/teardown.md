# Teardown

The whole path in order, with these steps in their place: [end-to-end.md](end-to-end.md).

Removes everything orrery made in libvirt. It never touches the `default` network or any other VM.

```
cd ~/Documents/projects/k8s/repo/orrery
```

## First, Argo CD

If `make gitops-up` was run, remove what Argo CD made before the cluster goes (it matters once add-ons own
volumes or LoadBalancer addresses):

```
make gitops-down
```

It asks first (it deletes every Application and the Longhorn volumes, data included). With the [deletion guard](deletion-guard.md) installed
the question is break-glass: type `gitops-down`, or run unattended `ORRERY_BREAK_GLASS=gitops-down make gitops-down`; it removes the
guard's bindings before it deletes anything. Without the guard type `yes`, or run `ORRERY_YES=1 make gitops-down`. With no terminal and
neither it refuses with exit 2 and changes nothing. See [the scripts page](scripts.md#confirmations).

First, if Longhorn is installed, it sets Longhorn's `deleting-confirmation-flag` setting to `true`: Longhorn's uninstall
Job refuses to run unless it is, and the volumes' data is gone after it. When the setting does not exist (Longhorn was
never installed) it prints `longhorn is not installed` and goes on; any other failure stops it. Delete your own PVCs
and test Pods before this step. Before it changes anything it checks that the `longhorn` Application carries Argo CD's pre-delete finalizers (otherwise Longhorn's uninstall hook would be skipped): if not, it stops and says so. Then it deletes the root Application with cascade (Argo CD runs Longhorn's uninstall Job first, about 70 s), waits until the child Applications are gone (the `argocd`
Application has no finalizer, so Argo CD does not delete itself), deletes that Application and then the AppProjects
(they outlive the root: it is in `platform`), removes Argo CD
(`helm template | kubectl delete`; the projects `platform`, `default` and `apps` are deleted just before) and the namespaces `argocd`, `longhorn-system`, `monitoring`, `cert-manager`, `gateway-system`, `app`, `cnpg-system`, `velero`, `kyverno`, `openbao` and `external-secrets` (each delete is bounded by `ORRERY_GITOPS_TIMEOUT_SECONDS`; on a timeout it prints the namespace conditions and the objects holding finalizers, and stops), then every CRD of `longhorn.io`, `monitoring.coreos.com`, `cert-manager.io` and `acme.cert-manager.io`, which the charts keep and nothing else removes (`argoproj.io`'s go with Argo CD). It ends by listing the CRDs: any of `longhorn.io`, `monitoring.coreos.com`, `cert-manager.io`, `acme.cert-manager.io` or `argoproj.io` left is a `✗` and a non-zero exit; none is `✓ no CRD of longhorn.io, monitoring.coreos.com, cert-manager.io, acme.cert-manager.io or argoproj.io remains`. Before that check it deletes any webhook configuration whose Service namespace it has just deleted (an orphan, for example Kyverno's cleanup and ttl ones that a running controller registered again), with a `⚠ deleting the orphaned ...` line each ([troubleshooting](troubleshooting.md#gitops-down-fails-webhook-configurations-remain-kyverno-cleanup-validating-webhook-cfg-kyverno-ttl-validating-webhook-cfg)). It then lists the validating and mutating webhook configurations once each and prints `✓ no webhook configuration matching cert-manager|longhorn-webhook remains`, or a `✗` naming each one left ([troubleshooting](troubleshooting.md#gitops-down-fails-a-webhook-configuration-remains)). *Expected (about 2 minutes):* it prints a `▶ kubectl ... delete namespace ...` line and then `namespace "longhorn-system" deleted`, then one line per deleted CRD, and
`kubectl get ns` has none of the three. Monitoring goes with the root Application (its Prometheus volume is deleted with it; its data is not kept). The order matters: Longhorn is sync wave -1, so Argo CD deletes every other Application first, and Longhorn's uninstall Job starts only after that; Prometheus's StatefulSet deletes its PVC. After root is gone, `down` lists any Longhorn PV left and stops ([troubleshooting](troubleshooting.md#a-longhorn-pv-remains-after-root-is-deleted)). If it names Applications that stay, see
[troubleshooting](troubleshooting.md#make-gitops-up-times-out-or-gitops-down-leaves-applications).
Before the root Application goes, `down` stops the automated sync and deletes every ExternalSecret and SecretStore while the operator
runs; if that fails it removes the operator's webhook and the finalizers, and goes on. The values in OpenBao go with its volumes.
The Grafana password file stays: `~/.config/orrery/grafana-admin-password` is outside the cluster, and the next `make gitops-up` writes
the same password into the new OpenBao. To delete it when you no longer need it (the next `gitops-up` then makes a new one):

```
rm ~/.config/orrery/grafana-admin-password
```

## The quick way

```
make down
```

It asks you to type `yes` once (`ORRERY_YES=1 make down` answers it for an unattended run; with no terminal and no `ORRERY_YES` it refuses with
exit 2), then runs `cluster.sh down` (destroys the talos state and removes `talosconfig` and `kubeconfig` from
`~/.local/state/orrery/local`) and `machines.sh down`. Each destroy runs from a saved plan, after a line per change and a count; the one question was the `yes` above (orrery asks, tofu never does). *Expected:* `Plan: 0 to
add, 0 to change, 7 to destroy.` then `Destroy complete! Resources: 7 destroyed.` for the talos root, then the
machines output below. The talos destroy only forgets the cluster in the state: it does not wipe the nodes (the
VMs go next). Run `make cluster-down` alone to forget the cluster but keep the VMs, and `make machines-down`
alone for a build that has no talos state; each asks you to type `yes` on its own.

Machines only:

```
make machines-down
```

OpenTofu shows the plan and asks you to type `yes`. It needs no image download (the image path is a
placeholder for destroy).

*Expected:* `Plan: 0 to add, 0 to change, 13 to destroy.`, then `Destroy complete! Resources: 13 destroyed.`

## The careful way, with a saved plan

```
cd ~/Documents/projects/k8s/repo/orrery
TF_VAR_image_file=/nonexistent/destroy-placeholder.qcow2 scripts/tofu.sh machines plan -destroy -out="${HOME}/.local/state/orrery/local/machines.tfplan"
TF_VAR_image_file=/nonexistent/destroy-placeholder.qcow2 scripts/tofu.sh machines show -json "${HOME}/.local/state/orrery/local/machines.tfplan" | tail -1 | python3 -I -c '
import json, sys
for rc in json.load(sys.stdin)["resource_changes"]:
    print(",".join(rc["change"]["actions"]), rc["address"], (rc["change"]["before"] or {}).get("name", ""))
'
```

*Expected:* exactly thirteen lines, all `delete`: `terraform_data.this`, the network `orrery-net`, the pool
`orrery-pool`, the base volume, the three node volumes, the three data volumes (`orrery-<node>-data`) and the three domains. Anything else: stop.

Apply with the same placeholder:

```
cd ~/Documents/projects/k8s/repo/orrery
TF_VAR_image_file=/nonexistent/destroy-placeholder.qcow2 scripts/tofu.sh machines apply "${HOME}/.local/state/orrery/local/machines.tfplan"
TF_VAR_image_file=/nonexistent/destroy-placeholder.qcow2 scripts/tofu.sh machines verify -destroy
```

*Expected:* `Destroy complete! Resources: 13 destroyed.` Then `✓ a second plan shows no changes (machines)`: give `verify` the arguments the plan had (`-destroy` here).

### Both roots, with saved plans

Destroy the talos root first, then the machines:

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/tofu.sh talos plan -destroy -out="${HOME}/.local/state/orrery/local/talos.tfplan"
scripts/tofu.sh talos show -json "${HOME}/.local/state/orrery/local/talos.tfplan" | tail -1 | python3 -I -c '
import json, sys
for rc in json.load(sys.stdin)["resource_changes"]:
    print(",".join(rc["change"]["actions"]), rc["address"])
'
scripts/tofu.sh talos apply "${HOME}/.local/state/orrery/local/talos.tfplan"
scripts/tofu.sh talos verify -destroy
rm -f "${HOME}/.local/state/orrery/local/talos.tfplan" "${HOME}/.local/state/orrery/local/talosconfig" "${HOME}/.local/state/orrery/local/kubeconfig"
```

*Expected:* six `delete` lines (secrets, three applies, bootstrap, kubeconfig). Then the machines plan above.

OpenBao: `make gitops-down` also removes the namespace `openbao`, with the Secret `openbao-snapshot-s3`; the kept unseal key, the
two bucket files and the snapshots in the bucket stay: no script deletes them ([openbao.md](openbao.md#remove)).

## Verify

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/virt.sh list --all | grep orrery-
scripts/virt.sh net-list --all | grep orrery-
scripts/virt.sh pool-list --all | grep orrery-
scripts/status.sh --check
ip -o link show orrery-br0
scripts/virt.sh net-list --all
scripts/tofu.sh talos state list | wc -l
ls -l ~/.local/state/orrery/local
```

*Expected:* the three greps print nothing; `scripts/status.sh --check` (the same script as `make status`) prints the two `✓` lines and exits 0 (`✓ no orrery- domains`, `✓ no orrery- leftovers`, `✓ 2 checks passed`; run directly it uses the pinned tools too, see [the scripts page](scripts.md#path)). It reports any `orrery-` domain (as `✓ the lab is defined: …`) and any leftover network, pool or volume (as `⚠ leftover … NAME`) (the `-data` volumes included: it lists volumes when `orrery-pool` exists, and a missing pool is the clean case) and exits 1; `✗ libvirt could not be listed (virsh ...)` with exit 1 is not a clean host: libvirt is unreachable or `list`, `net-list` or `pool-list` failed, so nothing was checked (is `libvirtd` running, is your user in the `libvirt` group; run the named `scripts/virt.sh` command by hand) and the read-back must be repeated; delete a leftover volume with `scripts/virt.sh vol-delete --pool=orrery-pool <name>`; `ip` fails with `Device "orrery-br0" does not exist.`; `default` is as before (normally `active`, autostart `yes`); `state list` prints `0`; and the
directory has no `talosconfig`, `kubeconfig` or `*.tfplan`.

## Clean up

```
rm -f "${HOME}/.local/state/orrery/local/machines.tfplan" "${HOME}/.local/state/orrery/local/talos.tfplan"
```

What stays, and why:

- `~/.local/state/orrery/local/machines.tfstate` and `talos.tfstate`: the encrypted records of the (now empty) state.
  Keep them with the passphrase; a later `make up` reuses them.
- `machines.tfstate.backup` and `talos.tfstate.backup`: OpenTofu's copy of the state before the last change,
  which is the last non-empty state. They are encrypted with the same passphrase. The talos one holds the
  destroyed cluster's secrets (CA keys, tokens); the machines one holds the VM definitions. Nothing needs them
  after a teardown. To remove them:

  ```
  rm -f "${HOME}/.local/state/orrery/local/machines.tfstate.backup" "${HOME}/.local/state/orrery/local/talos.tfstate.backup"
  ```

  Do it only when no build exists, because a backup is the way back from a bad state.
- `~/.cache/orrery`: the downloaded image, so the next build needs no download. Delete it only to free
  space (`rm -rf ~/.cache/orrery`); `make image-fetch` fetches it again and checks it against the pin.
- `~/.config/orrery/state-passphrase`: never delete it while a state file exists.
- The Cloudflare R2 bucket and its API token: **they stay.** `make gitops-down` deletes the ObjectStore and the Secret from the cluster
  (they live in namespace `app`), never the bucket, so the backups survive a teardown and a rebuild can restore from them
  ([operate.md](operate.md#back-up-and-restore-the-database-cloudflare-r2)). `~/.config/orrery/backup-s3.env` stays too (mode 600, never
  in the repository). To delete the backups, empty and delete the bucket and revoke the token in the Cloudflare dashboard (owner).


## OVHcloud: teardown and the empty check

Billing stops only when the resources are gone, so always finish with the check. The order is local's: first what Argo CD made, then the cluster state and the machines.

```
cd ~/Documents/projects/k8s/repo/orrery
ORRERY_ENV=ovh make gitops-down && ORRERY_ENV=ovh make down
ORRERY_ENV=ovh make ovh-check
```

- `gitops-down` asks you to type `gitops-down` while the [deletion guard](deletion-guard.md) is installed, else `yes` (it deletes every Application and the Longhorn volumes, data included). `make down` runs only when it succeeded.
- `make down` asks once, then runs `cluster-down` (forgets the Talos state, removes `talosconfig` and `kubeconfig` from `~/.local/state/orrery/ovh`) and `machines-down` (`tofu destroy` of the `ovh/` root, then removes `endpoints.json`). After a `make ovh-allowlist-check` with no servers built, `machines-down` removes what it made (network, router, load balancer, floating IP). Pass the same `ORRERY_OVH_SECURITY_GROUP_ENABLED` you built with. The separate parts are `ORRERY_ENV=ovh make cluster-down` and `ORRERY_ENV=ovh make machines-down`; each runs from a saved plan after a line per change, and tofu never asks.
- `make ovh-check` is read-only. It reads the project's service catalog once (`openstack catalog list`) and checks the region of `ovh-openstack.env` and GRA11 (override: `ORRERY_OVH_CHECK_REGIONS="UK1 GRA11"`), but only those with a compute endpoint: a region the project has not enabled prints `<region>: not enabled in this project (no compute endpoint), nothing can exist there` and passes. The credentials' own region missing from the catalog, or a catalog call that fails, is a `✗`. It prints one line per region and type with its count (never an address, ID or name), and exits 1 if any server, volume, volume snapshot, floating IP, load balancer, router or private image remains. Networks, ports, security groups other than `default` and server groups cost nothing and are only listed. The Talos image is a private image: to keep it for the next build, `ORRERY_ENV=ovh make ovh-check KEEP_IMAGE=1`.

*Expected:* a `✓` per region and type (`servers in UK1: 0`, ...) and `✓ 24 checks passed` for two regions (12 types each). A `✗ ... could not be listed` is an outage or a credentials problem, not an empty project: fix it and run again.

### A teardown that failed half way

`make down` can stop part way (a timeout, a dependency tofu could not order). Do these in order:

1. Run the destroy again. It continues from the state:

   ```
   ORRERY_ENV=ovh make machines-down
   ORRERY_ENV=ovh make ovh-check
   ```

2. If `ovh-check` still shows a `✗` type, list that type in the region it names (names only; the lines are the project's and are not pasted anywhere), then delete by name, one resource at a time, in this order (servers first, the network last). Replace `REGION` and the names; never use an ID pasted from somewhere else.

   ```
   openstack --os-region-name REGION server list -c Name -f value
   openstack --os-region-name REGION server delete NAME
   openstack --os-region-name REGION loadbalancer list -c name -f value
   openstack --os-region-name REGION loadbalancer delete --cascade NAME
   openstack --os-region-name REGION floating ip list -c "Floating IP Address" -f value
   openstack --os-region-name REGION floating ip delete ADDRESS
   openstack --os-region-name REGION volume snapshot list -c Name -f value
   openstack --os-region-name REGION volume snapshot delete NAME
   openstack --os-region-name REGION volume list -c Name -f value
   openstack --os-region-name REGION volume delete NAME
   openstack --os-region-name REGION router list -c Name -f value
   openstack --os-region-name REGION router unset --external-gateway NAME
   openstack --os-region-name REGION router delete NAME
   openstack --os-region-name REGION image list --private -c Name -f value
   openstack --os-region-name REGION image delete NAME
   ```

   (A floating IP has no name: it is the address the first command printed; copy it from that output, not from a message. A router with a subnet still attached needs `openstack router remove subnet NAME SUBNET` first; free networks, ports and security groups can stay, they cost nothing, and `tofu destroy` removes them.) `openstack` here is the pinned CLI of `make tools` with the credentials file loaded: `set -a; source ~/.config/orrery/ovh-openstack.env; set +a` in a shell you close afterwards.
3. Run `ORRERY_ENV=ovh make ovh-check` again. Repeat until it is `✓`. If the Terraform state still lists a resource you deleted by hand, `ORRERY_ENV=ovh make machines-down` forgets it (it plans a destroy of what is gone and removes it from the state).
