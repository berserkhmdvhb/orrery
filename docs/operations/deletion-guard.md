# The deletion guard

The Application `deletion-guard` installs the signed chart `deletion-guard` of
[lodestar-platform/charts](https://github.com/lodestar-platform/charts/tree/main/deletion-guard) (values in
`gitops/values/deletion-guard.yaml`). It is Kubernetes' own admission policy: nothing that can be down, and it holds for every
client, Argo CD and the cluster's administrator included. An object with the label
`lodestar-platform.github.io/protected` can't be deleted, and can't lose the label, without an approval. The chart's README says
what it refuses, rule by rule. Here: what orrery protects, and what you do.

Every command names the lab's kubeconfig. Set it once (`ovh/` in place of `local/` on OVHcloud, and `ORRERY_ENV=ovh` before `make`):

```zsh
K=$HOME/.local/state/orrery/local/kubeconfig
```

## What is protected

| Protected | Where the label comes from |
|---|---|
| every Application and AppProject | their manifests in `gitops/apps/templates/` and `gitops/root.yaml` |
| the namespaces `app` (with the database) and `openbao` | `gitops/policies/namespace-app.yaml`, the `openbao` Application |
| the CRDs of Argo CD and Kyverno | `crds.additionalLabels` (Argo CD), `crds.customLabels` and `kyverno-api.labels` (Kyverno) in their values |
| the database's CloudNativePG Cluster `app-db` | `gitops/app-db/cluster.yaml`; `extraKinds` in the guard's values lets it be approved |
| OpenBao's three volume claims | `make gitops-up` labels them after OpenBao is active, on every run |
| Kyverno's admission controller | a switch of the guard: never scaled to 0; setting it to 0 or deleting it needs an approval |

**Not protected,** because the label can't be added without replacing something or restarting Pods:

- **The database's volume claims.** The operator deletes a replica's claim to rebuild it, and so may you
  ([operate.md](operate.md)). The Cluster `app-db` is protected, so deleting it, which would take the claims along, is refused;
  deleting a claim alone is not. A restore's Cluster `app-db-restore` carries no label.
- **The CRDs of the other charts** (cert-manager, CloudNativePG, External Secrets, Longhorn, Prometheus, Velero): their charts
  have no label value for CRDs alone.
- **The Longhorn and the monitoring volumes,** and every namespace not named above.

**Who may approve** is `approvers` in `gitops/values/deletion-guard.yaml`: `admin`, the user of the lab's kubeconfig. Check it
(read-only):

```zsh
kubectl --kubeconfig "$K" auth whoami
```

*Expected:* `Username` `admin`. If it is another name, put that one into the values file; else nothing can be approved.

An approval holds the object's own UID and a time. The CronJob `deletion-guard` (namespace `deletion-guard`) runs every 5 minutes
and takes back each one older than an hour. No alert watches that job: **while it does not run, approvals do not end.**

**A checkout without the guard.** Once the guard runs, `make gitops-up` from a checkout, or with a `REVISION=`, that lacks its
commit stops half-way or never turns Synced, since it would remove the labels: merge `main` into the branch first.

## Delete a protected object

In one terminal, in the repository:

```zsh
make approve-delete KIND=application NAME=tempo NAMESPACE=argocd
```

Leave `NAMESPACE` out for a CRD or a namespace. It shows the object, asks for its name, writes the approval and waits. For a CRD
or a namespace it first says what goes with it. In a second terminal run the command it printed:

```zsh
kubectl --kubeconfig "$K" -n argocd delete application tempo
```

*Expected:* the first terminal says `... is gone` (or `is being deleted`) and ends. It never deletes anything itself.

**Argo CD's prune** of a protected object (a commit removes an Application or a namespace): the sync of its parent fails with
`deletion-guard: this object is protected` and is tried again, a limited number of times (`root`: 10 tries, about 40 minutes).
Approve the object; the next try prunes it. When the tries are used up, start the sync again after the approval, with
`prune` in the request:

```zsh
kubectl --kubeconfig "$K" -n argocd patch application root --type merge -p '{"operation":{"sync":{"prune":true}}}'
```

**Deleting an Application deletes what it made** (its finalizer). Each protected object among them needs its own approval, or the
Application stays in `Terminating`.

**A CRD's approval covers every object of its kind:** Kubernetes removes them with the CRD without asking the guard for each.

## Take an approval back

Press Enter in the terminal that waits, or stop it (Ctrl-C). Without that terminal:

```zsh
kubectl --kubeconfig "$K" -n argocd annotate application tempo lodestar-platform.github.io/delete-approved- lodestar-platform.github.io/delete-approved-at-
```

## Kyverno

`kubectl scale` to 0 is always refused: that request can't carry an approval. To set it to 0, pause the syncs first, then:

```zsh
kubectl --kubeconfig "$K" -n argocd patch application root --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
kubectl --kubeconfig "$K" -n argocd patch application kyverno --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
make approve-delete KIND=deployment NAME=kyverno-admission-controller NAMESPACE=kyverno
```

and in a second terminal:

```zsh
kubectl --kubeconfig "$K" -n kyverno patch deployment kyverno-admission-controller --type merge -p '{"spec":{"replicas":0}}'
```

`make gitops-up` turns the syncs on again. Then press Enter in the first terminal: a scaled Deployment stays, so it waits, and the approval holds until you do. A restart
(`rollout restart`) and an upgrade need nothing.

**Removing the Kyverno Application** runs the chart's pre-delete hook, which scales its controllers to 0: the guard refuses that,
and the removal stops there. Take Kyverno out of `switches` in `gitops/values/deletion-guard.yaml` first, in a commit of its own.

## `make gitops-down`

The teardown deletes everything that is protected. When the guard is installed, it asks for the break-glass confirmation instead
of `yes` (type `gitops-down`; unattended `ORRERY_BREAK_GLASS=gitops-down make gitops-down`), then stops the syncs of `root` and
`deletion-guard`, removes the guard's bindings, waits until the API server no longer refuses, and tears down as before. If it
stops half way, **nothing is protected** until `make gitops-up` has run. `make down` deletes the machines, which the guard can't
see.

## Emergency removal

When the guard refuses something that has to go and no approval works. First stop Argo CD from putting it back:

```zsh
kubectl --kubeconfig "$K" -n argocd patch application root --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
kubectl --kubeconfig "$K" -n argocd patch application deletion-guard --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
kubectl --kubeconfig "$K" delete validatingadmissionpolicybindings --ignore-not-found deletion-guard-protect deletion-guard-approval deletion-guard-switches deletion-guard-namespaces
```

**Nothing is protected until it is back.** The refusals can go on for some seconds. Leave the binding `deletion-guard-job`: it
refuses nothing to you.

**The way back.** `make gitops-up` applies `root` again, which turns both syncs on. Without it:

```zsh
kubectl --kubeconfig "$K" -n argocd patch application root --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'
kubectl --kubeconfig "$K" wait --for=create validatingadmissionpolicybinding/deletion-guard-protect --timeout=5m
```

## Remove the guard for good

The order matters. A merged revert alone does not work: the sync of `root` would remove the protected labels, which the guard
refuses, and so would the syncs of `argocd`, `kyverno`, `policies`, `openbao` and `app-db` (Argo CD gives up on the `argocd`
Application after 5 tries). The revert also takes `make approve-delete` away. So take the guard off first:

1. Do the two patches and the deletion of the bindings of [Emergency removal](#emergency-removal).
2. Merge the revert of the commit that added the guard.
3. Turn the sync of `root` on again:

```zsh
kubectl --kubeconfig "$K" -n argocd patch application root --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'
```

*Expected:* `root` prunes the Application `deletion-guard`, which takes its policies with it, and turns Synced;
`kubectl --kubeconfig "$K" get validatingadmissionpolicybindings` lists none of `deletion-guard-*`. The empty namespace
`deletion-guard` stays (`kubectl --kubeconfig "$K" delete namespace deletion-guard`), and OpenBao's claims keep a label that
now does nothing. `root` itself keeps its label until `make gitops-up` applies `gitops/root.yaml` again.

## What it does not cover

- **Itself.** Kubernetes exempts admission policies and bindings from admission. Argo CD puts them back.
- **Its own job.** Whoever may delete or suspend the CronJob stops approvals from ending.
- **The machines:** `make down`, a deleted VM or a wiped disk ask no API server.
- A volume claim made since the last `make gitops-up` (a lost volume that OpenBao's StatefulSet made again).
- An object without the label.
