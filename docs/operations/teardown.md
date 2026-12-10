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

It asks you to type `yes` first (it deletes every Application and the Longhorn volumes, data included). With no terminal it refuses with exit 2
and changes nothing; unattended, run `ORRERY_YES=1 make gitops-down`. See [the scripts page](scripts.md#confirmations).

First, if Longhorn is installed, it sets Longhorn's `deleting-confirmation-flag` setting to `true`: Longhorn's uninstall
Job refuses to run unless it is, and the volumes' data is gone after it. When the setting does not exist (Longhorn was
never installed) it prints `longhorn is not installed` and goes on; any other failure stops it. Delete your own PVCs
and test Pods before this step. Before it changes anything it checks that the `longhorn` Application carries Argo CD's pre-delete finalizers (otherwise Longhorn's uninstall hook would be skipped): if not, it stops and says so. Then it deletes the root Application with cascade (Argo CD runs Longhorn's uninstall Job first, about 70 s), waits until the child Applications are gone (the `argocd`
Application has no finalizer, so Argo CD does not delete itself), deletes that Application and then the AppProjects
(they outlive the root: it is in `platform`), removes Argo CD
(`helm template | kubectl delete`; the projects `platform`, `default` and `apps` are deleted just before) and the namespaces `argocd`, `longhorn-system`, `monitoring`, `cert-manager`, `gateway-system`, `app`, `cnpg-system` and `kyverno` (each delete is bounded by `GITOPS_TIMEOUT`; on a timeout it prints the namespace conditions and the objects holding finalizers, and stops), then every CRD of `longhorn.io`, `monitoring.coreos.com`, `cert-manager.io` and `acme.cert-manager.io`, which the charts keep and nothing else removes (`argoproj.io`'s go with Argo CD). It ends by listing the CRDs: any of `longhorn.io`, `monitoring.coreos.com`, `cert-manager.io`, `acme.cert-manager.io` or `argoproj.io` left is a `✗` and a non-zero exit; none is `✓ no CRD of longhorn.io, monitoring.coreos.com, cert-manager.io, acme.cert-manager.io or argoproj.io remains`. Before that check it deletes any webhook configuration whose Service namespace it has just deleted (an orphan, for example Kyverno's cleanup and ttl ones that a running controller registered again), with a `⚠ deleting the orphaned ...` line each ([troubleshooting](troubleshooting.md#gitops-down-fails-webhook-configurations-remain-kyverno-cleanup-validating-webhook-cfg-kyverno-ttl-validating-webhook-cfg)). It then lists the validating and mutating webhook configurations once each and prints `✓ no webhook configuration matching cert-manager|longhorn-webhook remains`, or a `✗` naming each one left ([troubleshooting](troubleshooting.md#gitops-down-fails-a-webhook-configuration-remains)). *Expected (about 2 minutes):* it prints a `▶ kubectl ... delete namespace ...` line and then `namespace "longhorn-system" deleted`, then one line per deleted CRD, and
`kubectl get ns` has none of the three. Monitoring goes with the root Application (its Prometheus volume is deleted with it; its data is not kept). The order matters: Longhorn is sync wave -1, so Argo CD deletes every other Application first, and Longhorn's uninstall Job starts only after that; Prometheus's StatefulSet deletes its PVC. After root is gone, `down` lists any Longhorn PV left and stops ([troubleshooting](troubleshooting.md#a-longhorn-pv-remains-after-root-is-deleted)). If it names Applications that stay, see
[troubleshooting](troubleshooting.md#make-gitops-up-times-out-or-gitops-down-leaves-applications).
The Grafana password file stays: `~/.config/orrery/grafana-admin-password` is outside the cluster, and the next `make gitops-up` uses
the same password. To delete it when you no longer need it (the next `gitops-up` then makes a new one):

```
rm ~/.config/orrery/grafana-admin-password
```

## The quick way

```
make down
```

It asks you to type `yes` once (`ORRERY_YES=1 make down` answers it for an unattended run; with no terminal and no `ORRERY_YES` it refuses with
exit 2), then runs `cluster.sh down` (destroys the talos state and removes `talosconfig` and `kubeconfig` from
`~/.local/state/orrery`) and `machines.sh down`. OpenTofu then asks its own `yes` for each (`ORRERY_YES` does not answer that one). *Expected:* `Plan: 0 to
add, 0 to change, 6 to destroy.` then `Destroy complete! Resources: 6 destroyed.` for the talos root, then the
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
TF_VAR_image_path=/nonexistent/destroy-placeholder.qcow2 scripts/tofu.sh machines plan -destroy -out="${HOME}/.local/state/orrery/machines.tfplan"
TF_VAR_image_path=/nonexistent/destroy-placeholder.qcow2 scripts/tofu.sh machines show -json "${HOME}/.local/state/orrery/machines.tfplan" | tail -1 | python3 -I -c '
import json, sys
for rc in json.load(sys.stdin)["resource_changes"]:
    print(",".join(rc["change"]["actions"]), rc["address"], (rc["change"]["before"] or {}).get("name", ""))
'
```

*Expected:* exactly thirteen lines, all `delete`: `terraform_data.node_checks`, the network `orrery-net`, the pool
`orrery-pool`, the base volume, the three node volumes, the three data volumes (`orrery-<node>-data`) and the three domains. Anything else: stop.

Apply with the same placeholder:

```
cd ~/Documents/projects/k8s/repo/orrery
TF_VAR_image_path=/nonexistent/destroy-placeholder.qcow2 scripts/tofu.sh machines apply "${HOME}/.local/state/orrery/machines.tfplan"
```

*Expected:* `Destroy complete! Resources: 13 destroyed.`

### Both roots, with saved plans

Destroy the talos root first, then the machines:

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/tofu.sh talos plan -destroy -out="${HOME}/.local/state/orrery/talos.tfplan"
scripts/tofu.sh talos show -json "${HOME}/.local/state/orrery/talos.tfplan" | tail -1 | python3 -I -c '
import json, sys
for rc in json.load(sys.stdin)["resource_changes"]:
    print(",".join(rc["change"]["actions"]), rc["address"])
'
scripts/tofu.sh talos apply "${HOME}/.local/state/orrery/talos.tfplan"
rm -f "${HOME}/.local/state/orrery/talos.tfplan" "${HOME}/.local/state/orrery/talosconfig" "${HOME}/.local/state/orrery/kubeconfig"
```

*Expected:* six `delete` lines (secrets, three applies, bootstrap, kubeconfig). Then the machines plan above.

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
ls -l ~/.local/state/orrery
```

*Expected:* the three greps print nothing; `scripts/status.sh --check` (the same script as `make status`) prints the two `✓` lines and exits 0 (`✓ no orrery- domains`, `✓ no orrery- leftovers`, `✓ 2 checks passed`; run directly it uses the pinned tools too, see [the scripts page](scripts.md#path)). It lists any leftover `orrery-` domain, network, pool or volume (the `-data` volumes included: it asks `orrery-pool` directly, and a missing pool is the clean case) and exits 1; delete a leftover volume with `scripts/virt.sh vol-delete --pool=orrery-pool <name>`; `ip` fails with `Device "orrery-br0" does not exist.`; `default` is as before (normally `active`, autostart `yes`); `state list` prints `0`; and the
directory has no `talosconfig`, `kubeconfig` or `*.tfplan`.

## Clean up

```
rm -f "${HOME}/.local/state/orrery/machines.tfplan" "${HOME}/.local/state/orrery/talos.tfplan"
```

What stays, and why:

- `~/.local/state/orrery/machines.tfstate` and `talos.tfstate`: the encrypted records of the (now empty) state.
  Keep them with the passphrase; a later `make up` reuses them.
- `machines.tfstate.backup` and `talos.tfstate.backup`: OpenTofu's copy of the state before the last change,
  which is the last non-empty state. They are encrypted with the same passphrase. The talos one holds the
  destroyed cluster's secrets (CA keys, tokens); the machines one holds the VM definitions. Nothing needs them
  after a teardown. To remove them:

  ```
  rm -f "${HOME}/.local/state/orrery/machines.tfstate.backup" "${HOME}/.local/state/orrery/talos.tfstate.backup"
  ```

  Do it only when no build exists, because a backup is the way back from a bad state.
- `~/.cache/orrery`: the downloaded image, so the next build needs no download. Delete it only to free
  space (`rm -rf ~/.cache/orrery`); `make image` fetches it again and checks it against the pin.
- `~/.config/orrery/state-passphrase`: never delete it while a state file exists.
- The Cloudflare R2 bucket and its API token: **they stay.** `make gitops-down` deletes the ObjectStore and the Secret from the cluster
  (they live in namespace `app`), never the bucket, so the backups survive a teardown and a rebuild can restore from them
  ([operate.md](operate.md#back-up-and-restore-the-database-cloudflare-r2)). `~/.config/orrery/backup-s3.env` stays too (mode 600, never
  in the repository). To delete the backups, empty and delete the bucket and revoke the token in the Cloudflare dashboard (owner).

