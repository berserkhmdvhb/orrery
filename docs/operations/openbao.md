# OpenBao: the cluster's secret store

Three replicas in the namespace `openbao` (chart `gitops/values/openbao.yaml`, plain manifests `gitops/openbao/`), installed by the
Argo CD Application `openbao`. Clients use `https://openbao.openbao.svc:8200` with the CA in the ConfigMap `openbao-ca` (key `ca.crt`).
There is no Ingress, no route and no web interface. **No real secret goes in yet:** there are no snapshots.

**Before any work on a node** (drain, reboot, upgrade, stop): check that all three replicas are voters. A Pod is Ready before its
replica has a vote, and a node lost in that window can leave the store with no leader. See [Check the voters](#check-the-voters).

## Set up

**Make the key first,** before this Application reaches the cluster (before the pull request that adds it is merged): without it
openbao's Pods wait, and node maintenance and `make status` stop at them.

**1. The age key** (once, if `~/.config/orrery/backup-age.key` does not exist): `make backup-keygen`.

**2. The unseal key** (once for each environment; the cluster must answer):

```
make openbao-keygen
```

*Expected:* `✓ made the Secret openbao/openbao-unseal and kept ~/.config/orrery/local/openbao-unseal.key.age`. Copy that file and
`backup-age.key` off this computer: without them the store, and every snapshot of it, cannot be opened. It refuses a second time.

The key is in no Velero backup (the Secret has the label `velero.io/exclude-from-backup`): a backup would hold it beside the data
it opens. The kept copy is the only way back.

**3. Install:**

```
make gitops-up
```

With a kept key, `gitops-up` puts the Secret back if a rebuild lost it, waits for `openbao`, and publishes the CA as the ConfigMap
`openbao-ca`. Without one it warns, and `openbao`'s Pods wait (`secret "openbao-unseal" not found`).

**After a rebuild** `make gitops-up` is enough. By hand: `make openbao-key-restore`. The data is new (empty volumes); the key is the old one.

## Check the voters

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
for i in 0 1 2; do kubectl -n openbao exec openbao-$i -c openbao -- bao status; done
```

*Expected:* each shows `Sealed false` and the same `Cluster ID`. For the votes, log in (next section) and run
`bao operator raft list-peers`: three lines, each with `Voter true`.

## Log in as the administrator

In one terminal: `kubectl -n openbao port-forward svc/openbao-active 8200:8200`. In another, with a `bao` client:

```
kubectl -n openbao get configmap openbao-ca -o jsonpath='{.data.ca\.crt}' > /tmp/openbao-ca.crt
export BAO_ADDR=https://127.0.0.1:8200 BAO_CACERT=/tmp/openbao-ca.crt
BAO_TOKEN=$(kubectl -n openbao create token bao-admin --audience=openbao --duration=10m | bao write -field=token auth/kubernetes/login role=bao-admin jwt=-) && export BAO_TOKEN
```

The token lasts one hour. Never echo it. `unset BAO_TOKEN` when done.

## The certificate

cert-manager renews `openbao-tls` 30 days before it ends. The kubelet updates the mounted file (within about a minute), and the
container `reload-certificate` sends OpenBao a SIGHUP. No restart. *Check:* `kubectl -n openbao logs openbao-0 -c reload-certificate`
says `the certificate changed: told OpenBao to reload it`.

## Change the configuration

The StatefulSet does not replace Pods by itself (`OnDelete`). After a change in `gitops/values/openbao.yaml`, delete one Pod at a
time, the active one last, and check the voters between two. `gitops/openbao/initialize.yaml` runs once, on an empty store: a
change there does nothing to an existing one.

## Unseal problems

| What you see | Cause and fix |
|---|---|
| Pods `ContainerCreating`, Event `secret "openbao-unseal" not found` | no key in the cluster: `make openbao-key-restore` (or `make openbao-keygen` for a first install) |
| logs: `error fetching stored unseal keys` or `cipher: message authentication failed` | the Secret holds another key than the store was made with: delete the Secret, `make openbao-key-restore`, delete the Pods |
| Pods `ContainerCreating`, Event about `openbao-tls` | the certificate is not issued: `kubectl -n openbao describe certificate openbao-tls` |
| `openbao-0` stays in `Init`, log `waiting for openbao-N to answer` | that peer is not running or not reachable: fix that replica |
| `openbao-0` alone has another `Cluster ID` | see [troubleshooting](troubleshooting.md#openbao-one-replica-has-another-cluster-id) |

**A lost volume of one replica:** delete that PVC and its Pod, one replica at a time, with the other two running:
`kubectl -n openbao delete pvc data-openbao-0 --wait=false && kubectl -n openbao delete pod openbao-0`. It joins the others again.

All three Pods start together. `openbao-0` makes a new store only when both peers answer that they hold none. With an empty volume
and a silent peer its init container waits, without an end: `kubectl -n openbao logs openbao-0 -c first-start` names the silent
peer. Bring that replica back and `openbao-0` goes on. If both other volumes are really lost, restore from a snapshot; to start a
new, empty store instead, give them new volumes so that they answer.

## Remove

`make gitops-down` removes the Application, its volumes and the namespace `openbao` (with the Secret). The kept copy of the key
stays in `~/.config/orrery/<env>/`; delete it only when no snapshot of this store has to be opened again. To remove OpenBao alone,
delete `gitops/apps/templates/openbao.yaml` in git, then `kubectl delete namespace openbao` and
`kubectl delete clusterrolebinding openbao-openbao-server-binding`. **This destroys every stored value.**
