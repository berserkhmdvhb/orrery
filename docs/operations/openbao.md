# OpenBao: the cluster's secret store

Three replicas in the namespace `openbao` (chart `gitops/values/openbao.yaml`, plain manifests `gitops/openbao/`), installed by the
Argo CD Application `openbao`. Clients use `https://openbao.openbao.svc:8200` with the CA in the ConfigMap `openbao-ca` (key `ca.crt`).
There is no Ingress, no route and no web interface. **No real secret goes in yet:** there are no snapshots.

The policies and logins of services are files (`gitops/openbao/projects.yaml`): [Add a service](#add-a-service).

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

**4. The recovery key** (once for each store, after the install):

```
make openbao-recovery-keygen
```

*Expected:* `✓ OpenBao has a recovery key (one share); its encrypted copy is ~/.config/orrery/local/openbao-recovery.key.age`. Copy that
file off this computer too. It is what [Break glass](#break-glass) needs. The key is never shown. It refuses a second time: replacing a
recovery key needs the old one.

**After a rebuild** `make gitops-up` is enough, and the new store has no recovery key: move the old file away and run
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
this line inside `listener "tcp" { ... }`:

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
and the jobs' logins fail. Add them once, [logged in as the administrator](#log-in-as-the-administrator):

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
POLICY
bao write auth/kubernetes/role/bao-config bound_service_account_names=bao-config bound_service_account_namespaces=openbao audience=openbao token_policies=bao-config token_ttl=10m token_max_ttl=10m
bao policy write bao-config-check - <<'POLICY'
path "sys/policies/acl" { capabilities = ["list"] }
path "sys/policies/acl/app-*" { capabilities = ["read"] }
path "auth/kubernetes/role" { capabilities = ["list"] }
path "auth/kubernetes/role/app-*" { capabilities = ["read"] }
POLICY
bao write auth/kubernetes/role/bao-config-check bound_service_account_names=bao-config-check bound_service_account_namespaces=openbao audience=openbao token_policies=bao-config-check token_ttl=10m token_max_ttl=10m
```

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
