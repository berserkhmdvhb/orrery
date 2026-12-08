# Debug

How to gather evidence before changing anything, then how to find a node's missing logs or traces. **Every debugging session ends in
an entry in [troubleshooting.md](troubleshooting.md)** (symptom, check, cause, fix) once the cause is known. The order of the whole
runbook set is in [end-to-end.md](end-to-end.md#9-when-something-fails). All commands run from the repository root:

```
cd ~/Documents/projects/k8s/repo/orrery
```

## Gather evidence first

Before you delete, restart or re-sync anything, capture what the cluster says now. A deleted namespace or a restarted Pod takes
its evidence with it.

### Argo CD: controller logs, conditions and finalizers

```
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n argocd logs argocd-application-controller-0 --tail=200
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n argocd get application <name> -o jsonpath='{.status.conditions}{"\n"}{.status.operationState.message}{"\n"}{.metadata.finalizers}{"\n"}'
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n argocd get application <name> -o yaml
```

Read `status.conditions` (the error text), `status.operationState.message`, `status.sync.revision` (the commit it is on) and the
finalizers: a `resources-finalizer` or `pre-delete-finalizer` explains an Application that will not go away.

### Events, including those of a deleted namespace

```
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig get events -A --sort-by=.lastTimestamp
```

The cluster keeps Events for about an hour and drops those of a deleted namespace. Loki keeps them for 48 hours; port-forward
`svc/loki 3100:3100` and run the query of [operate.md](operate.md#find-the-logs-and-events-of-a-deleted-namespace)
(`{service_name="k8s-events", k8s_namespace_name="<ns>"}`).

### Talos: logs and dmesg

```
talosctl --talosconfig ~/.local/state/orrery/talosconfig -n 10.231.0.21 -e 10.231.0.21 dmesg | tail -50
talosctl --talosconfig ~/.local/state/orrery/talosconfig -n 10.231.0.21 -e 10.231.0.21 logs kubelet | tail -50
talosctl --talosconfig ~/.local/state/orrery/talosconfig -n 10.231.0.21 -e 10.231.0.21 service
```

(the node IPs are `.11`, `.12` and `.13` for `orrery-cp1`, `orrery-cp2` and `orrery-cp3`). The same lines are in Loki as
`{service_name="talos-kernel"}` and `{service_name="kubelet"}` while the log pipeline works.

### The timed watchers

For anything that takes minutes (a sync, a teardown), start these in separate terminals first, and keep their output: it gives
the timeline that the end state cannot.

```
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n argocd logs -f argocd-application-controller-0 | while IFS= read -r l; do printf '%s %s\n' "$(date +%T)" "${l}"; done
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig get events -A -w | while IFS= read -r l; do printf '%s %s\n' "$(date +%T)" "${l}"; done
while true; do printf '%s ' "$(date +%T)"; kubectl --kubeconfig ~/.local/state/orrery/kubeconfig get pv,ns --no-headers 2>&1 | tr '\n' ';'; echo; sleep 2; done
```

Stop them with Ctrl-C. Quote the timestamps in the troubleshooting entry.

### A sync keeps retrying an old revision

**Symptom.** After a fix is merged, an Application keeps retrying the operation of the old commit (`status.operationState.syncResult.revision`
is not the new one), or `OutOfSync` stays although Git is right.

**Check.** Compare the commit Argo CD is on with Git, and look at the running operation:

```
git rev-parse origin/main
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n argocd get application <name> -o jsonpath='{.status.sync.revision}{"\n"}{.operation}{"\n"}'
```

**Fix.** Terminate the stuck operation, then make Argo CD read Git again:

```
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n argocd patch application <name> --type=merge -p '{"operation":null}'
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n argocd annotate application <name> argocd.argoproj.io/refresh=hard --overwrite
```

*Expected:* within a minute the Application is on the new revision and `Synced`. In Task 6's run this was worked around with a fresh
start; the same two commands are in
[the `admission-create` entry](troubleshooting.md#the-monitoring-sync-loops-on-the-admission-create-hook-job). If it still waits,
`make gitops-down`, `make down` and a new build is the last resort, and the teardown works with a half-synced Application.

## A node's logs are missing

The alert `LogPipelineSilent` fires for a node when its `otel-agent` accepted no log records for 10 minutes (or reports no metrics).
Work from the node outwards.

1. Is there an agent Pod on that node, and is it Ready?

   ```
   kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n monitoring get pods -l app.kubernetes.io/instance=otel-agent -o wide
   ```

   *Expected:* three Pods `1/1 Running`, one per node. A node without a Pod: the DaemonSet needs the control plane toleration
   (`tolerations` in `gitops/values/otel-agent.yaml`) and the node must be Ready.
2. What does the agent say?

   ```
   kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n monitoring logs ds/otel-agent-agent --tail=50
   ```

   *Expected:* no `error`. Typical lines: `connection refused` to `loki.monitoring.svc:3100` (Loki is down: step 5), `permission denied`
   on `/var/log/pods` (the agent must run as root, see the record), `unknown type` (a wrong component name: `make gitops-lint` catches it).
3. Is the agent receiving, and exporting?

   ```
   kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/monitoring-kube-prometheus-prometheus 9090:9090
   curl -sG 127.0.0.1:9090/api/v1/query --data-urlencode 'query=sum by (node) (rate(otelcol_receiver_accepted_log_records{job="monitoring/otel-agent"}[5m]))'
   curl -sG 127.0.0.1:9090/api/v1/query --data-urlencode 'query=sum by (node) (rate(otelcol_exporter_send_failed_log_records[5m]))'
   ```

   *Expected:* three nodes above 0 in the first, nothing (or 0) in the second. An empty first result: the agent is not scraped; check the target
   `monitoring/otel-agent` on http://127.0.0.1:9090/targets (the node IP and port 8888).
4. Do Talos's own logs reach the agent? The agent listens on `127.0.0.1:54170` (service logs) and `127.0.0.1:54171` (kernel). Check what
   the node sends:

   ```
   talosctl --talosconfig ~/.local/state/orrery/talosconfig -n 10.231.0.21 -e 10.231.0.21 get machineconfig -o yaml | grep -A4 -E 'logging:|KmsgLogConfig'
   talosctl --talosconfig ~/.local/state/orrery/talosconfig -n 10.231.0.21 -e 10.231.0.21 get kmsglogconfig
   ```

   *Expected:* the destination `tcp://127.0.0.1:54170/` (`json_lines`) and a `KmsgLogConfig` with `tcp://127.0.0.1:54171/`. Missing: re-apply the
   Talos root (`make cluster-up`; the patch is `talos/patches/logging.yaml`).
5. Does Loki have the node?

   ```
   kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/loki 3100:3100
   curl -s 127.0.0.1:3100/ready
   curl -s 127.0.0.1:3100/loki/api/v1/label/k8s_node_name/values
   ```

   *Expected:* `ready` and all three node names. Loki not ready: `kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n monitoring describe pod loki-0` (its volume:
   [a Longhorn volume is degraded](troubleshooting.md#a-longhorn-volume-is-degraded)).
6. Are the offsets blocking a re-read? The agent keeps its read position per file in `/var/lib/otel-agent` on the node. To read a file again
   from its start, delete that directory's content on that node and restart the agent (only when you know the lines were lost, since it
   re-sends everything still on the node):

   ```
   talosctl --talosconfig ~/.local/state/orrery/talosconfig -n 10.231.0.21 -e 10.231.0.21 ls -l /var/lib/otel-agent
   ```

## Traces do not arrive

1. Is the sender pointed at the node IP? Inside the cluster the target is `status.hostIP` port 4317 (gRPC) or 4318 (HTTP), not a Service name.
   From a Pod:

   ```
   kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n default run nettest --rm -it --restart=Never --image=busybox:1.37 -- nc -zv 10.231.0.21 4317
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
   kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/tempo 3200:3200
   curl -s 127.0.0.1:3200/ready
   curl -sG 127.0.0.1:3200/api/search --data-urlencode 'q={ resource.service.name = "orrery-smoke" }'
   ```

   *Expected:* `ready`, and the traces within about a minute of sending (a search right after sending can show only some of them).
4. Is the trace older than 48 hours? Tempo keeps 48 hours (`tempo.retention`).
