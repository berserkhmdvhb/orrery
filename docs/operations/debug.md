# Debug

How to gather evidence before changing anything, then how to find a node's missing logs or traces. **Every debugging session ends in
an entry in [troubleshooting.md](troubleshooting.md)** (symptom, check, cause, fix) once the cause is known. The order of the whole
runbook set is in [end-to-end.md](end-to-end.md#9-when-something-fails). All commands run from the repository root:

```
cd ~/Documents/projects/k8s/repo/orrery
```

## See what a script runs

To see every command a script runs, add `-v` (`scripts/<script>.sh -v ...`) or `V=1` (`V=1 make <target>` and `make <target> V=1` both work; `ORRERY_VERBOSE=1` too). Commands that change something print with `▶`, reads with `▷`, both masked; a path under the repository prints as `scripts/...`, not in full (`▷ scripts/virt.sh list --all`). Never use `bash -x`: it prints secrets. `DRY_RUN=1 make <target>` prints the `▶` lines and runs none of them (the `▷` reads still run).

## Gather evidence first

Before you delete, restart or re-sync anything, capture what the cluster says now. A deleted namespace or a restarted Pod takes
its evidence with it.

### Argo CD: controller logs, conditions and finalizers

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd logs argocd-application-controller-0 --tail=200
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd get application <name> -o jsonpath='{.status.conditions}{"\n"}{.status.operationState.message}{"\n"}{.metadata.finalizers}{"\n"}'
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd get application <name> -o yaml
```

Read `status.conditions` (the error text), `status.operationState.message`, `status.sync.revision` (the commit it is on) and the
finalizers: a `resources-finalizer` or `pre-delete-finalizer` explains an Application that will not go away.

### Events, including those of a deleted namespace

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get events -A --sort-by=.lastTimestamp
```

The cluster keeps Events for about an hour and drops those of a deleted namespace. Loki keeps them for 48 hours; port-forward
`svc/loki 3100:3100` and run the query of [operate.md](operate.md#find-the-logs-and-events-of-a-deleted-namespace)
(`{service_name="k8s-events", k8s_namespace_name="<ns>"}`).

### Talos: logs and dmesg

```
talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n 10.231.0.21 -e 10.231.0.21 dmesg | tail -50
talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n 10.231.0.21 -e 10.231.0.21 logs kubelet | tail -50
talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n 10.231.0.21 -e 10.231.0.21 service
```

(the node IPs are `.11`, `.12` and `.13` for `orrery-cp1`, `orrery-cp2` and `orrery-cp3`). The same lines are in Loki as
`{service_name="talos-kernel"}` and `{service_name="kubelet"}` while the log pipeline works.

### The timed watchers

For anything that takes minutes (a sync, a teardown), start these in separate terminals first, and keep their output: it gives
the timeline that the end state cannot.

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd logs -f argocd-application-controller-0 | while IFS= read -r l; do printf '%s %s\n' "$(date +%T)" "${l}"; done
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get events -A -w | while IFS= read -r l; do printf '%s %s\n' "$(date +%T)" "${l}"; done
while true; do printf '%s ' "$(date +%T)"; kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get pv,ns --no-headers 2>&1 | tr '\n' ';'; echo; sleep 2; done
```

Stop them with Ctrl-C. Quote the timestamps in the troubleshooting entry.

### A sync keeps retrying an old revision

**Symptom.** After a fix is merged, an Application keeps retrying the operation of the old commit (`status.operationState.syncResult.revision`
is not the new one), or `OutOfSync` stays although Git is right.

**Check.** Compare the commit Argo CD is on with Git, and look at the running operation:

```
git rev-parse origin/main
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd get application <name> -o jsonpath='{.status.sync.revision}{"\n"}{.operation}{"\n"}'
```

**Fix.** Terminate the stuck operation, then make Argo CD read Git again:

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd patch application <name> --type=merge -p '{"operation":null}'
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd annotate application <name> argocd.argoproj.io/refresh=hard --overwrite
```

*Expected:* within a minute the Application is on the new revision and `Synced`. In Task 6's run this was worked around with a fresh
start; the same two commands are in
[the `admission-create` entry](troubleshooting.md#the-monitoring-sync-loops-on-the-admission-create-hook-job). If it still waits,
`make gitops-down`, `make down` and a new build is the last resort, and the teardown works with a half-synced Application.

## Node debugging the Talos way

A Talos node has no shell and no SSH. Everything you would read on a Linux host is read with `talosctl`, through the Talos API, so it works even when the kubelet or the Pod network does not. Set once (the node IPs are `.11`, `.12` and `.13`):

```
K=~/.local/state/orrery/local/kubeconfig; T=~/.local/state/orrery/local/talosconfig; NIP=10.231.0.11
```

| You want | Command | What it shows |
|---|---|---|
| the kernel's and Talos's own log | `talosctl --talosconfig "$T" -n $NIP dmesg \| tail -50` | `[talos]` lines (OOM controller, config applies), kernel errors; a full disk leaves **no** line here |
| the kubelet's log | `talosctl --talosconfig "$T" -n $NIP logs kubelet \| grep eviction_manager` | which threshold fired, the ranking of the Pods, the Pod it evicted |
| the mounts | `talosctl --talosconfig "$T" -n $NIP get mounts` | `EPHEMERAL` (`/var`, shared by etcd, the kubelet and containerd) and the Longhorn disk |
| disk use by directory | `talosctl --talosconfig "$T" -n $NIP usage /var -d1` | where the bytes are (`lib`, `log`) |
| etcd | `talosctl --talosconfig "$T" -n $NIP etcd status` | DB size, leader, errors, per member |
| memory and stall | `talosctl --talosconfig "$T" -n $NIP read /proc/meminfo` and `read /proc/pressure/memory` | `MemAvailable`; PSI `some` and `full` (`total` is microseconds of stall since boot) |
| the kubelet's own limits | `kubectl --kubeconfig "$K" get --raw /api/v1/nodes/<node>/proxy/configz` | `evictionHard`, `evictionSoft`, `kubeReserved`, `systemReserved` as the kubelet runs them |
| free space as the kubelet sees it | `kubectl --kubeconfig "$K" get --raw /api/v1/nodes/<node>/proxy/stats/summary` | `node.fs.availableBytes`, `node.memory.availableBytes` |
| the node's conditions | `kubectl --kubeconfig "$K" describe node <node>` | `DiskPressure`, `MemoryPressure`, the taints, the Events |

A privileged debug Pod is for what `talosctl` cannot show (a shell, `du` of a Pod's directory):

```
kubectl --kubeconfig "$K" debug node/<node> -n <ns> --profile=sysadmin --image=busybox:1.37.0 -it -- sh
# the node's root is at /host: df -h /host/var; du -xsh /host/var/lib/etcd
```

Two cautions measured in [records/0012-node-pressure.md](../../records/0012-node-pressure.md):

- **Under `DiskPressure` the kubelet evicts the debug Pod at once** (`The node had condition: [DiskPressure]`): use `talosctl` while the condition holds, and the Pod after it clears. The condition holds for 5 minutes after the space comes back (`evictionPressureTransitionPeriod`).
- **A memory squeeze does not set `MemoryPressure`.** Talos's OOM controller kills a BestEffort cgroup on a stall (PSI `full`) before the kubelet's 100 MiB threshold; look for `OOM controller triggered` in `dmesg`, and read the PSI totals before and after. See [A node stalls on memory but stays Ready](troubleshooting.md#a-node-stalls-on-memory-but-stays-ready) and [A node reports DiskPressure](troubleshooting.md#a-node-reports-diskpressure).

## A node's logs are missing

The alert `LogPipelineSilent` fires for a node when its `otel-agent` accepted no log records for 10 minutes (or reports no metrics).
Work from the node outwards.

1. Is there an agent Pod on that node, and is it Ready?

   ```
   kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring get pods -l app.kubernetes.io/instance=otel-agent -o wide
   ```

   *Expected:* three Pods `1/1 Running`, one per node. A node without a Pod: the DaemonSet needs the control plane toleration
   (`tolerations` in `gitops/values/otel-agent.yaml`) and the node must be Ready.
2. What does the agent say?

   ```
   kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring logs ds/otel-agent-agent --tail=50
   ```

   *Expected:* no `error`. Typical lines: `connection refused` to `loki.monitoring.svc:3100` (Loki is down: step 5), `permission denied`
   on `/var/log/pods` (the agent must run as root, see the record), `unknown type` (a wrong component name: `make gitops-lint` catches it).
3. Is the agent receiving, and exporting?

   ```
   kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/monitoring-kube-prometheus-prometheus 9090:9090
   curl -sG 127.0.0.1:9090/api/v1/query --data-urlencode 'query=sum by (node) (rate(otelcol_receiver_accepted_log_records{job="monitoring/otel-agent"}[5m]))'
   curl -sG 127.0.0.1:9090/api/v1/query --data-urlencode 'query=sum by (node) (rate(otelcol_exporter_send_failed_log_records[5m]))'
   ```

   *Expected:* three nodes above 0 in the first, nothing (or 0) in the second. An empty first result: the agent is not scraped; check the target
   `monitoring/otel-agent` on http://127.0.0.1:9090/targets (the node IP and port 8888).
4. Do Talos's own logs reach the agent? The agent listens on `127.0.0.1:54170` (service logs) and `127.0.0.1:54171` (kernel). Check what
   the node sends:

   ```
   talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n 10.231.0.21 -e 10.231.0.21 get machineconfig -o yaml | grep -A4 -E 'logging:|KmsgLogConfig'
   talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n 10.231.0.21 -e 10.231.0.21 get kmsglogconfig
   ```

   *Expected:* the destination `tcp://127.0.0.1:54170/` (`json_lines`) and a `KmsgLogConfig` with `tcp://127.0.0.1:54171/`. Missing: re-apply the
   Talos root (`make cluster-up`; the patch is `talos/patches/logging.yaml`).
5. Does Loki have the node?

   ```
   kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/loki 3100:3100
   curl -s 127.0.0.1:3100/ready
   curl -s 127.0.0.1:3100/loki/api/v1/label/k8s_node_name/values
   ```

   *Expected:* `ready` and all three node names. Loki not ready: `kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring describe pod loki-0` (its volume:
   [a Longhorn volume is degraded](troubleshooting.md#a-longhorn-volume-is-degraded)).
6. Are the offsets blocking a re-read? The agent keeps its read position per file in `/var/lib/otel-agent` on the node. To read a file again
   from its start, delete that directory's content on that node and restart the agent (only when you know the lines were lost, since it
   re-sends everything still on the node):

   ```
   talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n 10.231.0.21 -e 10.231.0.21 ls -l /var/lib/otel-agent
   ```

## Traces do not arrive

1. Is the sender pointed at the node IP? Inside the cluster the target is `status.hostIP` port 4317 (gRPC) or 4318 (HTTP), not a Service name.
   From a Pod:

   ```
   kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n default run nettest --rm -it --restart=Never --image=busybox:1.37 -- nc -zv 10.231.0.21 4317
   ```

   *Expected:* `open`. A refusal: the agent on that node is not Running ([above](#a-nodes-logs-are-missing), step 1).
2. Does the agent export spans?

   ```
   curl -sG 127.0.0.1:9090/api/v1/query --data-urlencode 'query=sum by (exporter) (rate(otelcol_exporter_sent_spans[5m]))'
   curl -sG 127.0.0.1:9090/api/v1/query --data-urlencode 'query=sum by (exporter) (rate(otelcol_exporter_send_failed_spans[5m]))'
   ```

   *Expected:* the first above 0 while the sender runs, the second empty. (A metric that has never failed does not exist yet: an empty result
   is normal.) A failure here is `LogExportFailing`: Tempo is not Ready or `tempo.monitoring.svc:4317` is unreachable.
3. Is Tempo up, and does it list the trace?

   ```
   kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/tempo 3200:3200
   curl -s 127.0.0.1:3200/ready
   curl -sG 127.0.0.1:3200/api/search --data-urlencode 'q={ resource.service.name = "orrery-smoke" }'
   ```

   *Expected:* `ready`, and the traces within about a minute of sending (a search right after sending can show only some of them).
4. Is the trace older than 48 hours? Tempo keeps 48 hours (`tempo.retention`).

## Off-site backups: what is in the bucket, and what does Velero say?

Read-only. Never print `backup-s3.env`: the bucket name and the endpoint are private. For evidence on Velero, ask the cluster; for the bucket, the client with the environment of [the off-site restore](operate.md#keep-etcd-off-site-and-restore-from-the-off-site-copy) (the first three lines of its block).

```
K=~/.local/state/orrery/local/kubeconfig
kubectl --kubeconfig "${K}" -n velero get backupstoragelocations.velero.io -o custom-columns=N:.metadata.name,PHASE:.status.phase,LAST:.status.lastValidationTime
kubectl --kubeconfig "${K}" -n velero get backups.velero.io,restores.velero.io -o custom-columns=KIND:.kind,N:.metadata.name,PHASE:.status.phase,ERR:.status.errors,EXPIRES:.status.expiration
kubectl --kubeconfig "${K}" -n velero logs deployment/velero --tail 50
kubectl --kubeconfig "${K}" -n velero describe backups.velero.io <name>
.tools/bin/s5cmd ls "s3://${S3_BUCKET}/orrery/*/etcd/*"     # the etcd copies, by build id
```

The location's `PHASE` is `Available` when Velero could write and read a test object; the log names the reason otherwise. Argo CD's view of the Application: `kubectl --kubeconfig "${K}" -n argocd get applications.argoproj.io velero`.

## OVHcloud: what does the project hold?

Before reading logs, know what exists. `ORRERY_ENV=ovh make ovh-check` counts it per region and type, read-only, without printing an address, ID or name ([teardown.md](teardown.md#ovhcloud-teardown-and-the-empty-check)). For evidence on one resource, list by type with the pinned CLI (the credentials file loaded as in [teardown.md](teardown.md#a-teardown-that-failed-half-way)); every call here only reads:

```
openstack --os-region-name UK1 server list -c Name -c Status -f value
openstack --os-region-name UK1 loadbalancer list -c name -c provisioning_status -c operating_status -f value
openstack --os-region-name UK1 limits show --absolute
```

*Expected:* three servers `ACTIVE`, one load balancer `ACTIVE` and `ONLINE`. The Talos side is the same as on local: `talosctl --talosconfig ~/.local/state/orrery/ovh/talosconfig ...` and `kubectl --kubeconfig ~/.local/state/orrery/ovh/kubeconfig ...`. The nodes have no public address. The talosconfig's endpoints are `<floating IP>:50001`, `:50002` and `:50003`, one load balancer listener per node, and its node is the first node's private IP (`10.232.0.11`). To reach another node, name its listener and its private IP: `talosctl --talosconfig ~/.local/state/orrery/ovh/talosconfig -e <floating IP>:50002 -n 10.232.0.12 version`. The floating IP is `api_address` in `~/.local/state/orrery/ovh/endpoints.json` (mode 600; never paste it). If `talosctl` says `x509: certificate is valid for ..., not <address>`: [troubleshooting.md](troubleshooting.md#ovh-x509-certificate-is-valid-for--not-address).
