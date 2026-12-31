# OpenBao: the cluster's secret store

Three replicas in the namespace `openbao` (chart `gitops/values/openbao.yaml`, plain manifests `gitops/openbao/`), installed by the
Argo CD Application `openbao`. Clients use `https://openbao.openbao.svc:8200` with the CA in the ConfigMap `openbao-ca` (key `ca.crt`).
There is no Ingress, no route and no web interface. Every 6 hours a [snapshot](#snapshots) goes off site, and it can be
[restored](#restore). Real secrets may go in: on 2026-12-24 the lab's snapshot was
restored from R2 into an empty cluster ([records/0015](../../records/0015-openbao-restore.md#from-r2)).

The policies and logins of services are files (`gitops/openbao/projects.yaml`): [Add a service](#add-a-service).

**Before any work on a node** (drain, reboot, upgrade, stop): check that all three replicas are voters. A Pod is Ready before its
replica has a vote, and a node lost in that window can leave the store with no leader. See [Check the voters](#check-the-voters).

## Set up

**Make the key first:** without it openbao's Pods wait, node maintenance and `make status` stop at them, and `make gitops-up`
refuses to start, because [the lab's own Secrets](#the-labs-own-secrets) come from OpenBao.

**1. The age key** (once, if `~/.config/orrery/backup-age.key` does not exist): `make backup-keygen`.

**2. The unseal key** (once for each environment; the cluster must answer):

```
make openbao-keygen
```

*Expected:* `✓ made the Secret openbao/openbao-unseal and kept ~/.config/orrery/local/openbao-unseal.key.age`. Copy that file and
`backup-age.key` off this computer: without them the store, and every snapshot of it, cannot be opened. It refuses a second time.

The key is in no Velero backup (the Secret has the label `velero.io/exclude-from-backup`): a backup would hold it beside the data
it opens. The kept copy is the only way back.

The buckets and files of the [snapshots](#set-up-the-bucket) come before the install too; without them it works, but no copy
leaves the cluster.

**3. The root CA** (once for each environment): `make openbao-ca-keygen`, then the copies
([Create the root](#create-the-root-once-for-each-environment)). The Gateway's certificate comes from OpenBao under this root.

**4. Install:**

```
make gitops-up
```

`gitops-up` puts the Secret back if a rebuild lost it, waits for an active OpenBao, publishes the CA as the ConfigMap `openbao-ca`,
and writes [the lab's own values](#the-labs-own-secrets) that the store lacks. With neither that Secret nor the kept key it
stops before it changes anything (`OpenBao has no unseal key`); if only the kept key is missing, it warns and goes on. It stops the
same way without the root CA (`there is no root CA on this computer`), then sets up [the authority](#install).

**5. The recovery key** (once for each store, after the install):

```
make openbao-recovery-keygen
```

*Expected:* `✓ OpenBao has a recovery key (one share); its encrypted copy is ~/.config/orrery/local/openbao-recovery.key.age`. Copy that
file off this computer too. It is what [Break glass](#break-glass) needs. The key is never shown. It refuses a second time: replacing a
recovery key needs the old one.

**After a rebuild** `make gitops-up` is enough (to bring the old values back, see
[restore into a new cluster](#restore-into-a-new-cluster), and keep the old recovery key). The new store has no recovery key: move the old file away and run
`make openbao-recovery-keygen` again. By hand: `make openbao-key-restore`. The data is new (empty volumes); the key is the old one.

## Check the voters

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
for i in 0 1 2; do kubectl -n openbao exec openbao-$i -c openbao -- bao status; done
```

*Expected:* each shows `Sealed false` and the same `Cluster ID`. For the votes, log in (next section) and run
`bao operator raft list-peers`: three lines, each with `Voter true`.

## Log in as the administrator

```
make openbao-login
```

*Expected:* a warning that the shell has the token, then your own shell with `BAO_ADDR` (a port-forward on a free local port),
`BAO_CACERT` and `BAO_TOKEN` in its environment. `exit` ends it: `the token is revoked (checked: OpenBao refuses it now)`. One command
instead of a shell: `scripts/openbao.sh login -- CMD...`. To write, list or replace values you do not need this:
[Write a secret](#write-a-secret).

Every program you start in that shell gets the token. Never echo it, and never put it or a value into an argument.

The repository pins no `bao` client. With one of your own, `bao ...` works as it is. Without one, use the Pod's, with this function
(the token and the standard input go by a pipe, into no argument list):

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
podbao() { { printf '%s\n' "$BAO_TOKEN"; cat; } | kubectl -n openbao exec -i openbao-0 -c openbao -- sh -c 'read -r BAO_TOKEN; export BAO_TOKEN; exec bao "$@"' sh "$@"; }
podbao operator raft list-peers </dev/null
```

Give `</dev/null` to every command that reads no standard input.

## Write a secret

A value's path is `apps/<service>/<env>/<key>` or `platform/<name>/<key>` (lowercase letters, digits and inner hyphens, at most 40
per part). Each path holds one value, in the field `value`: an ExternalSecret reads it with `key: <service>/<env>/<key>` and
`property: value`.

```
scripts/openbao.sh put apps/shop/dev/api-key
```

*Expected:* `Value (not shown):`, `The same again:`, then `✓ wrote apps/shop/dev/api-key, version 1` and
`the token is revoked (checked: ...)`. The Enter you type is not part of the value.

- **A value with several lines, or a long one,** goes by standard input, kept byte for byte, a final newline too:
  `scripts/openbao.sh put apps/shop/dev/tls-key < "$HOME/key.pem"`. From a command, `printf %s "$(openssl rand -hex 32)" | scripts/openbao.sh put ...`
  (`echo` would store its newline). A terminal cuts a typed line at 4095 bytes, so from 4000 on the prompt refuses it.
- The value must be text (UTF-8, no NUL byte). Encode anything else with `base64` first.
- **Never give a value as an argument.** The script refuses it, but your shell's history and the process list already have it: rotate it.
- **The path holds a value:** it shows the version and asks. Without a terminal (a value from a pipe) it needs `-y`:
  `... | scripts/openbao.sh -y put PATH`. If the value changed since the question, nothing is written.
- **What is there:** `scripts/openbao.sh list apps/shop/dev` (names and versions; also `list apps`, `list platform`). No command of
  the script reads a value out.
- **From Google Secret Manager:** `scripts/openbao.sh copy-from-google NAME PATH [--project ID]` copies the latest version of the
  secret `NAME` with your own `gcloud` login, by a pipe, and ends with `✓ ... have the same SHA-256`.

## Rotate a secret

```
scripts/openbao.sh rotate apps/shop/dev/api-key
```

It writes a new random value (40 characters of `A-Z a-z 0-9`; `--length 16` to `4096`), with the same question as `put`. A value that
someone else issued (a provider's API key) is not rotated this way: make the new one there, then [write it](#write-a-secret).

Then whatever uses it must follow:

- External Secrets copies it into the Kubernetes Secret at its next refresh (`refreshInterval` of the ExternalSecret).
- A Pod that reads it at start (an environment variable) needs a restart: `kubectl -n NAMESPACE rollout restart deployment NAME`.
- A password that another system holds (a database user, a provider) must be set there as well, or logins fail until it is.

*Check:* the Secret's age and the app's log. The older versions stay in OpenBao until `bao kv destroy` removes them.

## Break glass

For when the Kubernetes login is broken (the auth method or the role `bao-admin` changed or gone, the token review fails): a root
token made from the recovery key. It needs `kubectl` access to the namespace `openbao`, `backup-age.key` and
`~/.config/orrery/<env>/openbao-recovery.key.age`. Without the recovery key there is no such way in.

**1. Open generate-root.** OpenBao 2.7 refuses it without a login, and the store keeps it closed. In `gitops/values/openbao.yaml`, add
this line inside the first `listener "tcp" { ... }` (port 8200, not the metrics listener):

```
disable_unauthed_generate_root_endpoints = false
```

Open the pull request, merge it, wait for Argo CD to sync `openbao`, then delete the Pods one at a time (the active one last),
waiting after each for `kubectl -n openbao exec openbao-N -c openbao -- bao status` to say `Sealed false`. While it is open, whoever
reaches port 8200 can start or cancel an attempt; only the recovery key finishes one.

**2. The root token:**

```
make openbao-recover
```

Type `openbao-recover` to confirm. *Expected:* a warning that the shell holds a ROOT token, then your shell. Repair what broke (with
`bao`, or `podbao` from [Log in](#log-in-as-the-administrator)): for example the role `bao-admin` as
`gitops/openbao/initialize.yaml` makes it.

**3. `exit`.** *Expected:* `the token is revoked (checked: OpenBao refuses it now)`. A line with `NOT revoked` instead means the root
token may live on, and it has no end of its own; so does `a root token may exist that nobody holds`: find and revoke it now
([troubleshooting](troubleshooting.md#openbao-a-root-token-may-be-left)).

**4. Close it again:** revert the line of step 1, merge, delete the Pods one at a time. *Check:* `make openbao-login` works, and
`make openbao-recover` says `generate-root is closed`.

## Add a service

A service gets one login per environment's namespace, `<name>-<env>`, that reads `apps/data/<name>/<env>/*`; with a database also one
for the namespace `<name>-<env>-db` that reads `apps/data/<name>/<env>/db-password` only. Each is for the ServiceAccount
`external-secrets` of that one namespace, with the audience `openbao` and tokens for 10 minutes.

A service whose namespace is not `<name>-<env>` names it (`namespace:`, with one environment and `database: false`). An add-on
goes into the list `addons:` (`name`, `namespace`, `serviceAccount: external-secrets`) and gets `app-<name>`, which reads
`platform/data/<name>/*` only. No two entries may name the same namespace. A reader also needs its ServiceAccount and Role
([External Secrets](#external-secrets)).

1. Add the entry to `gitops/openbao/projects.yaml`:

   ```
   services:
     - name: shop
       environments: [dev, prod]
       database: true
   ```

2. `scripts/openbao-render.sh`, then commit `projects.yaml` and `gitops/openbao/generated/` together and open the pull request.
   `make gitops-lint` fails when the generated files are not up to date.
3. After the merge Argo CD syncs and runs the Job `openbao-config`.
   *Check:* `kubectl -n openbao logs job/openbao-config` lists `policy app-shop-dev: written` and `role app-shop-dev: written`.

The value itself is written by a person ([Write a secret](#write-a-secret)); the job writes no value.
If the job failed, run it again by syncing the Application `openbao`, or see
[troubleshooting](troubleshooting.md#openbao-the-job-openbao-config-fails).

## Remove a service

Delete its entry, render, commit and merge. The job removes the roles and policies that have no file. **The values stay** under
`apps/`; delete them by hand when nothing needs them (`bao kv metadata delete apps/<name>/<env>/<key>`).

The job removes every policy and role whose name starts with `app-` and has no file, one made by hand too. Name your own ones
otherwise. It touches nothing else.

## The lab's own Secrets

Six Kubernetes Secrets come from OpenBao. External Secrets makes them; the value lives in OpenBao.

| Secret (namespace) | Keys | Value in OpenBao | ExternalSecret in |
|---|---|---|---|
| `grafana-admin` (`monitoring`) | `admin-user` (fixed `admin`), `admin-password` | `platform/monitoring/grafana-admin-password` | `gitops/values/monitoring.yaml` |
| `alertmanager-telegram` (`monitoring`) | `bot-token`, `chat-id` | `platform/monitoring/telegram-bot-token`, `platform/monitoring/telegram-chat-id` | `gitops/values/monitoring.yaml` |
| `velero-r2-credentials` (`velero`) | `cloud` | `platform/velero/access-key-id`, `platform/velero/secret-access-key` | `gitops/velero-extra` |
| `app-db-credentials` (`app`) | `username` (fixed `app`), `password` | `apps/app/local/db-password` | `gitops/app-db` |
| `app-secrets` (`app`) | `DB_USER`, `DB_PASSWORD`, `STATS_PASS` | `apps/app/local/db-password`, `apps/app/local/stats-pass` | `gitops/app-extra` |
| `app-db-backup-s3` (`app`) | `ACCESS_KEY_ID`, `ACCESS_SECRET_KEY`, `REGION` (fixed `auto`) | `apps/app/local/backup-access-key-id`, `apps/app/local/backup-secret-access-key` | `gitops/app-db` |

Never from OpenBao: `repo-orrery` (Argo CD needs it first), `openbao-unseal`, `openbao-snapshot-s3` and the age key.

**Who writes the values:** `make gitops-up`, through `scripts/openbao.sh seed`. For each value OpenBao lacks it takes the live
Secret's, else the file's (`grafana-admin-password`, `backup-s3.env`, `telegram.env`), else, for passwords, a new random one. It never replaces a
value. A file that differs from OpenBao is named, with the command that replaces the value. Without `backup-s3.env` and without
live Secrets the R2 keys are not written and their two ExternalSecrets stay not ready; the same for the alert bot without
`telegram.env` ([alerts](alerts.md)). You can run it alone:

```
scripts/openbao.sh seed
```

**The Secrets stay** when an ExternalSecret, the operator, OpenBao or this setup is removed (`creationPolicy: Orphan`,
`deletionPolicy: Retain`). Argo CD calls a store or an ExternalSecret `Healthy` even when it is not ready, so that one failed read
does not hold back every later add-on: look at the alerts and at `kubectl get externalsecrets -A`.

**OpenBao's CA** is the ConfigMap `openbao-ca` in `openbao`, `monitoring`, `velero` and `app`. The CA lasts 10 years. When
cert-manager renews it (or you replace it), run `make gitops-up` again: until then the stores fail to verify OpenBao once its own
certificate is issued by the new CA. The Secrets keep their values, and `SecretStoreNotReady` fires.

### Change one value

The `kubectl` commands here and below need the lab's kubeconfig in this terminal:

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
```

1. Write it (the old version stays in OpenBao):

```
scripts/openbao.sh put apps/app/local/stats-pass
```

2. Copy it into the Secret now (else within an hour):

```
kubectl -n app annotate externalsecret \
  app-secrets force-sync=now-1 --overwrite
```

*Expected:* `externalsecret.external-secrets.io/app-secrets annotated`. A later run needs another word than `now-1`.

3. Restart what reads it at start:

| Value | Also do |
|---|---|
| Grafana's password | `kubectl -n monitoring rollout restart deployment/monitoring-grafana`; put the same into `grafana-admin-password` |
| an R2 key | do not use these three steps: [Rotate the R2 token](operate.md#rotate-the-r2-token) has the whole order |
| `stats-pass` | restart the app's backend |
| the database password | it is in two Secrets: refresh `app-db-credentials` as well as `app-secrets` in step 2; label the Secret `cnpg.io/reload=true` once ([restore into a new cluster](#restore-into-a-new-cluster), step 9), so CloudNativePG sets it in PostgreSQL; restart the app's backend |

### A running lab, after the change that moved the Secrets

The change arrives in two merges: first Argo CD's health setting for stores and ExternalSecrets (its `argocd` Pods restart once),
then the stores and ExternalSecrets. Argo CD applies both by itself. **You type nothing into OpenBao.**

From the second merge until you run `make gitops-up`:

- every Application stays `Synced` and `Healthy`; the five Secrets keep their values and nothing restarts;
- each Secret gets the label `reconcile.external-secrets.io/managed`;
- the three stores and five ExternalSecrets are not `Ready`;
- after 15 minutes eight warnings fire and stay until `gitops-up` has run: `ExternalSecretNotReady` five times,
  `SecretStoreNotReady` three times. Run it within that time and none fires;
- once, for some seconds (3 to 15 seen on kind), the StorageClass `longhorn-single` does not exist while it moves from the
  Application `app-db` to `openbao`. Volumes that exist are not touched.

The second merge waits until the first is on the lab. It is when this prints `2`:

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
kubectl -n argocd get configmap argocd-cm -o yaml |
  grep -c '^  resource.customizations.health.external-secrets.io_'
```

Start no database restore while the second one syncs. Then, with `main` pulled:

```
git pull
make gitops-up
```

*Expected, among its lines:* `published OpenBao's CA`, seven lines `taken from the live Secret`, then
`OpenBao has the lab's own values (7 written now)` and `every Application is Synced and Healthy`.

```
kubectl get secretstores -A
kubectl get externalsecrets -A
```

*Expected:* three stores (`app`, `monitoring`, `velero`) with the status `Valid`, five ExternalSecrets with `SecretSynced`, and every
`READY` is `True`.

```
scripts/openbao.sh seed
```

*Expected:* `OpenBao has the lab's own values (0 written now)`, `the token is revoked` and `2 checks passed`.

```
kubectl -n argocd get applications | grep -vc 'Synced.*Healthy'
```

*Expected:* `1`, the heading of the table. A higher number counts Applications that are not ready.

### A rebuild

What it needs: `backup-age.key`, `openbao-unseal.key.age`, `backup-s3.env`, `grafana-admin-password` and, for alerts, `telegram.env` in `~/.config/orrery/`, the
deploy key, and both files of the [root CA](#the-certificate-authority) (`openbao-ca-root.crt` and `openbao-ca-root.key.age`): the new
store gets a new intermediate, and the Gateway its certificate from it.

- **To keep the values of the lost store,** follow [Restore into a new cluster](#restore-into-a-new-cluster) from its first step: it
  holds the whole order, from the lost cluster to the running app.
- **To start with new values,** build the cluster, then `make gitops-up`. The new store is empty, so it gets the files' values and
  new random passwords.

## External Secrets

The operator that copies a value from OpenBao into a Kubernetes Secret (Application `external-secrets`, chart 2.15.0, namespace
`external-secrets`: controller and webhook, one replica each). It makes [the lab's own Secrets](#the-labs-own-secrets).

A store belongs to one namespace (`SecretStore`): there is no `ClusterSecretStore`, `ClusterExternalSecret`, `PushSecret` or
`ClusterGenerator`. It logs in with that namespace's ServiceAccount `external-secrets`:

| Namespace | Role | Reads |
|---|---|---|
| `monitoring` | `app-monitoring` | `platform/data/monitoring/*` |
| `velero` | `app-velero` | `platform/data/velero/*` |
| `app` | `app-app-local` | `apps/data/app/local/*` |

The stores and ServiceAccounts of `monitoring` and `velero` come from the chart `secret-store`: [Two stores come from a chart](#two-stores-come-from-a-chart).

The app's path says `local`; the same entry applies with `ORRERY_ENV=ovh`, to that cluster's own store.

**What it may do in the cluster: treat the controller's Pod as cluster admin.** It creates and reads Secrets in every namespace (it
cannot know beforehand where an ExternalSecret will be). So it can make a token Secret for **any** ServiceAccount and read the token,
and it can read `openbao/openbao-unseal`. The chart's right to make tokens through the API for any ServiceAccount is switched off and
each reader namespace grants it for its own `external-secrets` (`gitops/values/monitoring.yaml` and `velero.yaml`,
`gitops/app-db/openbao-reader.yaml`): that closes the direct route only. The chart cannot switch off the namespaced generators:
their CRDs are installed, and the controller may read them.

**The webhook's certificate** is cert-manager's: the Certificate `external-secrets-webhook` from the self-signed Issuer
`external-secrets-selfsigned` (`gitops/external-secrets/issuer.yaml`), its CA put into the two webhook configurations by
cert-manager. There is no certificate controller of the chart. At a renewal (yearly) the webhook can be refused for about a minute,
until the kubelet shows the new files to its Pod.

**A new reader** needs three things in one pull request: the entry in `gitops/openbao/projects.yaml` ([Add a service](#add-a-service)),
the ServiceAccount `external-secrets` with `automountServiceAccountToken: false`, and the Role and RoleBinding
`external-secrets-token`, as in `gitops/app-db/openbao-reader.yaml`. Its SecretStore names OpenBao's CA in the namespace
(the ConfigMap `openbao-ca`: add the namespace to `publish_ca` in `scripts/openbao.sh`).

**Check it:**

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
kubectl -n argocd get application external-secrets
kubectl -n external-secrets get pods
kubectl get secretstores,externalsecrets -A
```

*Expected:* `Synced` and `Healthy`; two Pods `Running` and Ready; every store and ExternalSecret `Ready` `True`.

| What you see | Meaning |
|---|---|
| ExternalSecret `SecretSyncedError` | the login or the path is refused, the key is missing, or OpenBao is away: `kubectl -n NAMESPACE describe externalsecret NAME`, then [troubleshooting](troubleshooting.md#openbao-an-externalsecret-is-not-ready). The Secret made before stays, with its old value |
| SecretStore `InvalidProviderConfig` | the role, the ServiceAccount's Role (`external-secrets-token`), the CA or the network: `describe` it |
| `failed calling webhook "validate.externalsecret..."` | the webhook is not running or not reachable: `kubectl -n external-secrets get pods` |
| the webhook's Pod stays `ContainerCreating`, or `x509: certificate signed by unknown authority` | `kubectl -n external-secrets describe certificate external-secrets-webhook`; cert-manager must be healthy |

**Before the merge that installs or changes the readers:** the config job removes every `app-` policy and role that has no file, so
look for hand-made ones first. In the shell of [Log in as the administrator](#log-in-as-the-administrator):

```
podbao policy list </dev/null
podbao list auth/kubernetes/role </dev/null
```

*Expected:* no name starting with `app-` that you made by hand (before the first merge: none at all). `permission denied` on both
commands means: no login in this shell.

**After the merge:** the webhook itself must refuse a store that borrows another namespace's account. Nothing is created:

```
kubectl apply --dry-run=server -f - <<'EOS'
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata: {name: dry-run, namespace: app}
spec:
  provider:
    vault:
      server: https://openbao-active.openbao.svc:8200
      path: apps
      version: v2
      auth:
        kubernetes: {mountPath: kubernetes, role: app-app-local, serviceAccountRef: {name: external-secrets, namespace: openbao}}
EOS
```

*Expected:* `admission webhook "validate.secretstore.external-secrets.io" denied the request: ... namespace should either be empty or
match the namespace of the SecretStore`. `failed calling webhook` instead means the API server cannot reach it or does not trust its
certificate. A throwaway cluster could not prove the two CiliumNetworkPolicies (`apiserver`, `webhook-apiserver`), Argo CD's sync or
the alerts in the running Prometheus: check the Application, the two Pods, this command and `ExternalSecretsDown` being quiet.

**Remove it:** delete every ExternalSecret and SecretStore first, while the operator runs (their finalizers need it, and its webhook
must answer a delete); the Secrets stay. Then delete
`gitops/apps/templates/external-secrets.yaml` in git (the Application is [protected](deletion-guard.md): approve its prune) and
`kubectl delete namespace external-secrets`. The CRDs stay
(`kubectl get crd -o name | grep external-secrets.io`); `make gitops-down` removes all of it.

### Two stores come from a chart

The Applications `monitoring` and `velero` each take `secret-store` from `ghcr.io/lodestar-platform/charts` as their last source
(values in `gitops/values/monitoring-secret-store.yaml` and `velero-secret-store.yaml`): the SecretStore `openbao` and the
ServiceAccount `external-secrets`. The ExternalSecrets and the Roles and RoleBindings `external-secrets-token` stay here
(`gitops/values/monitoring.yaml`, `gitops/values/velero.yaml`, `gitops/velero-extra`). `scripts/addons.sh verify` checks the chart's
signature and its lock line. For a new version change `targetRevision` in both Applications, then:

```
scripts/addons.sh lock
```

**The switch of an Application takes two pull requests, never one.** `root` changes the Application's sources, the Application reads
its files from git itself, and both follow `main`. In one commit, the Application can see the old objects gone before it has the new
source, and `prune` deletes the store and the ServiceAccount. So:

1. **First pull request:** adds the source and keeps the old objects. Argo CD shows the warning `RepeatedResourceWarning` for both and
   applies the last source's.
2. **Read the live Application** (the lab must be running; not around 03:00 UTC, when Velero backs up). `APP` is `monitoring` or
   `velero`, and the namespace has the same name:

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
APP=monitoring
kubectl -n argocd get application "${APP}" \
  -o jsonpath='{.status.sync.status}{"\n"}{.spec.sources[*].chart}{"\n"}{range .status.conditions[*]}{.type}{": "}{.message}{"\n"}{end}'
kubectl -n "${APP}" get secretstore openbao
```

*Expected:* `Synced`, the Application's own chart and `secret-store`, two `RepeatedResourceWarning` lines, and the store `Valid`.

3. **Second pull request:** removes the old store and ServiceAccount. Merge it only after step 2.

**Way back:** revert the second pull request, wait until the Application is `Synced` again, then revert the first. Never both at once.
After the first one's revert, it can show `ComparisonError: ... set kind to secret-manager, openbao or infisical` until `root` has
taken the source out: the values file is already gone from git. Nothing is deleted meanwhile.

## The weekly comparison

The CronJob `openbao-config-check` (Mondays) compares the live `app-` policies and roles with the files and changes nothing: it logs
in as `bao-config-check`, which can only list, and read what starts with `app-`. A difference fails its Job and raises the alert
`KubeJobFailed` (after 15 minutes). Argo CD shows the CronJob as Healthy either way, so the repair is not blocked.

1. *Read it:* `kubectl -n openbao get jobs`, then `kubectl -n openbao logs job/<the failed job>`, one line per difference.
2. Find out who changed it, in the audit log of all three replicas (each logs the requests it served itself):

   ```
   for i in 0 1 2; do kubectl -n openbao logs openbao-$i -c openbao; done | grep -E '"(sys/policies/acl|auth/kubernetes/role)/app-'
   ```

3. Repair: sync the Application `openbao` (the UI's **Sync**, or
   `kubectl -n argocd patch application openbao --type merge -p '{"operation":{"sync":{}}}'`). The job puts the files back.
4. Check again: `kubectl -n openbao create job --from=cronjob/openbao-config-check check-now`, and read its log (nothing).
5. Delete the failed Job and the check, or the alert stays: `kubectl -n openbao delete job <the failed job> check-now`.

A difference you cannot explain is an incident: do steps 1 and 2 before step 3, which overwrites what was changed.

## What bao-config can do

**bao-config is as powerful as the administrator: guard who may create Pods in `openbao`** (and tokens for its ServiceAccount).
It may write a policy `app-x` with any content, and a role `app-x` with any policies, `bao-admin` included, for any namespace.
OpenBao 2.7.4 cannot limit the policy names of a role to a prefix.

What it refused on a real run: a role for another or a second ServiceAccount, another audience, a `token_ttl` or
`token_max_ttl` over 10 minutes, any field beyond the six the files use, its own policy and role, `bao-admin`'s, and every read
under `apps/` and `platform/`. It accepts a role that **leaves out** the audience or the lifetimes (the weekly comparison shows such
a role). These limits stop mistakes, not someone who holds the login.

An OpenBao namespace of its own would bound it (tried once on kind: a child's `bao-config` could not reach the root namespace, even
with a `path "*"` policy). The store does not use namespaces; that would be a change of the layout.

## A store made before the config job

The first start makes the policies and roles `bao-config` and `bao-config-check`. A store that was made before has none of them,
and the jobs' logins fail. A store made before the snapshots came has both, without the lines for `bao-snapshot`, and then the job
`openbao-config` cannot set up the snapshots. In both cases write them once, **before** you merge or deploy the change that needs them,
[logged in as the administrator](#log-in-as-the-administrator). Without a `bao` client of your own, define `podbao` as described
there and write `podbao` for `bao`, with `</dev/null` after the two `write auth/...` commands. For a store that only lacks the snapshot
lines, the two `policy write` commands are enough. *Expected:* `Success! Uploaded policy: bao-config`, the same for `bao-config-check`;
at the end `exit`, and `the token is revoked (checked: OpenBao refuses it now)`.

```
bao policy write bao-config - <<'POLICY'
path "sys/policies/acl" { capabilities = ["list"] }
path "sys/policies/acl/app-*" { capabilities = ["create","read","update","delete"] }
path "auth/kubernetes/role" { capabilities = ["list"] }
path "auth/kubernetes/role/app-*" {
  capabilities = ["create","read","update","delete"]
  allowed_parameters = {
    "bound_service_account_names" = [["external-secrets"]]
    "bound_service_account_namespaces" = []
    "audience" = ["openbao"]
    "token_policies" = []
    "token_ttl" = [600]
    "token_max_ttl" = [600]
  }
}
path "sys/policies/acl/bao-snapshot" { capabilities = ["create","read","update","delete"] }
path "auth/kubernetes/role/bao-snapshot" {
  capabilities = ["create","read","update","delete"]
  allowed_parameters = {
    "bound_service_account_names" = [["bao-snapshot"]]
    "bound_service_account_namespaces" = [["openbao"]]
    "audience" = ["openbao"]
    "token_policies" = [["bao-snapshot"]]
    "token_ttl" = [600]
    "token_max_ttl" = [600]
  }
}
POLICY
bao write auth/kubernetes/role/bao-config bound_service_account_names=bao-config bound_service_account_namespaces=openbao audience=openbao token_policies=bao-config token_ttl=10m token_max_ttl=10m
bao policy write bao-config-check - <<'POLICY'
path "sys/policies/acl" { capabilities = ["list"] }
path "sys/policies/acl/app-*" { capabilities = ["read"] }
path "auth/kubernetes/role" { capabilities = ["list"] }
path "auth/kubernetes/role/app-*" { capabilities = ["read"] }
path "sys/policies/acl/bao-snapshot" { capabilities = ["read"] }
path "auth/kubernetes/role/bao-snapshot" { capabilities = ["read"] }
POLICY
bao write auth/kubernetes/role/bao-config-check bound_service_account_names=bao-config-check bound_service_account_namespaces=openbao audience=openbao token_policies=bao-config-check token_ttl=10m token_max_ttl=10m
```

## The certificate

`openbao-tls` is signed by the lab CA through the ClusterIssuer `orrery-bootstrap-ca`: OpenBao's own certificate never comes from
OpenBao. Only the namespace `openbao` may use that issuer (`gitops/policies/certificate-issuers.yaml`). cert-manager renews it 30 days before it ends. The kubelet updates the mounted file (within about a minute), and the
container `reload-certificate` sends OpenBao a SIGHUP. No restart. *Check:* `kubectl -n openbao logs openbao-0 -c reload-certificate`
says `the certificate changed: told OpenBao to reload it`.

## The certificate authority

The Gateway's certificate (`*.orrery.test`) comes from OpenBao, in two levels. cert-manager asks for it through the ClusterIssuer
`orrery-ca`, which only the namespace `gateway-system` may use. OpenBao's own certificate comes from the lab CA in the cluster, never
from here ([The certificate](#the-certificate)). A lab that ran before this change: [the switch](#switch-a-running-lab-once).

| Level | Key | Lives | Signs |
|---|---|---|---|
| root | `~/.config/orrery/<env>/openbao-ca-root.key.age` (age, mode 600), never in the cluster | 10 years | intermediates only (one level) |
| intermediate | inside OpenBao, mount `pki`, never leaves it | 2 years | server use; names under `orrery.test`, no IP address |
| role `orrery-gateway` | | certificates of 90 days at most | `orrery.test`, its subdomains and wildcards; server use; EC P-256 |

The root and the intermediate both carry the name constraints (critical): DNS names under `orrery.test` only, no IPv4 or IPv6
address, no mailbox. So even somebody who holds the root's key can name nothing else to a browser that trusts the root. The role
alone does not refuse an e-mail name such as `x@orrery.test`: OpenBao signs it, and whoever verifies the certificate rejects it
(the one permitted mailbox host, `orrery.invalid`, does not exist).

cert-manager's login is the Kubernetes role `issuer-cert-manager` (ServiceAccount `cert-manager/openbao-issuer`, audience
`vault://orrery-ca`), with the policy `issuer-cert-manager`: `update` on `pki/sign/orrery-gateway` and nothing else. The config job
does not touch them (they do not start with `app-`). OpenBao lets cert-manager's controller in on port 8200, and no other Pod of that
namespace. ACME is off. No certificate names a CRL or OCSP address, because nothing serves
them: a certificate cannot be revoked in a way a client sees; it ends after 90 days.

### Create the root (once for each environment)

The whole way, in this order: the lab is healthy, create, copy, install, status, export, import in the browser. It takes a few
minutes, and no certificate in use changes. On a new lab, make the root and its copies before `make gitops-up`: it stops without the
root, and runs the install itself. Run everything in the orrery folder on `main`, after `git pull`. The outputs are those of
the lab on 2026-12-25; every command first prints the frame with its name, the environment and the commit.

**1. The lab is healthy.** A new terminal does not know the cluster, so it is named first:

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
kubectl -n argocd get applications
kubectl -n openbao get certificate openbao-tls
```

*Expected:* every application `Synced` and `Healthy` (22 on that day), and the certificate `True`:

```
NAME          READY   SECRET        AGE
openbao-tls   True    openbao-tls   29h
```

`connect: connection refused` on `localhost:8080`: the first line was left out
([troubleshooting](troubleshooting.md#kubectl-the-connection-to-the-server-localhost8080-was-refused)).

**2. Create.** This step needs no cluster. It needs `~/.config/orrery/backup-age.key` (`make backup-keygen`).

```
make openbao-ca-keygen
```

*Expected:*

```
✓ made the root CA: ~/.config/orrery/local/openbao-ca-root.crt and its encrypted key ~/.config/orrery/local/openbao-ca-root.key.age; copy both off this computer
✓ 1 check passed (0s)
```

**3. Copy, before the install.** Copy both files and `backup-age.key` off this computer, and keep `backup-age.key` and the encrypted
root key in **separate places**: together they are the CA.

The command refuses when either file exists. With exactly one of the two files, it and `install` say what to do:
put your copy of the other back; if there never was one, a `create` was cut off and nothing was signed, so move the file away and
create again.

The key is needed only when an intermediate is signed. So it (and `backup-age.key`) may be kept off this computer: `install` with
nothing to sign, `status`, `reissue` and `make gitops-up` then work with the certificate alone (`gitops-up` says in one line that the key is
not there). When a new intermediate is needed, they stop before OpenBao makes a key and name the command to run once the key is back.

### Install

```
make openbao-ca-install
```

*Expected*, in about a second:

```
openbao.sh: warning: the command has the token in BAO_TOKEN, with BAO_ADDR and BAO_CACERT: every program started there gets it. It is revoked when the command ends (1 hour at most).
openbao-ca.sh: wrote the pki engine
openbao-ca.sh: wrote the engine's longest lifetime (90 days)
openbao-ca.sh: wrote the intermediate CA
openbao-ca.sh: wrote the default issuer
openbao-ca.sh: wrote the role orrery-gateway
openbao-ca.sh: wrote the policy issuer-cert-manager
openbao-ca.sh: wrote the login issuer-cert-manager
✓ OpenBao signs for orrery.test (7 written now)
✓ 1 check passed (1s)
openbao.sh: the token is revoked (checked: OpenBao refuses it now)
```

The warning is normal here and in `status`: the command works with an administrator's token, and the last line says that it is gone.
Without that last line, see [troubleshooting](troubleshooting.md#openbao-a-root-token-may-be-left). A second run: `nothing to write`.

The intermediate's request is checked (name, key, no extension, signature) before the root signs it, and what OpenBao holds afterwards
is verified against the root. `make gitops-up` runs the same.

### Export and import in the browser

```
make ca-export
```

*Expected*, with the full path, as long as the lab CA still signs the Gateway's certificate:

```
✓ wrote 2 CA certificates (orrery lab CA; orrery OpenBao root CA (local)) to ~/.local/state/orrery/local/orrery-ca.crt
```

As soon as the lab CA signs nothing but OpenBao's own certificate, it is left out, and the line says so:

```
ca.sh: orrery lab CA is left out: it signs only OpenBao's own certificate now
✓ wrote 1 CA certificate (orrery OpenBao root CA (local)) to ~/.local/state/orrery/local/orrery-ca.crt
```

The export needs only the root's files, so it may run before or after the install. A browser needs the root **before** OpenBao signs
anything it shows. Keep the lab CA beside it until the [switch](#switch-a-running-lab-once) is done.

**Brave, Chrome and Chromium.** The file picker does not show `~/.config`, so copy the certificate first (the `.crt`, never the key):

```
cp ~/.config/orrery/local/openbao-ca-root.crt ~/Downloads/
openssl x509 -in ~/.config/orrery/local/openbao-ca-root.crt -noout -fingerprint -sha256
```

1. Open `brave://certificate-manager` (`chrome://certificate-manager`), then **Local certificates**, **Installed by you**.
2. Beside **Trusted Certificates**, press **Import** and choose the file in `~/Downloads`.

*Expected:* the list shows `orrery OpenBao root CA (local)` with its SHA-256, the same as the command printed (without the colons).
The lab CA may be missing from this list: it can be under the certificates imported from the system, or was never imported.

**Firefox** (not tried yet): **Settings**, **Privacy & Security**, **Certificates**, **View Certificates**, **Authorities**, **Import**,
then tick **Trust this CA to identify websites**.

**Check it** with the app, the only site that uses this certificate. `app.orrery.test` has no DNS record, so the command names the address:

```
curl --cacert ~/.local/state/orrery/local/orrery-ca.crt --resolve app.orrery.test:443:10.231.0.210 \
  -sS --max-time 20 -o /dev/null -w '%{http_code}\n' https://app.orrery.test/api/v1/health
```

*Expected:* `200`. Argo CD, Grafana and the other UIs open through a port on your own computer, with certificates of their own: a warning
there says nothing about this CA.

### Switch a running lab (once)

The local lab's Gateway certificate moved from the lab CA to OpenBao on 2026-12-25; a new build starts on OpenBao. To undo it, see
[Way back](#way-back).

### Status and renewal

```
make openbao-ca-status
```

*Expected* (between the same two token lines as in `install`):

```
root: from 2026-12-25 14:14:48Z, ends 2036-12-22 14:14:48Z
intermediate (default): from 2026-12-25 14:36:02Z, ends 2028-12-24 14:36:02Z
leaf gateway-system/orrery-gateway-tls: from 2026-12-25 14:52:45Z, ends 2027-03-25 14:53:15Z
  signed by CN=orrery OpenBao intermediate CA (local)
  it comes from OpenBao
✓ the intermediate has over 120 days left
```

The two lines under `leaf` say who signed the Gateway's certificate, and whether it comes from OpenBao. `it does not come from
OpenBao` is right before the switch and after the way back; else run `make openbao-ca-reissue`. Before the install, the command ends
red with `✗ there is no intermediate in use: make openbao-ca-install`, and make adds its `Error 1`: nothing is broken, run the install.

cert-manager renews the Gateway's certificate by itself, 30 days before it ends. While OpenBao is down a request waits, the old
certificate stays in use, and the request goes on when OpenBao is back. cert-manager does not watch OpenBao: an issuer that was Ready
stays `True` until cert-manager looks again, so OpenBao's own [alerts](#alerts) report an outage first. The others are
[`ClusterIssuerNotReady`](#alert-clusterissuernotready), and `CertificateExpiringSoon` 14 days before the end.

Under 120 days it exits 1. The CronJob `openbao-pki-check` (Mondays) looks at the same
ends and fails below 120 days (root: a year), and without an engine: alert `KubeJobFailed`. It reads what OpenBao serves without a login.

Renew the intermediate before it has under 90 days left (from then on OpenBao refuses a 90-day certificate):

```
scripts/openbao-ca.sh install --renew
```

A second intermediate is made and signs from now on; the old one stays, and its certificates stay valid. Run `make openbao-ca-reissue`:
it takes a certificate from the new one and verifies it against the root. Then the old issuer can go (certificates it signed stay
valid: they carry it with them), and it should, or the weekly check keeps failing on it: `status` shows its id, then [logged in as the administrator](#log-in-as-the-administrator)
`bao delete pki/issuer/<id>`.

**After a restore** of a snapshot, run `make openbao-ca-install` and then `make openbao-ca-status`: the store holds the issuers,
role and login of the snapshot's time, and without the login cert-manager gets no certificate. The one in use stays.

**After a rebuild** the new store gets a new intermediate (`make gitops-up` asks for the root key). The old cluster's intermediate
stays valid until it ends: nothing can revoke it, and only its destroyed store held its key.

### Way back

To the lab CA, for the Gateway's certificate. Nothing in OpenBao has to be removed for it. The lab CA must be in the browser: export
it from the cluster and import it as above when you took it out:

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
kubectl -n cert-manager get secret orrery-ca \
  -o jsonpath='{.data.tls\.crt}' | base64 -d > ~/Downloads/orrery-lab-ca.crt
```

**1.** In `gitops/gateway/ca.yaml` and `gitops/gateway/ovh/ca.yaml`, give the ClusterIssuer `orrery-ca` this `spec` again (in place of
`vault:` and all below it), and merge it. A change by hand in the cluster would be undone by Argo CD:

```
spec:
  ca:
    secretName: orrery-ca
```

**2.** Wait until the issuer is the old one again and Ready, then export **first**, so curl and the probe know both CAs before the
certificate changes. Too early, the export leaves the lab CA out and the reissue ends green with OpenBao's signer:

```
kubectl wait clusterissuer/orrery-ca --timeout=10m \
  --for=jsonpath='{.spec.ca.secretName}'=orrery-ca
kubectl wait clusterissuer/orrery-ca --timeout=5m --for=condition=Ready
make ca-export
make openbao-ca-reissue
```

*Expected:* `condition met` twice, `wrote 2 CA certificates (orrery lab CA; orrery OpenBao root CA (local))`, then `✓ signed by CN=orrery lab CA` and
`✓ it verifies for orrery.test against CN=orrery lab CA`.

**The engine** may go only after that: while `orrery-ca` signs through OpenBao, the next renewal depends on it, and without it the
Gateway's certificate ends within 90 days. Logged in as the administrator: `bao secrets disable pki`,
`bao delete auth/kubernetes/role/issuer-cert-manager` and `bao policy delete issuer-cert-manager`. This destroys the intermediate's
key; `install` makes a new one. The weekly check fails from then on: take `gitops/openbao/pki-check.yaml` out as well.

### A new root, or a lost root key

The root's key signs only when an intermediate is made. **Lost** (the file or `backup-age.key`): what exists keeps working until the
intermediate ends, and no new intermediate can be made. Move both root files away, then `make openbao-ca-keygen`. Import the new root in the browser
**before** the next step, because every renewal after it comes from the new root. Then `make openbao-ca-install` (it makes a new
intermediate under the new root), `make openbao-ca-reissue` and `make ca-export`. Until the reissue the Gateway shows a certificate of the old root.
The same for a root that ends.

**Stolen** (the key file and `backup-age.key` in somebody else's hands): first remove the old root from **every** browser and system
that trusts it. Only then make the new one, as above. Until the old root is gone everywhere, the thief can sign any name under
`orrery.test` for those browsers.

## Snapshots

The CronJob `openbao-snapshot` (every 6 hours, `gitops/openbao/snapshot.yaml`) takes a Raft snapshot with a login that can do
nothing else, checks that it is whole, encrypts it with [age](https://age-encryption.org) to the public recipient of
`backup-age.key`, and uploads it as `openbao/<build id>/<UTC time>.snap.age` to a bucket of its own in Cloudflare R2. The plaintext is
only ever in the Pod's memory. The build id is the first 8 characters of the `kube-system` UID: each cluster has its own folder. The
job overwrites and deletes nothing: the bucket's own rules keep a copy 30 days and remove it after 35. Each run downloads `age` from
its GitHub release and checks its SHA-256. The snapshot may be at most about 60 MiB (the memory volume is 128 MiB and holds the
plaintext and the encrypted file): past that the job fails, and the alert says so.

A snapshot opens with `backup-age.key`, and its data only with the **same unseal key**. Without either it is lost.

### Set up the bucket

Once, in the Cloudflare dashboard. R2 has no write-only key: a key that can write can also read and delete, so the copies are
protected by the bucket's lock, not by the key. Do not reuse the bucket of the database backups: its scripts delete old copies.

The names below are those of the dashboard on 2026-12-25.

**Create the bucket**

1. In the menu on the left: **Storage & databases**, then **R2 Object Storage**. Click **Create bucket**.
2. Name: `openbao-snapshots`. It can't be changed later. A bucket only for OpenBao. Location: **Automatic**. Storage class: **Standard**
   (Infrequent Access charges for every read, and the restore tests read).
3. Click **Create bucket**. The dashboard opens the new bucket. It is private from the start; leave it so.

**Lock the copies for 30 days**

4. You are on the bucket's **Objects** tab. Open the **Settings** tab beside it: both rules are made there. (Later: **R2 Object Storage**,
   click the bucket's name, **Settings**.)
5. The list on the right of the page jumps to each section. Click **Bucket Lock Rules**, then **Add** in that section.
6. Name: `keep-30-days`. Scope: **All objects in this bucket**. The retention period starts as **Indefinite**: change it to **Days** and
   enter **30**, or no snapshot can ever be deleted. Save. A locked copy can be neither deleted nor overwritten.

**Delete them after 35 days**

7. Still in **Settings**: click **Object Lifecycle Rules** in the list on the right, then **Add** in that section.
8. Fill in the window that opens, then click **Save changes**:
   - **Object lifecycle rule is enabled:** on.
   - **Rule name:** `delete-after-35-days`.
   - **Apply to objects with the following prefix:** empty, which means every object.
   - **Delete uploaded objects after:** ticked, **35** **Days**. Not 30: the lock must have ended before the deletion starts.
   - The two other boxes: not ticked.
9. Leave the rule that is already there, `Default Multipart Abort Rule`.

*Check:* **Settings** shows one lock rule with 30 days and two lifecycle rules, all **Enabled**.

**Create the two keys**

10. Go back to **R2 Object Storage** in the menu on the left, to the page that lists the buckets. Click **Manage R2 API Tokens**, then
    **Create Account API token** (a user token stops working when that user leaves).
11. The upload key. Name: `openbao-snapshot-upload`. Permission: **Object Read & Write**. Buckets: the page starts on
    **Apply to all buckets**; choose **Apply to specific buckets only** and this one bucket. No expiry: with one the
    snapshots stop on that day. No IP filter.
12. The page now shows, **once**, the access key ID, the secret access key and the S3 endpoint
    (`https://<account id>.r2.cloudflarestorage.com`). Put them into the password manager before you leave the page. The ID (32 characters)
    and the secret (64) belong together. The token value on the same page is not needed.
    **Fill and [test](#test-the-two-keys) the file of the first token before you create the second: on the first setup the values were mixed up.**
13. The restore key, the same way. Name: `openbao-snapshot-restore`. Permission: **Object Read only**. The same one bucket
    (the page starts on **Apply to all buckets** again).

*Check:* look in the list of tokens for others with **Admin Read & Write** or **All buckets**: such a token can also remove the lock, so
the lock does not protect against its loss.

Then the two files, one `NAME=value` a line, mode 600, read and never sourced:

```
install -m 600 /dev/null $HOME/.config/orrery/openbao-snapshot-s3.env
install -m 600 /dev/null $HOME/.config/orrery/openbao-restore-s3.env
```

In each, with an editor: `S3_ENDPOINT`, `S3_BUCKET`, `S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY`. The upload key goes into
`openbao-snapshot-s3.env`, the read-only key into `openbao-restore-s3.env`. No quote, backslash or space in a value. Keep a copy of
both (a password manager); a lost file is replaced by a new token.

*Check,* without showing a value (each file lists the four names):

```
grep -o '^[A-Z0-9_]*=' "$HOME/.config/orrery/openbao-snapshot-s3.env"
grep -o '^[A-Z0-9_]*=' "$HOME/.config/orrery/openbao-restore-s3.env"
```

Then [test both keys](#test-the-two-keys), and run `make gitops-up`. *Expected:* `✓ made the Secret openbao/openbao-snapshot-s3 (not printed): ...`. Without the upload file it
warns, makes no Secret and succeeds; the job then fails (`without the Secret openbao-snapshot-s3 ...`) and `OpenBaoSnapshotMissing`
fires. After changing the file, run `make gitops-up` again. Finish with [a snapshot now](#snapshot-now) and
[a fetch](#restore): that proves both keys.

### Test the two keys

Before `make gitops-up`, and after every change of a key: a read and a write with each file, straight to R2. It needs no cluster and
prints no key. The write leaves a file of 9 bytes below `key-test/` in the bucket, which the lock keeps and the lifecycle rule removes.

```
r2test() {
  local f="$HOME/.config/orrery/$1" e b k s u n body
  get() { sed -n "s/^$1=//p" "$f" | tail -n 1; }
  e=$(get S3_ENDPOINT) b=$(get S3_BUCKET) k=$(get S3_ACCESS_KEY_ID) s=$(get S3_SECRET_ACCESS_KEY)
  echo "== $1: bucket $b"
  body=$(mktemp); printf 'key test\n' > "$body"
  for n in read write; do
    if [ "$n" = read ]; then u="${e%/}/${b}?list-type=2&max-keys=1"; set -- -H "x-amz-content-sha256: $(printf '' | sha256sum | cut -d' ' -f1)"
    else u="${e%/}/${b}/key-test/$(date -u +%Y%m%dT%H%M%SZ).txt"; set -- -T "$body" -H "x-amz-content-sha256: $(sha256sum < "$body" | cut -d' ' -f1)"; fi
    printf '%s: ' "$n"
    printf 'url = "%s"\nuser = "%s:%s"\naws-sigv4 = "aws:amz:auto:s3"\n' "$u" "$k" "$s" | curl -q -s -K - --max-time 30 -o "$body.out" -w '%{http_code} ' "$@"
    sed -n 's/.*<Code>\([A-Za-z]*\)<\/Code>.*/\1/p' "$body.out" 2>/dev/null; echo
  done
  rm -f "$body" "$body.out"
}
r2test openbao-snapshot-s3.env
r2test openbao-restore-s3.env
```

*Expected:* the upload key reads and writes, the restore key only reads.

```text
== openbao-snapshot-s3.env: bucket <your bucket>
read: 200
write: 200
== openbao-restore-s3.env: bucket <your bucket>
read: 200
write: 403 AccessDenied
```

| Instead | Cause and fix |
|---|---|
| upload file: `read: 200`, `write: 403 AccessDenied` | the read-only key is in the upload file: put the **Object Read & Write** key there |
| restore file: `write: 200` | the upload key is in the restore file: put the **Object Read only** key there |
| `403 SignatureDoesNotMatch` | the ID and the secret are not of the same token, or one is cut off: copy both again, or create a new token |
| `000` | the endpoint does not answer: check `S3_ENDPOINT` |

### Change a key

**Roll** in the token's menu gives the same token a new secret, and the old one stops working at once; a new token beside the old one
works too, and then you delete the old one last. Either way: put the new values into the file and the password manager, run
[the test](#test-the-two-keys), and for the upload key also `make gitops-up`, because the cluster has its own copy.

### Turn the snapshots on in a running cluster

In this order, the first time the change reaches a cluster that already runs OpenBao:

1. [The bucket and the two files](#set-up-the-bucket), and [the test of both keys](#test-the-two-keys).
2. The two policies: [A store made before the config job](#a-store-made-before-the-config-job).
3. Merge the change, then in this folder `git switch main`, `git pull` and `git log -1 --oneline`. The last line must name the change you
   merged: `gitops-up` is just as green without it.
4. `make gitops-up`. The line about the Secret comes before the wait for the Applications and is **not** in the `steps:` summary at the
   end. To find it later, in the log that the last line names:

   ```
   grep -h 'openbao-snapshot-s3' <the log file>
   ```

   *Expected:* `made the Secret openbao/openbao-snapshot-s3 (not printed): snapshots go to ...`.
5. The job is there:

   ```
   export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
   kubectl -n openbao get cronjobs
   ```

   *Expected:* `openbao-audit-probe` (every 5 minutes), `openbao-config-check` (Mondays) and `openbao-snapshot` (`0 */6 * * *`).
6. [A snapshot now](#snapshot-now), then [a fetch](#restore).

### Snapshot now

The first scheduled run can be 6 hours away. Run one by hand, and always before an update or a risky change:

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
kubectl -n openbao delete job snapshot-now --ignore-not-found
kubectl -n openbao create job --from=cronjob/openbao-snapshot snapshot-now
kubectl -n openbao wait --for=condition=complete --timeout=120s job/snapshot-now
kubectl -n openbao logs job/snapshot-now -c upload
```

*Expected:* `uploaded openbao/<build id>/<UTC time>.snap.age (<bytes> bytes)`.

`wait` prints nothing until the job is complete, and nothing either when a try fails: the job then starts a new Pod, up to seven in
about 15 minutes. After `timed out waiting for the condition` the last command still shows the reason
([the Job fails](troubleshooting.md#openbao-the-job-openbao-snapshot-fails)). The first command removes the job of an earlier try, and its
logs: read them before. When all is well, `kubectl -n openbao delete job snapshot-now` tidies up.

## Restore

**First, try the copy.** This changes nothing: it downloads, decrypts and checks the newest snapshot, and removes it again.

```
make openbao-restore-fetch
```

*Expected:* `✓ snapshot <build id>/<time>.snap.age (the bucket's time: ...): ... bytes, ... decrypted, Raft index N`. With copies of
more than one cluster it lists them and stops: add `BUILD_ID=<id>`. `SNAPSHOT_NAME=<UTC time>.snap.age` picks an older copy.

"Newest" goes by the name, which the job writes. A name more than 10 minutes in the future is refused. A warning says when the name
and the bucket's own time of change differ by more than an hour, or the newest copy is over 8 hours old: then find out why before
you restore it. The question of the restore shows the bucket's time.

What a restore brings back, and what not:

- **Everything in the store** as it was at the snapshot: values, policies, roles, the Kubernetes login, the recovery key. Writes
  after the snapshot are lost.
- The recovery key is the **old store's**: keep its `openbao-recovery.key.age`. A new one made in the new cluster is gone.
- Tokens and leases come back as they were; those past their time end at once. A **root token** in the snapshot would come back:
  the script revokes every one it finds.
- The audit device and the replicas' addresses come from the configuration, not from the snapshot.
- The logins are bound to the namespace `openbao` and the ServiceAccount names, so those must be the same (they are, from git).

**It counts only when it is proven.** OpenBao answers the request before the store has changed, so the script then waits until
the token it used is refused: that token cannot be in the snapshot. If it stays accepted, the script stops and restarts nothing.

**It restarts all three replicas together**, so the store is away for about half a minute. Never restart only the active one
between a restore and that restart: it cannot join again (`tls: unrecognized name`,
[troubleshooting](troubleshooting.md#openbao-a-replica-does-not-join-after-a-restore-tls-unrecognized-name)).

### Restore into a new cluster

The whole way, from a lost cluster to the running app. **Not run in this order on a real cluster.** The restore itself was tried on a
throwaway kind cluster ([record 15](../../records/0015-openbao-restore.md)), into a store that nothing had written to. The commands
are for the local lab; on OVH (`ORRERY_ENV=ovh`, its own kubeconfig) none of this was tried.

**Before you start,** put your copies back into `~/.config/orrery/` (files with `<env>/` in that folder of the environment), mode
600, and run `make tools`:

| File | For |
|---|---|
| `backup-age.key` | opens the snapshot and the encrypted key files |
| `<env>/openbao-unseal.key.age` of the **lost** store | without it no snapshot can be restored |
| `openbao-restore-s3.env` | the bucket of the snapshots, read only |
| `<env>/openbao-ca-root.crt`, `<env>/openbao-ca-root.key.age` | `gitops-up` stops without the root |
| `<env>/openbao-recovery.key.age` of the lost store | it works again after the restore |
| `argocd-deploy-key`, `state-passphrase` | the build ([setup.md](setup.md)) |
| `backup-s3.env`, `grafana-admin-password`, `telegram.env` | the values `gitops-up` writes first, and step 6 compares |
| `openbao-snapshot-s3.env` | the new cluster's own snapshots |

**Do not run `make openbao-keygen`** (a new key cannot open the snapshot), nor `make openbao-ca-keygen` or
`make openbao-recovery-keygen`.

**1. Find the lost cluster's build id,** before you build anything. This changes nothing.

```
make openbao-restore-fetch
```

*Expected:* `✓ snapshot <build id>/<time>.snap.age (the bucket's time: ...): ...`. Write the build id down. With copies of several
clusters it prints `build <id>: newest <name> (<bytes> bytes)` for each and stops: take the lost one's and run
`make openbao-restore-fetch BUILD_ID=<id>`.

**2. Build the cluster** ([end-to-end.md](end-to-end.md), up to `make up`), then:

```
make gitops-up
```

It puts the kept unseal key into the cluster, writes values into the new store and sets up a certificate authority in it. **So the
new store is not empty,** and the restore has to be told to replace it.

**3. Check [the voters](#check-the-voters):** all three.

**4. Ask for the new cluster's name.** There are two ids from here on. Do not mix them up:

| | The lost cluster | The new cluster |
|---|---|---|
| Looks like | 8 hex characters | `<cluster name>/<8 hex characters>` |
| Goes into | `BUILD_ID=` | `REPLACE=` |
| Says | which copy to read | which store to overwrite |
| Comes from | step 1 | the refusal below |

Run the restore **without** `REPLACE`. It refuses, and prints the value:

```
make openbao-restore KUBECONFIG_FILE=$HOME/.local/state/orrery/local/kubeconfig BUILD_ID=<the lost cluster's id>
```

*Expected:* `the store of <name>/<id> holds N values or mounts (names only):`, the names, then
`a restore replaces all of the store; nothing was replaced. To do it: --replace <name>/<id>`, and make reports an error. `<name>` is
the cluster's name in that kubeconfig, `<id>` the first 8 characters of the new cluster's `kube-system` UID. It must differ from
`BUILD_ID`.

**5. Restore.** `REPLACE` is the text after `--replace`:

```
make openbao-restore KUBECONFIG_FILE=$HOME/.local/state/orrery/local/kubeconfig BUILD_ID=<the lost cluster's id> REPLACE=<name>/<new id>
```

*Expected:* the list again, a question (type `yes`), then `✓ OpenBao took the snapshot ...: the token of before is gone ...`,
`✓ three replicas restarted and are unsealed`, `✓ three voters`, `✓ no root token in the restored store` (or a warning that it
revoked some), `✓ the configuration equals the files`. If the comparison fails, the data is restored but the files changed since the
snapshot: sync the Application `openbao`, which runs the Job `openbao-config`, and go on.

**6. Compare the values with your files.** What came back is as old as the snapshot; an R2 key or a bot token may have changed since.

```
ORRERY_ENV=local scripts/openbao.sh seed
```

*Expected:* for each value that differs from your file a warning `<path>: the file's value differs from OpenBao's` with the command
that replaces it. Run that command where the file is the newer one (after a [rotated R2 token](operate.md#rotate-the-r2-token) it
is).

**7. The certificate authority.** The restored `pki` engine is the **lost** store's: its intermediate and key. The intermediate that
step 2 made is gone from the store. The Gateway's certificate from step 2 stays valid, under the same root, but make a new one from
the restored intermediate:

```
make openbao-ca-install
make openbao-ca-reissue
make openbao-ca-status
make ca-export
```

*Expected:* `install` ends `OpenBao signs for orrery.test`, `reissue` with `✓ signed by CN=orrery OpenBao intermediate CA (local)`,
and `status` with exit 0 ([status](#status-and-renewal)).

**8. Copy the restored values into every Secret:**

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
kubectl -n monitoring annotate externalsecret \
  --all force-sync=restore-1 --overwrite
kubectl -n velero annotate externalsecret \
  --all force-sync=restore-1 --overwrite
kubectl -n app annotate externalsecret \
  --all force-sync=restore-1 --overwrite
```

Go on when all six were read after the restore (the time is in UTC; `date -u` shows now):

```
kubectl get externalsecrets -A -o custom-columns=\
NAME:.metadata.name,READ:.status.refreshTime
```

**9. The database password.** The new database was initialised with the password of step 2, and the Secret now holds the old one.
CloudNativePG does not take a changed password from this Secret by itself (tried on kind: the login was refused). Tell it to:

```
kubectl -n app label secret \
  app-db-credentials cnpg.io/reload=true
```

*Expected:* `secret/app-db-credentials labeled`. Within a minute the database takes the Secret's password (45 s on kind).

**10. Restart** Grafana, Velero and the app:

```
kubectl -n monitoring rollout restart \
  deployment/monitoring-grafana
kubectl -n velero rollout restart \
  deployment/velero
kubectl -n app rollout restart \
  deployment/app-your-service-name-backend
kubectl -n app rollout status \
  deployment/app-your-service-name-backend
```

**11. The app answers** (this path reads the database):

```
curl --cacert ~/.local/state/orrery/local/orrery-ca.crt --resolve app.orrery.test:443:10.231.0.210 https://app.orrery.test/api/v1/health
```

*Expected:* `{"status":"ok"}`. If the login to the database still fails, compare the times of step 8 for `app-secrets` and
`app-db-credentials` (both after the restore), then the label of step 9.

**12. Read one value of the lost store.** If you had run `make openbao-canary` before the snapshot, and still have
`openbao-canary.sha256` from the old computer's `~/.local/state/orrery/local/`: [log in](#log-in-as-the-administrator), define
`podbao` there, and run

```
podbao kv get -field=value platform/rehearsal/canary </dev/null | tr -d '\n' | sha256sum
```

*Expected:* the checksum in that file. Without a canary, `scripts/openbao.sh list apps/app/local` shows the names and versions.

**13. [A snapshot now](#snapshot-now).** It goes under the new cluster's id. The copies of the empty store that the new cluster may
have uploaded before step 5 lie there too: never restore one of those.

**Not brought back by this:** the database's rows ([restore them from the lost build's path](operate.md#back-up-and-restore-the-database-cloudflare-r2);
making the app use the restored database is not written down), the cluster's objects ([Velero](operate.md#velero-back-up-and-restore-a-namespaces-objects))
and the data on the volumes.

### Restore over an existing store

To go back to an earlier state. **Everything written since the snapshot is lost.** Take [a snapshot now](#snapshot-now) first.

```
make openbao-restore KUBECONFIG_FILE=$HOME/.local/state/orrery/local/kubeconfig SNAPSHOT_NAME=<time>.snap.age
```

*Expected:* it lists what the store holds (names only), then refuses and prints the argument: `--replace <cluster name>/<build id>`,
the first 8 characters of the live `kube-system` UID (every Talos cluster here has the same name). Run it again with
`REPLACE=<cluster name>/<build id>`. The question comes before anything changes.

The same refusal comes, with the reason, for a store without the engines `apps/` or `platform/`: it is not taken for empty.

### Two volumes lost

With two of three volumes gone there is no leader: nothing is read or written, and a restore needs three unsealed replicas. Make a
new, empty store with the **kept** unseal key, then restore into it. This removes the third volume too: everything written after
the last snapshot is lost. The cluster stays, so there is one build id, this cluster's:
`kubectl get namespace kube-system -o jsonpath='{.metadata.uid}' | cut -c1-8`. Tried on kind
([record 15](../../records/0015-openbao-restore.md)), not on the lab.

1. See the copy you will restore, and note its name. `openbao-restore.sh` must succeed before you delete anything:

```
make openbao-restore-fetch BUILD_ID=<this cluster's id>
```

2. Stop the snapshot job, so that a copy of the new, empty store does not become the newest, and see that the unseal key is there
   (else `make openbao-key-restore`):

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
kubectl -n openbao patch cronjob openbao-snapshot -p '{"spec":{"suspend":true}}'
kubectl -n openbao get secret openbao-unseal
```

3. Delete the three volumes and Pods. The StatefulSet makes them again, empty, and `openbao-0` makes a new store. The claims are
   [protected](deletion-guard.md): approve each first, in a terminal of its own
   (`make approve-delete KIND=pvc NAME=data-openbao-0 NAMESPACE=openbao`, then 1 and 2). **Do not run `make gitops-up` yet:** it
   writes values into the new store.

```
kubectl -n openbao delete pvc data-openbao-0 data-openbao-1 data-openbao-2 --wait=false
kubectl -n openbao delete pod -l app.kubernetes.io/name=openbao,component=server
```

4. [Check the voters](#check-the-voters) until all three show `Sealed false` and one `Cluster ID`. A Pod that stays `Pending`
   because its volume claim is missing: delete that Pod once more.
5. Restore the copy of step 1 by its name:

```
make openbao-restore KUBECONFIG_FILE=$HOME/.local/state/orrery/local/kubeconfig BUILD_ID=<this cluster's id> SNAPSHOT_NAME=<time>.snap.age
```

   *Expected:* the store `holds no values`, then the question and the lines of [step 5 above](#restore-into-a-new-cluster). If it
   refuses instead because the store holds values (a `gitops-up` ran), add `REPLACE=<name>/<id>` as the refusal prints it: here
   `<id>` and `BUILD_ID` are the same.

6. Now `make gitops-up`: it labels the new claims as protected. Then `make openbao-ca-status`.
7. A value changed after the snapshot is old again. If a password or key did, do steps 6 and 8 to 11 of
   [restore into a new cluster](#restore-into-a-new-cluster).
8. Start the snapshot job again, then take [a snapshot now](#snapshot-now):

```
kubectl -n openbao patch cronjob openbao-snapshot -p '{"spec":{"suspend":false}}'
```

### A different unseal key

OpenBao checks the snapshot against its own key and refuses: `this store has another unseal key than the one the snapshot was made
with; nothing was replaced`. The store is as it was. The restore is never forced. The way back, on a cluster whose own data you do
not need (the namespace and its claims are [protected](deletion-guard.md): each needs its approval first):

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
kubectl delete namespace openbao
```

put the kept `openbao-unseal.key.age` of the lost store in place, `make gitops-up` (or `make openbao-key-restore` and sync), and
restore again. If that key is lost, so is every snapshot made with it: every secret has to be created again
([the list](#secrets-outside-openbao)).

## The quarterly rehearsal

Every three months, and after an OpenBao upgrade: a restore from R2 into a **throwaway cluster** on your computer, never over the
lab's store. One command does it, `scripts/openbao-rehearsal.sh`. Nothing reminds you by itself: put a calendar entry that repeats
every three months.

**Once, before the first rehearsal:** write the canary, a random value that the rehearsal looks for, and take a snapshot that holds it.
The lab must answer.

```
make openbao-canary
```

*Expected:* `✓ wrote platform/rehearsal/canary, version 1`, `✓ kept the SHA-256 of platform/rehearsal/canary in
~/.local/state/orrery/local/openbao-canary.sha256`. The value is never shown, and only its SHA-256 is kept (mode 600). Run again,
it asks before it replaces the value; after that, take a new snapshot.

Then [a snapshot now](#snapshot-now).

**The rehearsal.** It needs docker, the network, 3 GiB of free memory, `backup-age.key`, `openbao-unseal.key.age`, the restore file
and the canary's hash. The lab may be off.

```
make openbao-rehearsal
```

With copies of more than one cluster add `BUILD_ID=<id>`; `SNAPSHOT_NAME=<UTC time>.snap.age` picks an older copy.

*Expected:* the snapshot is fetched and checked, one question that names it and the cluster `openbao-rehearsal` (type `yes`), then
after some 2 minutes:

```
✓ OpenBao took the snapshot <build id>/<time>.snap.age: the token of before is gone (lookup 1, after 5 s)
✓ three replicas restarted and are unsealed
✓ three voters
✓ no root token in the restored store
✓ the configuration equals the files
✓ platform/rehearsal/canary came back: its SHA-256 is the kept one
openbao-rehearsal.sh: deleted the cluster openbao-rehearsal and its private directory
openbao rehearsal <date>: snapshot <build id>/<time>.snap.age restored, canary equal, 153 s
steps:
  fetch the snapshot and check it                      17s
  new kind cluster openbao-rehearsal                   28s
  install OpenBao as the repository has it              3s
  waiting for the three replicas                       63s
  restore <build id>/<time>.snap.age                   40s
  compare the canary                                    0s
  delete the throwaway cluster                          2s
```

Then `✓ 1 check passed (153s)`. (Times of the first rehearsal from R2, 2026-12-24. The first step's time includes the wait for your
`yes`; the download takes about a second.) The restore prints its own `steps:` list before this one. Note the `openbao rehearsal ...` line and the steps in
[records/0015](../../records/0015-openbao-restore.md#from-r2).

The cluster is deleted also after a failure or Ctrl-C. To look at a failure, keep it: `scripts/openbao-rehearsal.sh run --keep`; it
prints the kubeconfig and the command that deletes it. A kept cluster holds the unseal key and the restored values: delete it soon. Its snapshot job is
suspended and has no upload key, so nothing leaves it.

## Secrets outside OpenBao

What must be kept outside, because it is needed to start the platform or to bring OpenBao back. Keep a copy of every file marked
**copy** off this computer. `~/.config/orrery/` is `C/`.

| Secret | Where it lives | Created again by | Lost if it is gone |
|---|---|---|---|
| the age key, **copy** | `C/backup-age.key` | `make backup-keygen` (move the old one away) | every snapshot (OpenBao, etcd), the encrypted key copies and bundles |
| OpenBao's unseal key, **copy** | `C/<env>/openbao-unseal.key.age`; Secret `openbao/openbao-unseal` | `make openbao-keygen`, a new store only | the store and every snapshot of it |
| OpenBao's recovery key, **copy** | `C/<env>/openbao-recovery.key.age` | `make openbao-recovery-keygen`, needs the old one unless the store is new | [break glass](#break-glass) |
| the root CA's key, **copy**, kept apart from the age key; its certificate, **copy** | `C/<env>/openbao-ca-root.key.age`, `.crt` | `make openbao-ca-keygen`, a new root that every browser must import | new intermediates under this root ([a new root](#a-new-root-or-a-lost-root-key)) |
| the upload key of the snapshots, **copy** | `C/openbao-snapshot-s3.env`; Secret `openbao/openbao-snapshot-s3` | a new R2 token, then `make gitops-up` | new snapshots until then |
| the restore key, **copy** | `C/openbao-restore-s3.env` | a new R2 token | nothing: a new one when needed |
| the database and Velero backups' R2 key, **copy** | `C/backup-s3.env` | [rotate the R2 token](operate.md#rotate-the-r2-token); for a new lab, [setup](build.md) | new backups until then; the old ones stay in the bucket |
| the state passphrase, **copy** | `C/state-passphrase` | cannot be; the OpenTofu state is then rebuilt by import | reading the tofu state |
| the Talos secrets bundle, **copy** | `C/<env>/talos-secrets.yaml.age` | `make talos-secrets-export`, while a control plane answers | building the same cluster again |
| Argo CD's deploy key | `C/argocd-deploy-key` | `make gitops-keygen`, then the new public key in the repository | nothing |
| Grafana's admin password, a copy of what OpenBao holds | `C/grafana-admin-password` | [change the value](#change-one-value) | nothing while OpenBao holds it |
| OVHcloud credentials, **copy** | `C/ovh-openstack.env`, `C/ovh.env` | a new OpenStack user in the OVHcloud panel | access to the OVH lab until then |

The Cloudflare account (the buckets) and the GitHub account are needed too: keep their recovery codes outside the computer.

## Alerts

Critical and warning alerts go to Telegram ([alerts](alerts.md)); all are also in Alertmanager's UI and in Prometheus or Grafana
(`make ui-open UI="prometheus alertmanager"`, [uis.md](uis.md)). Those from metrics are `gitops/monitors/openbao-rules.yaml`, those from the logs
`gitops/monitors/openbao-log-rules.yaml` (Loki's ruler; Alertmanager only). The commands below assume:

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
```

| Alert | Severity | After | Source |
|---|---|---|---|
| `OpenBaoSealed` | critical | 15 m | metrics |
| `OpenBaoNoLeader` | critical | 15 m | metrics |
| `OpenBaoReplicaMissing` | warning | 10 m | metrics |
| `OpenBaoMetricsDown` | warning | 5 m | metrics |
| `OpenBaoAuditDeviceFailing` | critical | at once | metrics |
| `OpenBaoRequestsNotAnswered` | critical | about 30 m | the probe CronJob |
| `OpenBaoUnsealFailed` | critical | 1 m | server log |
| `OpenBaoAdminLogin` | info | 1 m | audit log |
| `OpenBaoRootTokenUsed` | critical | 1 m | audit log |
| `OpenBaoAuditLogMissing` | warning | about 30 m | audit log |
| `OpenBaoLogAlertsNotEvaluated` | warning | about 20 m | Loki's metrics |
| `OpenBaoSnapshotMissing` | critical | 8 h 30 m without a success | the CronJob `openbao-snapshot` |
| `ExternalSecretsDown` | warning | 5 m | the controller's metrics, the Deployments |
| `ExternalSecretNotReady` | warning | 15 m | the controller's metrics |
| `CertificateExpiringSoon` (`openbao-tls`, `orrery-gateway-tls`) | warning | 15 m | cert-manager |
| `ClusterIssuerNotReady` | warning | 15 m | cert-manager |
| `KubeJobFailed` (`openbao-config-check-...`) | warning | 15 m | [the weekly comparison](#the-weekly-comparison) |
| `KubeJobFailed` (`openbao-pki-check-...`) | warning | 15 m | [the certificate authority](#status-and-renewal) |

The metrics come from a listener of their own on port 8202 that serves `sys/metrics` and nothing else, without a token; only
Prometheus may reach it. The audit log hashes values, so the log rules read only the path, the display name and the policies.

### Alert: OpenBaoSealed

*Means:* a replica is running and sealed: it serves nothing. With the static seal it unseals by itself at start, so either the start
failed (the key) or someone ran `bao operator seal`.
*First look:* `kubectl -n openbao logs openbao-N -c openbao | tail -20`, and `bao status` in it. A new store's `openbao-0` also exports
a `vault_core_unsealed` series without the label `cluster` that stays `0`; the alert reads the named one.
*Fix:* a seal by hand: delete the Pod (`kubectl -n openbao delete pod openbao-N`); it stays sealed until it restarts. A failed
unseal: [Unseal problems](#unseal-problems).

### Alert: OpenBaoNoLeader

*Means:* no replica is active, so no request is answered; two of three are down, sealed or cut off from each other.
*First look:* `kubectl -n openbao get pods -o wide` and `bao status` in each ([Check the voters](#check-the-voters)).
*Fix:* bring replicas back: delete a sealed Pod, repair the node. Two volumes lost: [two volumes lost](#two-volumes-lost).

### Alert: OpenBaoReplicaMissing

*Means:* the active replica tolerates no failure, counts under three peers, or fewer than three replicas are scraped.
*First look:* `kubectl -n openbao get pods -o wide`, then `bao operator raft list-peers` ([Check the voters](#check-the-voters)).
*Fix:* repair the missing replica before any work on a node.

### Alert: OpenBaoMetricsDown

*Means:* Prometheus cannot read a replica, so the alerts from metrics may be blind for it.
*First look:* Prometheus, Status, Targets, job `openbao`: the error. `kubectl -n openbao get pods`.
*Fix:* a `connection refused` on a replica older than the listener: restart it ([Change the configuration](#change-the-configuration)).
A timeout: the NetworkPolicy `openbao`. A certificate error: [The certificate](#the-certificate).

### Alert: OpenBaoAuditDeviceFailing

*Means:* OpenBao could not write an audit entry. It refuses (`internal error`) what it cannot log: look here before anywhere else.
*First look:* `kubectl -n openbao logs openbao-N -c openbao | grep -i audit | tail`, and the node's disk (`kubectl describe node`).
*Fix:* free the disk the container logs go to, then delete the Pod.

### Alert: OpenBaoRequestsNotAnswered

*Means:* the CronJob `openbao-audit-probe` (a request with a made-up token every 5 minutes; `permission denied` is success) has not
succeeded for half an hour (it waits that long so that a start of the lab stays quiet). A blocked audit log hangs requests while the
Pods stay Ready.
*First look:* `kubectl -n openbao get jobs`, `kubectl -n openbao logs job/<the failed one>`, and `get cronjob openbao-audit-probe`
(suspended?). *Check now:* `kubectl -n openbao create job --from=cronjob/openbao-audit-probe probe-now`.
*Fix:* a hang: delete the active Pod, and find why its log is not read (the node's disk, containerd). No leader or sealed: that
alert's section.

### Alert: OpenBaoUnsealFailed

*Means:* a replica's server log says `failed to unseal core`.
*First look:* `kubectl -n openbao logs openbao-N -c openbao | grep 'failed to unseal' | tail -3`.
*Fix:* `message authentication failed` is the wrong key in the Secret: [Unseal problems](#unseal-problems).

### Alert: OpenBaoAdminLogin

*Means:* a login as `bao-admin` was granted. Expected after your own `make openbao-login` or `scripts/openbao.sh put`.
*First look:* who and when, in the audit log of all three replicas:
`for i in 0 1 2; do kubectl -n openbao logs openbao-$i -c openbao; done | grep '"display_name":"kubernetes-openbao-bao-admin"' | tail`.
*Fix:* not you: someone can create tokens for the ServiceAccount `openbao/bao-admin`. Check the role bindings of the namespace and
[rotate](#rotate-a-secret) what the log shows was read.

### Alert: OpenBaoRootTokenUsed

*Means:* a request carried a root token. Expected during [break glass](#break-glass), and once when a new store sets itself up:
those requests have a `request.id` that starts `initialize[`.
*First look:* `for i in 0 1 2; do kubectl -n openbao logs openbao-$i -c openbao; done | grep '"policies":\["root"\]' | tail`.
*Fix:* not you: revoke it ([troubleshooting](troubleshooting.md#openbao-a-root-token-may-be-left)), then treat the recovery key as
known to someone else.

### Alert: OpenBaoAuditLogMissing

*Means:* Loki has no audit line of OpenBao for 15 minutes, though the probe makes one every 5: the other log alerts see nothing.
*First look:* is `OpenBaoRequestsNotAnswered` firing (no requests answered)? Else the log pipeline: `kubectl -n monitoring get pods`
and [debug.md](debug.md) for a node's missing logs.

### Alert: OpenBaoLogAlertsNotEvaluated

*Means:* Loki's ruler has not evaluated the group `openbao-logs` for 10 minutes, fails at it, or never loaded it.
*First look:* `kubectl -n monitoring get pods loki-0`, `kubectl -n monitoring get cm openbao-log-rules`, and
`kubectl -n monitoring logs loki-0 | grep -i ruler | tail`. *Fix:* sync `monitors` (the ConfigMap) or `loki`.

### Alert: OpenBaoSnapshotMissing

*Means:* no snapshot has gone off site for over 8 hours, or none ever. After the lab was off for days the missed run starts at
once; the alert waits 30 minutes for it.
*First look:* `kubectl -n openbao get cronjob openbao-snapshot` (suspended?), `kubectl -n openbao get jobs,pods`, then
`kubectl -n openbao logs job/<the failed one> -c take` and `-c upload`.
*Fix:* by the message, in [troubleshooting](troubleshooting.md#openbao-the-job-openbao-snapshot-fails); then
[a snapshot now](#snapshot-now).

### Alert: ExternalSecretsDown

*Means:* the controller gives no metrics, or a Deployment of the operator has no available Pod: no Secret is refreshed; with the
webhook down, no SecretStore or ExternalSecret can be changed. Secrets that exist stay.
*First look:* `kubectl -n external-secrets get pods`, then `kubectl -n external-secrets logs deploy/external-secrets`.
*Fix:* a Pod that cannot start: its Events. Running but not scraped: the PodMonitor `monitoring/external-secrets` and the
NetworkPolicy `controller-metrics`.

### Alert: ExternalSecretNotReady

*Means:* one ExternalSecret was not synced for 15 minutes: its Secret is old or missing.
*First look:* `kubectl -n NAMESPACE describe externalsecret NAME` (the alert names both).
*Fix:* [an ExternalSecret is not ready](troubleshooting.md#openbao-an-externalsecret-is-not-ready).

### Alert: SecretStoreNotReady

*Means:* a store could not log in to OpenBao or verify it for 15 minutes: the Secrets of its namespace are not refreshed. They keep
their values.
*First look:* `kubectl -n NAMESPACE describe secretstore openbao`.
*Fix:* the ConfigMap `openbao-ca` missing or old: `make gitops-up`. The role: the config job's log. OpenBao sealed or away: its
alerts.

### Alert: ClusterIssuerNotReady

*Means:* cert-manager looked at the issuer named in the alert, could not use it, and that has lasted 15 minutes. For `orrery-ca`: it could not log in to OpenBao. No
certificate is signed or renewed; the ones that exist stay in use, so there are weeks to repair it. Argo CD does not show it
(`gitops/values/argocd.yaml`).
*First look:* `kubectl describe clusterissuer orrery-ca`, the message of `Ready`.
*Fix:* [troubleshooting](troubleshooting.md#a-certificate-is-not-ready).

### The certificate and the weekly comparison

`openbao-tls` or `orrery-gateway-tls` under 14 days, or not Ready, is `CertificateExpiringSoon`
([troubleshooting](troubleshooting.md#a-certificate-is-not-ready)): renewal should have happened 30 days before. A failed
comparison is `KubeJobFailed` with a `job_name` that starts `openbao-config-check`
([The weekly comparison](#the-weekly-comparison)).

## Cause each alert once

On the lab, with OpenBao installed and nothing else going on. Each step says what to undo. Watch Alertmanager and Prometheus
(Alerts shows `pending` before `firing`). `L` is the active replica: the Pod whose `bao status` says `HA Mode  active`.

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
```

1. **Admin login:** `scripts/openbao.sh list apps`. `OpenBaoAdminLogin` within 2 minutes.
2. **Sealed, replica missing:** `make openbao-login`; in that shell (put the active Pod for `openbao-0`):
   `printf '%s\n' "$BAO_TOKEN" | kubectl -n openbao exec -i openbao-0 -c openbao -- sh -c 'read -r BAO_TOKEN; export BAO_TOKEN; exec bao operator seal'`.
   `OpenBaoSealed` after 15 minutes, `OpenBaoReplicaMissing` after 10. Undo: `kubectl -n openbao delete pod openbao-0`.
3. **No leader:** seal the active replica as in step 2, wait for the new one, seal that too. `OpenBaoNoLeader` after 15 minutes.
   Undo: delete both sealed Pods.
4. **Root token:** open generate-root as in [Break glass](#break-glass), then
   `scripts/openbao.sh recover -- bash -c 'curl -s --cacert "$BAO_CACERT" -H @<(printf "X-Vault-Token: %s" "$BAO_TOKEN") "$BAO_ADDR/v1/sys/mounts" >/dev/null'`.
   `OpenBaoRootTokenUsed` within 2 minutes. Undo: close generate-root again.
5. **Metrics down.** `root` has `selfHeal`, so turn its automated sync off before the child's, or the child's is put back:
   ```
   kubectl -n argocd patch application root --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
   kubectl -n argocd patch application openbao --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
   ```
   Then check that `kubectl -n openbao get netpol openbao -o jsonpath='{.spec.ingress[2].ports[0].port}'` says `8202`, and:
   ```
   kubectl -n openbao patch networkpolicy openbao --type json -p '[{"op":"remove","path":"/spec/ingress/2"}]'
   ```
   `OpenBaoMetricsDown` after 5 minutes. If the targets stay up, Prometheus still uses its open connections:
   `kubectl -n monitoring delete pod prometheus-monitoring-kube-prometheus-prometheus-0`. Undo:
   ```
   kubectl -n argocd patch application openbao --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'
   kubectl -n argocd patch application root --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'
   kubectl -n argocd get applications root openbao -o custom-columns=NAME:.metadata.name,AUTOMATED:.spec.syncPolicy.automated,SYNC:.status.sync.status
   ```
   Both must show `map[prune:true selfHeal:true]` and, after a moment, `Synced`. `root` comes last.
6. **Probe:** `kubectl -n openbao patch cronjob openbao-audit-probe -p '{"spec":{"suspend":true}}'`.
   `OpenBaoRequestsNotAnswered` after about 30 minutes. Undo: the same with `false`. (A blocked audit log was tried on kind only.)
7. **Log alerts not evaluated:**
   ```
   kubectl -n argocd patch application root --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
   kubectl -n argocd patch application loki --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
   ```
   ```
   kubectl -n monitoring scale sts loki --replicas=0
   ```
   `OpenBaoLogAlertsNotEvaluated` after about 10 minutes. Undo:
   ```
   kubectl -n argocd patch application loki --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'
   kubectl -n argocd patch application root --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'
   kubectl -n argocd get applications root loki -o custom-columns=NAME:.metadata.name,AUTOMATED:.spec.syncPolicy.automated,SYNC:.status.sync.status
   ```
   Both must show `map[prune:true selfHeal:true]` and, after a moment, `Synced`. `root` comes last.
8. **Comparison:** run `make openbao-login` and define `podbao` in that shell ([Log in](#log-in-as-the-administrator)). Then write
   a stray policy and run the comparison:
   ```
   podbao policy write app-drift - <<<'path "apps/*" { capabilities = ["read"] }'
   kubectl -n openbao create job --from=cronjob/openbao-config-check openbao-config-check-drift
   ```
   `KubeJobFailed` after 15 minutes. Undo: sync `openbao`, `kubectl -n openbao delete job openbao-config-check-drift`.

Not caused on the lab:
- `OpenBaoUnsealFailed`: it was caused on a throwaway kind cluster only. On the lab it needs a wrong unseal key, and the Secret
  `openbao-unseal` is immutable: causing it means deleting the cluster's copy of the key while the store depends on it.
- A failing audit device and a certificate near its end (both tried on kind).

## Update an OpenBao version

1. **Which release.** Renovate's settings (`renovate.json`) propose the chart and the image in one pull request, once its app is on.
   Read the [release notes](https://github.com/openbao/openbao/releases). A critical or high security fix: add the label `security` and
   apply it within three days. Anything else waits until the release is 7 days old.
2. **Before:** an off-site snapshot ([Snapshot now](#snapshot-now)), and all three replicas `Sealed false`
   ([Check the voters](#check-the-voters)):

   ```
   export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
   kubectl -n openbao delete job snapshot-now --ignore-not-found
   kubectl -n openbao create job --from=cronjob/openbao-snapshot snapshot-now
   kubectl -n openbao wait --for=condition=complete --timeout=120s job/snapshot-now
   kubectl -n openbao logs job/snapshot-now -c upload
   for i in 0 1 2; do kubectl -n openbao exec openbao-$i -c openbao -- bao status | grep Sealed; done
   ```

   *Expected:* `uploaded openbao/<build id>/<UTC time>.snap.age (<bytes> bytes)`, then three times `Sealed false`.
3. **Merge** the pull request. Argo CD applies it within about a minute. The Pods do not change by themselves.
4. **Replace the Pods** as in [Change the configuration](#change-the-configuration), steps 2 and 3: the standbys first, the active one
   last. Then every replica shows the new version:

   ```
   for i in 0 1 2; do printf 'openbao-%s: ' "$i"; kubectl -n openbao exec "openbao-$i" -c openbao -- bao status | grep '^Version' | tr -s ' '; done
   ```

   *Expected:* the new version three times. On a throwaway cluster (2.7.3 to 2.7.4, 2026-12-26) at most 2 s passed between two
   acknowledged writes, and none was lost. The lab itself has not had an update yet.
   A `permission denied` from the configuration job while old Pods still run is not a fault yet: the older version can judge a policy
   differently (2.7.4 compares `allowed_parameters` in another way than 2.7.3). Go on with the Pods, then sync `openbao` again.
5. **The way back.** A store that a newer version has changed may not open with the older one. Within the same patch line, revert the
   change in git and replace the Pods again. Otherwise [restore the snapshot](#restore-over-an-existing-store) of step 2.
6. **After it:** run [the rehearsal](#the-quarterly-rehearsal) (`make openbao-rehearsal`). It needs the canary: if it was never written,
   `make openbao-canary` once, then [a snapshot now](#snapshot-now).

`scripts/openbao-trial.sh update` tries such an update on a throwaway cluster first
([operate.md](operate.md#try-openbao-on-a-throwaway-cluster)).

## Change the configuration

The StatefulSet does not replace Pods by itself (`OnDelete`): after a change in `gitops/values/openbao.yaml` you replace them, one at a
time, the active one last. Argo CD shows `openbao` Healthy while the Pods still run the old configuration, so look at their age.
`gitops/openbao/initialize.yaml` runs once, on an empty store: a change there does nothing to an existing one
([A store made before the config job](#a-store-made-before-the-config-job)).

1. The new configuration is in the cluster, and the Pods are older than it. Look for a word of your change, here the metrics port:

   ```
   export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
   kubectl -n openbao get configmaps -o yaml | grep -c 8202
   kubectl -n openbao get pods -l component=server
   ```

   *Expected:* a number above 0, and three Pods `2/2 Running`. With 0, wait for Argo CD: a Pod replaced now comes back with the old one.
2. A check for between the steps:

   ```
   baocheck() { for i in 0 1 2; do printf 'openbao-%s: ' "$i"; kubectl -n openbao exec "openbao-$i" -c openbao -- bao status | grep -E 'Sealed|HA Mode' | tr -s ' ' | tr '\n' ' '; echo; done; }
   baocheck
   ```

   *Expected* (the active one can be any of the three):

   ```text
   openbao-0: Sealed false HA Mode active
   openbao-1: Sealed false HA Mode standby
   openbao-2: Sealed false HA Mode standby
   ```
3. Replace a standby (here `openbao-1`), then the other standby, then the active one:

   ```
   kubectl -n openbao delete pod openbao-1
   sleep 15
   kubectl -n openbao wait --for=condition=Ready pod/openbao-1 --timeout=300s
   baocheck
   ```

   *Expected* after each: `condition met`, three times `Sealed false`, one `active` and two `standby`. After the last one another replica
   is active. If a Pod is not Ready or stays sealed, stop: the other two keep the store running, but only while neither is deleted.

## Unseal problems

| What you see | Cause and fix |
|---|---|
| Pods `ContainerCreating`, Event `secret "openbao-unseal" not found` | no key in the cluster: `make openbao-key-restore` (or `make openbao-keygen` for a first install) |
| logs: `error fetching stored unseal keys` or `cipher: message authentication failed` | the Secret holds another key than the store was made with: delete the Secret, `make openbao-key-restore`, delete the Pods |
| Pods `ContainerCreating`, Event about `openbao-tls` | the certificate is not issued: `kubectl -n openbao describe certificate openbao-tls` |
| `openbao-0` stays in `Init`, log `waiting for openbao-N to answer` | that peer is not running or not reachable: fix that replica |
| `openbao-0` alone has another `Cluster ID` | see [troubleshooting](troubleshooting.md#openbao-one-replica-has-another-cluster-id) |

**A lost volume of one replica:** delete that PVC and its Pod, one replica at a time, with the other two running (the claim is
[protected](deletion-guard.md): first `make approve-delete KIND=pvc NAME=data-openbao-0 NAMESPACE=openbao` in another terminal):
`kubectl -n openbao delete pvc data-openbao-0 --wait=false && kubectl -n openbao delete pod openbao-0`. It joins the others again.

All three Pods start together. `openbao-0` makes a new store only when both peers answer that they hold none. With an empty volume
and a silent peer its init container waits, without an end: `kubectl -n openbao logs openbao-0 -c first-start` names the silent
peer. Bring that replica back and `openbao-0` goes on. If both other volumes are really lost, see [two volumes lost](#two-volumes-lost).

## Remove

**Use `make gitops-down`.** It removes the Application, its volumes and the namespace `openbao` (with the Secret), together with
everything that needs them. The kept copy of the key stays in `~/.config/orrery/<env>/`; delete it only when no snapshot of this
store has to be opened again.

**Do not remove OpenBao alone.** The Application `openbao` also owns the StorageClass `longhorn-single`, which the database uses:
without it `app-db` gets no new volume (a new instance, a restore). The Gateway's certificate is signed here, and the app's, the
database's, Grafana's and Velero's Secrets are no longer refreshed. If you have to, first move `gitops/openbao/storageclass.yaml`
in git into an Application that stays, and see that Argo CD shows the class as that Application's (not tried). Then delete
`gitops/apps/templates/openbao.yaml` in git, `kubectl delete namespace openbao` (the Application, the namespace and the claims are
[protected](deletion-guard.md): each needs its approval) and `kubectl delete clusterrolebinding openbao-openbao-server-binding`.
**This destroys every stored value.** The snapshots in the bucket stay: no script deletes them, and the bucket's rules remove
them after 35 days.
