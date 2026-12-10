# 10. Backups to Cloudflare R2, and a point-in-time restore

## Goal

Send the database's WAL and daily base backups off the laptop to a Cloudflare R2 bucket through CloudNativePG's Barman Cloud plugin, then prove they
work: empty a table on purpose, restore the database into a new Cluster to a minute before that, and check the rows are back. Exercise 9 of step 6.
The live run has not been done yet: *Expected*, *What happened* and *Time taken* below are filled in after it.

## Commands

All from the repository root, with the orrery kubeconfig (the default kubeconfig points at another cluster). The owner has made the bucket, the
token and `~/.config/orrery/backup-s3.env` first ([operate.md](../docs/operations/operate.md#back-up-and-restore-the-database-cloudflare-r2)).

```
cd ~/Documents/projects/k8s/repo/orrery
K=~/.local/state/orrery/kubeconfig

# 1. The ObjectStore and its Secret, from the file (nothing is printed). The plugin Application brings the ObjectStore CRD first.
make gitops-up
kubectl --kubeconfig "$K" -n app get objectstore app-db-r2
# (the Cluster's plugin entry and the policies arrive with the merge of this change; the order is in the runbook)

# 2. A write loop, so there is data and WAL (the Pod inserts five rows a second into writer_drill).
make writer DURATION=900          # in a second terminal; note the .acks path it prints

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
kubectl --kubeconfig "$K" -n app get backup app-db-manual-1 -w

# 4. The target time T (UTC), then what the table held at T, then empty it.
PRIMARY=$(kubectl --kubeconfig "$K" -n app get cluster app-db -o jsonpath='{.status.currentPrimary}')
q() { kubectl --kubeconfig "$K" -n app exec "$PRIMARY" -c postgres -- psql -d service_template -qAt -c "$1"; }
T=$(q "select to_char(clock_timestamp() at time zone 'UTC', 'YYYY-MM-DD HH24:MI:SS') || '+00'")
sleep 5
q "select count(*), max(n) from writer_drill where at <= '${T}'::timestamptz - interval '2 seconds'"    # A: what must come back
q "delete from writer_drill"

# 5. Restore to T into a new Cluster, and read the same query there.
sed "s/__TARGET_TIME__/${T}/" gitops/app-db/restore/cluster-restore.yaml.tmpl | kubectl --kubeconfig "$K" apply -f -
kubectl --kubeconfig "$K" -n app get cluster app-db-restore -w
kubectl --kubeconfig "$K" -n app exec app-db-restore-1 -c postgres -- psql -d service_template -qAt -c \
  "select count(*), max(n) from writer_drill where at <= '${T}'::timestamptz - interval '2 seconds'"      # equals A
kubectl --kubeconfig "$K" -n app exec app-db-restore-1 -c postgres -- psql -d service_template -qAt -c \
  "select count(*) from writer_drill where at > '${T}'::timestamptz + interval '2 seconds'"              # 0: nothing after T

# 6. Clean up: the restore Cluster, and read how long it took and how big the backup is.
kubectl --kubeconfig "$K" -n app delete cluster app-db-restore
kubectl --kubeconfig "$K" -n app delete ciliumnetworkpolicy app-db-restore
kubectl --kubeconfig "$K" -n app get backup app-db-manual-1 -o jsonpath='{.status.startedAt} {.status.stoppedAt}{"\n"}'
```

What each step does: the plugin's sidecar, injected into every instance Pod, pushes each finished WAL file and the base backup to the bucket
(`s3://<bucket>/orrery/app-db/`); the restore Cluster has a recovery Job that fetches the newest base backup before `T`, then replays archived WAL up to `T` and stops.
It has no `plugins:` entry, so it never archives into the source's path.

## Expected

Not recorded yet (no live run).

## What happened

Not run yet.

## Time taken

Not run yet.

## What to remember

- The ObjectStore and its Secret are made by `make gitops-up` from a file outside Git, because the endpoint holds the Cloudflare account ID. The Cluster names the
  ObjectStore, so the file must exist before the change that adds the plugin to the Cluster is synced, or archiving fails until it does.
- The restore Cluster must not be a WAL archiver: a restore that archives under the source's server name writes into the source's backups.
- The in-core `cnpg_collector_last_available_backup_timestamp` is not set for backup plugins; the plugin has its own
  `barman_cloud_cloudnative_pg_io_last_available_backup_timestamp`, which the alert `DatabaseBackupTooOld` uses.
- The plugin and sidecar images carry no cosign signature (`cosign verify`: "no signatures found"); they are pinned by digest, like the allowlisted PostgreSQL image.
- The sidecar image the operator injects is a new image in namespace `app`: the image policy must allowlist it, or the instance Pods are refused.
