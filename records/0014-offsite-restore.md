# 14. An off-site etcd copy and a Velero restore

## Goal

Prove decision 9A, "A restore must work without the machine it came from", for two things: etcd, through an encrypted snapshot in the second company's R2 bucket that can be fetched and read without the cluster, and the cluster's objects, through Velero, which backs up a namespace to the same bucket and restores it after the namespace was deleted. Exercise 14 (step 7, Task 8): `make etcd-offsite-backup`, `make etcd-offsite-fetch` and a Velero backup and restore of a small namespace, with the request probe running.

## Commands

Run from the repository root, with `~/.config/orrery/backup-s3.env` and `~/.config/orrery/backup-age.key` in place (never print them). Set once:

```
K=~/.local/state/orrery/kubeconfig
```

**0. Check that Velero is installed and its location is usable.** External Secrets makes the Secret `velero-r2-credentials` from OpenBao (until 2026-12-25 `make gitops-up` made it), and `make gitops-up` makes the BackupStorageLocation `r2` (prefix `<bucket>/orrery/<build id>/velero`) from `backup-s3.env`; Argo CD installs Velero itself. The Pod must run under the restricted Pod Security level, and the location must be `Available`, which means Velero wrote and read a test object in R2:

```
make gitops-status
kubectl --kubeconfig "${K}" -n velero get pods -o wide
kubectl --kubeconfig "${K}" -n velero get backupstoragelocations.velero.io
```

**1. Copy etcd off site.** A fresh snapshot is taken from a control plane, encrypted with age to the public recipient, uploaded to R2, and all but the newest 7 copies are deleted. Run it twice to see two copies listed:

```
make etcd-offsite-backup
make etcd-offsite-backup
```

**2. Fetch the newest copy and read it.** This downloads the newest copy, checks the age header, decrypts it into a mode-700 temporary directory as a mode-600 file, runs `etcdutl snapshot status`, and removes the plaintext and the download. Then the same with the build id and no cluster, for when the machine is gone (the build id is the first 8 characters of the `kube-system` UID, and it is in the object path that step 1 printed):

```
make etcd-offsite-fetch
make etcd-offsite-fetch BUILD_ID=bda65c57
```

**3. The Velero drill, with the probe running.** Start the probe for 90 s in the background, then make a small namespace, back it up, delete it and restore it. `DURATION_SECONDS` is required: without it the probe exits 2 at usage. The names carry the start time, so a second run does not collide with the first:

```
K="kubectl --kubeconfig $HOME/.local/state/orrery/kubeconfig"
ts=$(date -u +%Y%m%dt%H%M%S); B=drill-$ts; R=drill-restore-$ts; NS=velero-drill
make probe-run DURATION_SECONDS=90 &
$K create namespace $NS
$K -n $NS create configmap drill-data --from-literal=answer=42 --from-literal=when=$ts
$K -n $NS create serviceaccount drill-sa
$K -n $NS create role drill-role --verb=get --resource=configmaps
$K -n $NS create rolebinding drill-rb --role=drill-role --serviceaccount=$NS:drill-sa
$K apply -f - <<YAML
apiVersion: velero.io/v1
kind: Backup
metadata: {name: $B, namespace: velero}
spec: {includedNamespaces: [$NS], storageLocation: r2, ttl: 24h0m0s, snapshotVolumes: false, defaultVolumesToFsBackup: false}
YAML
until [[ "$($K -n velero get backups.velero.io $B -o jsonpath='{.status.phase}')" == Completed ]]; do sleep 5; done
$K delete namespace $NS --wait=true --timeout=300s
$K apply -f - <<YAML
apiVersion: velero.io/v1
kind: Restore
metadata: {name: $R, namespace: velero}
spec: {backupName: $B, includedNamespaces: [$NS]}
YAML
until [[ "$($K -n velero get restores.velero.io $R -o jsonpath='{.status.phase}')" == Completed ]]; do sleep 5; done
$K -n velero get restores.velero.io $R -o jsonpath='{.status.warnings} {.status.errors}{"\n"}'
$K -n $NS get configmap/drill-data serviceaccount/drill-sa role/drill-role rolebinding/drill-rb -o name
$K -n $NS get configmap drill-data -o jsonpath='{.data}'
wait
$K delete namespace $NS --wait=true --timeout=300s
```

**4. Check the sizes afterwards.**

```
make capacity-check
```

## Expected

Run on 2026-12-12 on the laptop cluster, build id `bda65c57`.

**Set-up.** Velero chart 12.2.5 (sha256-locked), Velero v1.18.2 and velero-plugin-for-aws v1.14.5 (digest-pinned), installed by Argo CD (PR #55, merged as 6349d60). `make gitops-up` exited 0 and made the Secret and the location; the Application `velero` was Synced and Healthy. The Pod ran on `orrery-cp1` under the restricted Pod Security level. The location `r2` was `Available`: R2 accepted the credentials, the path-style URL and `checksumAlgorithm: ""`.

**The off-site copy.**

| Step | Result | Time |
|---|---|---|
| `make etcd-offsite-backup` | snapshot from `orrery-cp1`, age-encrypted, uploaded as `20261212T130916Z.db.age`, 58228251 bytes (s5cmd 2.3.0, `S3_ENDPOINT_URL`, region `auto`) | 14 s (the snapshot itself 2 s) |
| `make etcd-offsite-backup` again | uploaded `20261212T134606Z.db.age`, 58228251 bytes; printed both kept copies | 12 s |
| `make etcd-offsite-fetch` (PR #57, merged as 88e2cc8) | newest copy downloaded, age header checked, decrypted, `etcdutl` 3.7.4 `snapshot status`; plaintext and download removed, no temporary directory left | 10 s |
| `make etcd-offsite-fetch BUILD_ID=bda65c57` | same status, without asking the cluster | 9 s |

- **The status** was the same both times: hash `c6bd3bf`, revision 1019826, total keys 1624, total size 58 MB, version 3.7.0.
- The decrypted copy exists only as a mode-600 file in a mode-700 directory, and only while `etcdutl` reads it.

**The Velero drill** (namespace `velero-drill`: a ConfigMap, a ServiceAccount, a Role and a RoleBinding), with `make probe-run DURATION_SECONDS=90` alongside.

| Step | Result | Time |
|---|---|---|
| Backup | `Completed`, 7/7 items | 5 s |
| Delete the namespace | gone | 6 s |
| Restore | `Completed`, 1 warning, 0 errors; all 4 objects back, the ConfigMap data identical | 5 s |
| The drill in all | the probe made 450 requests, 0 failed | 96 s |

The drill backup expires after its 24 h TTL.

**`make capacity-check` afterwards:** 16 checks passed. 105 containers were checked over about 5.2 h of history. Velero had under 1 h of history, so it was not judged yet. The over-request warnings are pre-existing.

**Pass mark.** Decision 9A asks that a restore works without the machine it came from. The `--build` fetch and the Velero restore meet it for etcd and for cluster objects. The database has its own backups (step 6, [10](0010-point-in-time-restore.md)).

## What happened

Both drills ran on 2026-12-12. Five things came up on the way; the first three were fixed in PR #57 and the fourth is open.

- **A stale CA file made the probe fail every request.** The 2026-12-11 rebuild made a new lab CA, but `~/.local/state/orrery/orrery-ca.crt` still held the 2026-12-10 one (subject key ID `78:11…` against the served certificate's authority key ID `33:62…`). `make probe-run` failed all requests with curl 60 until `make ca-export`. `gitops-up` now exports the CA at its end, and the probe hints at `make ca-export` on curl 60.
- **The restore runbook sourced `backup-s3.env`**, against the repo's rule that it is read only as data. It was replaced by `make etcd-offsite-fetch`, which needs no cluster with `--build`.
- **The kept-copies list was empty with fewer than 7 copies.** Bash's `${a[@]: -7}` is empty on a shorter array. Fixed, with tests for 1 and 9 copies.
- **The restore's 1 warning was not read.** Velero keeps restore results in object storage, and reading them needs the `velero` CLI (not pinned) or a DownloadRequest. Open: "Completed" with a warning was accepted on the evidence of the 4 objects and the ConfigMap data.
- **My first drill run called `make probe-run` without `DURATION_SECONDS`**, which exits 2 at usage, and the drill went on without it. The probe ran in the second run, which is the one in *Expected*.

## Time taken

- Off-site copy: 14 s and 12 s. Fetch: 10 s, and 9 s with `BUILD`.
- Velero drill: backup 5 s, namespace deletion 6 s, restore 5 s; 96 s from the probe's start to its end.

## What to remember

- A backup is proven by a restore that does not use the machine it came from: `make etcd-offsite-fetch BUILD_ID=<build id>` reads the copy with only the two files in `~/.config/orrery/` and the build id.
- The decrypted snapshot is secret material: a mode-600 file in a mode-700 directory, removed right after `etcdutl` reads it.
- Velero restores cluster objects, not volume data; the database has its own backups. Its 7/7 items and the ConfigMap's identical data are the proof, not the word `Completed`: read the restore's warnings too.
- After a rebuild, export the lab CA again, or every probe request fails with curl 60.
- Test retention code below and above its limit, and make a drill script check each step's exit code, not only its output.
