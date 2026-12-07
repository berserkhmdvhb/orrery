# Debug

Steps for finding what is wrong when the log and trace pipeline does not deliver. Each page of this kind ends in an entry in
[troubleshooting.md](troubleshooting.md) once the cause is known. All commands run from the repository root:

```
cd ~/Documents/projects/k8s/repo/orrery
```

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
