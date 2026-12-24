# 15. A tried restore of OpenBao

## Goal

Prove that a lost cluster gets its secrets back: a snapshot of OpenBao leaves the cluster encrypted, the cluster is deleted, and an
empty one takes the values back with the kept unseal key and age key. Tried on a throwaway kind cluster with made-up values and an
S3 server in a container in place of R2. Since 2026-12-24 also from R2, with the lab's own snapshot and keys: the last section.

## Commands

What the owner runs on a real cluster, from [openbao.md](../docs/operations/openbao.md#restore):

```
make openbao-restore-fetch
make openbao-restore KUBECONFIG_FILE=$HOME/.local/state/orrery/local/kubeconfig BUILD_ID=<the lost cluster's id>
```

The kind rehearsal had the same scripts, chart values and manifests. What differed: one node (no anti-affinity, the class
`standard`), a certificate from `openssl` instead of cert-manager, no Argo CD (the manifests applied by hand), two added
NetworkPolicies (the API server, which Cilium's policy covers on the lab, and the private address of the S3 server), the S3 server's
CA given to `curl` and `s5cmd`, and one root key for both files. The S3 server was versitygw 1.12.0
(`versity/versitygw@sha256:6c597c8e9f7aa4ea25ebc1c414349949d1b385a08eac84705e1ec2a876bb8158`) with TLS, region `auto`, path style.
R2 differs: it has a certificate of a public CA, keys limited to a bucket and to reading, and the bucket lock and lifecycle rules.
None of those three was tried here.

## Expected

```
✓ snapshot <build id>/<UTC time>.snap.age: 43156 bytes, 41497 decrypted, Raft index 150
✓ OpenBao took the snapshot <build id>/<UTC time>.snap.age
✓ three replicas restarted and are unsealed
✓ three voters
✓ no root token in the restored store
✓ the configuration equals the files
```

## What happened

Four values (a password, a base64 key, a value of 4 kB with a leading dash, quotes and newlines, and one under `platform/`) were
compared by the SHA-256 of their data and version number.

1. The CronJob's job uploaded an age-encrypted object. A second upload under the same name, by the same script, was refused
   (`exists already: an object is never overwritten`) and the object did not change.
2. A token of `bao-snapshot` got 200 for the snapshot and 403 for reading and writing values, listing them, reading a policy,
   restoring (forced or not) and listing tokens.
3. The cluster was deleted and a new one made; the unseal key came back with `openbao-key.sh restore`. The new store's job had
   already uploaded a snapshot of its empty store; `fetch` without a build id listed both and stopped. The restore brought all four
   values back, equal by hash. A login as `external-secrets` of a service read its own value and got 403 on `platform/`. The
   configuration Job and the next snapshot succeeded. No root token. All three Pods deleted together came back with the values.
4. Onto a store with values: refused, unchanged; refused with a wrong `--replace` name; with the right one the values were equal to
   the snapshot again and a key written since was gone.
5. With another unseal key OpenBao answered `could not verify hash file, possibly the snapshot is using a different autoseal key`:
   nothing was replaced. The way back (a new namespace, the old key, restore) gave the values back.
6. The leader was stopped while a snapshot of about 30 MB was on its way (its sending slowed with `tc`): the job failed with
   `read: connection reset by peer`, `OpenBao gave no whole snapshot`, and nothing was uploaded. The next run uploaded a whole one.
7. A schedule with 120 missed times (the status set 30 days back) ran once at once, with the event `TooManyMissedTimes`.

**Found, and fixed in the script.** After a restore, the replica that had taken the snapshot could not join again once it was
restarted: it stayed a standby without a leader, its Pod Ready, the leader logging `remote error: tls: unrecognized name`. Seen
three times: after its container was stopped (twice) and after its Pod was deleted (once). Without a restore the same stop rejoined,
and a restarted standby rejoined after a restore. Restarting all three together cured it, so the restore now does that.

**Attempts that failed on the way:**

- The way back of step 5, first try: the configuration comparison failed, because the rehearsal had not applied its CronJob to
  the new namespace. The values were already back.
- Step 5, first try: one of three replicas reported `Sealed true` after the refused restore. It had been installed seconds before.
  Repeated with all three unsealed first, all stayed unsealed. The script now waits for all three before it restores.
- The fixed script, second run: `openbao.sh: no port-forward to openbao/openbao-active: is a replica active?`. All three were
  unsealed after the restart and none was active yet. The data was restored; the checks had not run. The script now waits for an
  active, Ready replica too.
- One earlier run of the fixed script ended with `openbao.sh failed (exit 1)` after `OpenBao took the snapshot`; its message was
  not kept. The place and the time fit the same cause, which is not proven.

**After a review, the script proves what it did.** A second round on a new kind cluster and stand-in, with seven values, among them
70 values of 600 kB (a snapshot of 42078883 bytes, 42090814 encrypted). Each comparison is by SHA-256 of data and version.

- Five restores, each into a fresh store: 5 of 5, all seven equal, the active replica stopped afterwards rejoined. 47 to 51 s.
- The token used before the restore was refused at the first lookup, which answered 6 to 7 s after the restore's own answer. A lookup
  that still knew the token was not seen here; the stand-in server tests that case.
- The server's answer for an accessor that ended is `400` with `invalid accessor`; an empty mount lists as `404` with no errors.
- Over a store with changed values: without `--replace` refused (exit 2, 74 names, unchanged); with the argument it printed, all
  seven equal.
- [Two volumes lost](../docs/operations/openbao.md#two-volumes-lost): with two claims and their Pods deleted the new replicas stayed
  uninitialized. The runbook's commands as written gave three unsealed replicas with one cluster ID about 60 s later, the restore
  succeeded, all seven equal, and the next snapshot was uploaded.

## Time taken

| Step | Time |
|---|---|
| a new kind cluster | 25 s |
| a new store, its jobs and its Secret | 35 s |
| the snapshot job, 41 kB | 10 s |
| `fetch` | 1 s |
| `restore` before it restarted the replicas | 12 s |
| `restore` with the restart | 46 s |
| the way back after a wrong key, a new namespace | 78 s |
| `restore` of 42 MB, with the proof and the restart | 47 to 51 s |

Ten restores in a row with the final script, each into a fresh store (the namespace wiped): 10 of 10 succeeded, all four values equal
by hash each time, and after each one the replica that had been active was stopped and rejoined. They took 45 to 58 s (50, 55, 55, 54,
50, 45, 49, 46, 46, 58), about 110 s a round with the new store.

## What to remember

- Ready is not joined: after a restore the replicas restart together.
- A snapshot opens with `backup-age.key` and works only with the same unseal key. Both live outside the cluster.
- A new cluster uploads its empty store under its own build id: restore the lost cluster's id.
- R2 has no write-only key: the bucket lock protects the copies, not the key.

## The rehearsal as one command

`scripts/openbao-rehearsal.sh` (`make openbao-rehearsal`) does it since 2026-12-24
([openbao.md](../docs/operations/openbao.md#the-quarterly-rehearsal)): a new one-node kind cluster, the chart version and values and the
manifests of the repository, the kept unseal key by `openbao-key.sh restore`, three voters, `openbao-restore.sh restore` from the
bucket, then the SHA-256 of the canary `platform/rehearsal/canary` against the one kept by `make openbao-canary`. It differs from the
lab only as above: one node, a certificate from `openssl`, no Argo CD, no Cilium or Prometheus objects, and one added NetworkPolicy
(the API server; the one for a private S3 address is for the upload, which never happens here). Every CronJob is suspended and there
is no upload key.

Tried with made-up keys and the S3 server above, a first kind cluster playing the lab (canary, snapshot, cluster deleted), then the
command: 121 s, canary equal, nothing left. It restores one value by hash; the four and seven values above were the earlier, manual
rounds.

## From R2

On 2026-12-24, with the lab's own store and keys:

| Step | Result |
|---|---|
| first upload by the CronJob's job | `20261224T115611Z.snap.age`, 34452 bytes |
| `make openbao-restore-fetch` | the download, the decryption and the check passed in 1 s: 32793 bytes, Raft index 321 |

The first `make openbao-rehearsal` with the lab's snapshot, taken after the canary was written (35476 bytes, 33817 decrypted, Raft
index 360):

```
openbao rehearsal 2026-12-24: snapshot bda65c57/20261224T125720Z.snap.age restored, canary equal, 153 s
```

The policies and roles equalled the files, no root token was left, and the throwaway cluster was deleted. Each rehearsal adds a row:

| Date | Build id | Steps and times | What differed |
|---|---|---|---|
| 2026-12-24 | `bda65c57` | fetch and check 17 s (with the wait for the `yes`; the download about 1 s), new kind cluster 28 s, install 3 s, three replicas 63 s, restore 40 s, compare 0 s, delete 2 s; 153 s in all | nothing: the first one |
