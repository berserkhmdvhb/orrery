# 10. Backups to Cloudflare R2, and a point-in-time restore

## Goal

Send the database's WAL and daily base backups off the laptop to a Cloudflare R2 bucket through CloudNativePG's Barman Cloud plugin, then prove they
work: empty a table on purpose, restore the database into a new Cluster to a minute before that, and check the rows are back. Exercise 9 of step 6.
The live run was done on 2026-12-10 and passed; its numbers are below. Write the full resource name `backups.postgresql.cnpg.io`: a bare `backup` is
Longhorn's ([troubleshooting.md](../docs/operations/troubleshooting.md#kubectl-get-backup-says-notfound-or-shows-longhorns-backups)).

## Commands

All from the repository root, with the orrery kubeconfig (the default kubeconfig points at another cluster). The owner has made the bucket, the
token and `~/.config/orrery/backup-s3.env` first ([operate.md](../docs/operations/operate.md#back-up-and-restore-the-database-cloudflare-r2)).

```
cd ~/Documents/projects/k8s/repo/orrery
K=~/.local/state/orrery/kubeconfig

# 1. The ObjectStore and its Secret, from the file (nothing is printed). The plugin Application brings the ObjectStore CRD first.
make gitops-up
kubectl --kubeconfig "$K" -n app get objectstores.barmancloud.cnpg.io app-db-r2

# 2. A write loop, so there is data and WAL (the Pod inserts five rows a second into writer_drill).
make writer-run DURATION_SECONDS=900          # in a second terminal; note the .acks path it prints

# 3. A base backup now.
kubectl --kubeconfig "$K" apply -f - <<'YAML'
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: {name: app-db-manual-1, namespace: app}
spec:
  cluster: {name: app-db}
  method: plugin
  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}
YAML
kubectl --kubeconfig "$K" -n app get backups.postgresql.cnpg.io app-db-manual-1 -w

# 4. The target time T from the server's clock (it may be chosen after the fact), what the table held at T, then empty it.
PRIMARY=$(kubectl --kubeconfig "$K" -n app get cluster.postgresql.cnpg.io app-db -o jsonpath='{.status.currentPrimary}')
q() { kubectl --kubeconfig "$K" -n app exec "$PRIMARY" -c postgres -- psql -d service_template -qAt -c "$1"; }
T=$(q "select to_char(clock_timestamp() at time zone 'utc', 'YYYY-MM-DD HH24:MI:SS.MS') || '+00'")
sleep 5
q "select pg_walfile_name(pg_switch_wal())"            # the segment that holds T; repeat the next line until it is archived
q "select last_archived_wal from pg_stat_archiver"
q "select count(*), max(n) from writer_drill where at <= '${T}'::timestamptz"    # A: what must come back
q "delete from writer_drill"

# 5. Restore to T into a new Cluster, and read the same query there.
sed "s/__TARGET_TIME__/${T}/" gitops/app-db/restore/cluster-restore.yaml.tmpl | kubectl --kubeconfig "$K" apply -f -
kubectl --kubeconfig "$K" -n app get cluster.postgresql.cnpg.io app-db-restore -w
kubectl --kubeconfig "$K" -n app exec app-db-restore-1 -c postgres -- psql -d service_template -qAt -c \
  "select count(*), max(n) from writer_drill where at <= '${T}'::timestamptz"                           # equals A
kubectl --kubeconfig "$K" -n app exec app-db-restore-1 -c postgres -- psql -d service_template -qAt -c \
  "select count(*) from writer_drill where at > '${T}'::timestamptz"                                      # 0: nothing after T

# 6. Clean up: the restore Cluster, and read how long it took and how big the backup is.
kubectl --kubeconfig "$K" -n app delete cluster.postgresql.cnpg.io app-db-restore
kubectl --kubeconfig "$K" -n app delete ciliumnetworkpolicy app-db-restore
kubectl --kubeconfig "$K" -n app get backups.postgresql.cnpg.io app-db-manual-1 -o jsonpath='{.status.startedAt} {.status.stoppedAt}{"\n"}'
```

What each step does: the plugin's sidecar, injected into every instance Pod, pushes each finished WAL file and the base backup to the bucket
(`s3://<bucket>/orrery/app-db/`); the restore Cluster has a recovery Job that fetches the newest base backup before `T`, then replays archived WAL up to `T` and stops.
It has no `plugins:` entry, so it never archives into the source's path.

## Expected

- **Archiving:** after the change merged, app-db rolled in 76 s (both instances with the `plugin-barman-cloud` sidecar, 0 restarts) and `ContinuousArchiving` was
  True. Segments 3D and 3E reached R2 at 07:40:36 and 07:40:53, 0.7 to 0.9 s each, no errors.
- **The backup:** `app-db-manual-1` (id 20261210T074322) ran on the standby app-db-2, 07:43:22 to 07:43:27: 5 s, WAL 3E to 3F. The ObjectStore status then showed
  `firstRecoverabilityPoint` and `lastSuccessfulBackupTime` both 07:43:27Z.
- **The restore:** `Cluster in healthy state`, 1/1 ready, 81.9 s after `apply` (07:54:18.6 to 07:55:40.6), on orrery-cp2.
- **The rows:** 1086 restored, 1086 expected (source rows with `at` <= T), none missing, none extra.

## What happened

- **The writer** ran 07:42:53 to 07:49:53: 2104 acknowledged, 0 failed. The table held 2120 rows: the 16 extra were writes in flight while its Pod was being
  deleted; they committed, were never acknowledged (allowed), and all fall after T.
- **T** = `2026-12-10 07:46:30.437+00`, chosen after the fact (the live mark was lost to the `backup` name clash below), 3 minutes after the backup ended.
  Then `pg_switch_wal()` and archiving through segment 41; `make writer-check` said all 2104 acknowledged writes were in the table. This run's 2120 rows were deleted.
- **PASS.** 1086 acknowledged writes had `at` <= T and all were restored; 1018 had `at` > T and none was. The last restored row is n=1086 at 07:46:30.344438 and the
  first one not restored is n=1087 at 07:46:30.587796: T (.437) falls inside that 243 ms gap, so recovery stopped in the right place, to the millisecond.
- **The restore Pod** was created at 07:55:11 with the plugin sidecar (the template names the plugin in `externalClusters`), rolled at 07:55:21 and recreated at
  07:55:24 without it: about 13 s of the 81.9 s.
- **The restored cluster's archiver:** `plugins: null`, the archive command is CloudNativePG's own `wal-archive` (no plugin), `pg_stat_archiver` archived=4 failed=5
  (the no-op path), and the ObjectStore status lists the server `app-db` only. One failure on app-db's own counter (`failed_count` 1, at 04:08:47) is hours older than
  the switch to R2 and unrelated.
- **The name clash.** The drill's poll `kubectl get backup` read Longhorn's `backups.longhorn.io` and timed out on a backup that had completed in 5 s. Every command now
  uses `backups.postgresql.cnpg.io`, a test keeps it so, and the other duplicate names are in the troubleshooting entry
  ([kubectl get backup says NotFound or shows Longhorn's backups](../docs/operations/troubleshooting.md#kubectl-get-backup-says-notfound-or-shows-longhorns-backups)).
- **Cleanup:** the restore Cluster and its policy deleted; 0 Pods and 0 PVCs left, the Longhorn volume gone within 30 s; app-db healthy (2/2, primary app-db-1);
  19 Applications Synced and Healthy. The Backup object stays; its data follows the 7 day retention.

**Memory** (Prometheus scrapes every 30 s and misses the 5 s backup, so the peaks are the cgroup's `memory.peak`, read with `python3` because the sidecar image has no `cat`):

| Container | Peak | Now | Prometheus working-set max | CPU p95 | CPU max |
|---|---|---|---|---|---|
| sidecar on app-db-2 (ran the base backup) | 175 MiB | 52 MiB | 18 MiB | 0 m | 86 m |
| sidecar on app-db-1 (primary, WAL archiving) | 76 MiB | 21 MiB | 17 MiB | 7 m | 10 m |
| recovery Job sidecar | gone | | 20 MiB | | 103 m |
| recovery Job `full-recovery` | gone | | 49 MiB | | |
| plugin Pod (cnpg-system) | 22 MiB | | 17 MiB | | |

The sidecar's size, by the rule of [0004-sizing.md](0004-sizing.md) (request = 1.1 x the steady use, the limit with headroom over the peak): request 10m CPU and 64Mi
(1.1 x 52 MiB, rounded up), limit 512Mi (2.9 x the backup peak, which was measured on a tiny database: re-measure when it grows), no CPU limit (the bursts reach about 100m).
The plugin Pod's guess of 64Mi/128Mi in `gitops/values/barman-cloud.yaml` holds (peak 22 MiB).

**Not measured.** The backup's size: neither the plugin nor CloudNativePG reports it in the Backup status, and listing the bucket needs the owner's credentials; the
database is small (2 to 3 WAL segments of data).

**Confirmed in the bucket.** The owner checked in the Cloudflare dashboard (2026-12-10, 08:06 UTC) that `orrery/app-db/wals/` holds only the timeline-5 folder
`0000000500000000`. The restore promoted to timeline 6, so any write by it would have shown as a `00000006...` folder: there is none, and the restore wrote nothing under app-db's path.
The restored cluster's configuration and counters (no archiver plugin, the no-op `wal-archive`) say the same.

**A flaky test.** The writer's timing test ("the loop is open: a stalled attempt does not delay the next...") failed once under load during a CI-parity run and passed when rerun; the test is unchanged.

## Time taken

- Rollout of the plugin entry: 76 s. First WAL in the bucket: under 1 s each.
- Base backup: 5 s. Restore, `apply` to Ready: 81.9 s (of which about 13 s the roll without the sidecar).
- From the writer's start (07:42:53) to the restored cluster being Ready (07:55:40): about 13 minutes.

## What to remember

- The ObjectStore and its Secret are made by `make gitops-up` from a file outside Git, because the endpoint holds the Cloudflare account ID. The Cluster names the
  ObjectStore, so the file must exist before the change that adds the plugin to the Cluster is synced, or archiving fails until it does.
- The restore Cluster must not be a WAL archiver: a restore that archives under the source's server name writes into the source's backups.
- The in-core `cnpg_collector_last_available_backup_timestamp` is not set for backup plugins; the plugin has its own
  `barman_cloud_cloudnative_pg_io_last_available_backup_timestamp`, which the alert `DatabaseBackupTooOld` uses.
- The plugin and sidecar images carry no cosign signature (`cosign verify`: "no signatures found"); they are pinned by digest, like the allowlisted PostgreSQL image.
- The sidecar image the operator injects is a new image in namespace `app`: the image policy must allowlist it, or the instance Pods are refused.
