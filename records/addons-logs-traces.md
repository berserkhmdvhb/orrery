# Logs and traces: the OpenTelemetry Collector, Loki and Tempo, installed by Argo CD

Talos v1.14.7, Kubernetes v1.36.7, Argo CD v3.6.3, Longhorn 1.13.0, kube-prometheus-stack 94.3.0 (Grafana 13.3.2),
opentelemetry-collector chart 0.184.1 (collector 0.166.0), Loki chart 21.6.4 (Loki 3.7.11), Tempo chart 3.2.1 (Tempo 3.1.1).

## Goal

Logs, Kubernetes Events and traces that outlive the cluster objects they describe. In Task 5's real run the namespace delete took the
uninstall Job and its Events with it, and the evidence was lost. Now every node agent ships Pod logs and Talos's own service and kernel logs
to Loki, one collector ships Events, apps can send traces to Tempo, and Grafana links a log line to its trace and back. All of it is installed
by GitOps into the namespace `monitoring` and removed without leftovers.

What is installed, and why (the files):

- `gitops/apps/templates/otel-agent.yaml`, `otel-cluster.yaml`, `loki.yaml`, `tempo.yaml`: one multi-source Application each (chart plus
  `ref: values`), project `platform`, server-side apply, default sync wave 0, so root deletes them before Longhorn (wave -1).
  `projects.yaml` allows the two new chart repositories.
- `gitops/values/otel-agent.yaml`: DaemonSet on all three nodes (control plane toleration). Receivers: `file_log` on `/var/log/pods` (container
  parser), `tcp_log` on `127.0.0.1:54170` (Talos service logs) and `127.0.0.1:54171` (kernel log), OTLP gRPC/HTTP on the node IP
  (`status.hostIP`) 4317/4318. Processors: `k8s_attributes` (Pods, this node only), `resource/node`, `batch`. Exporters: `otlp_http` to
  `http://loki.monitoring.svc:3100/otlp`, `otlp_grpc` to `tempo.monitoring.svc:4317`. `file_storage` keeps the read offsets in the hostPath
  `/var/lib/otel-agent`; `start_at: beginning` takes the logs from before the agent started on the first install.
- `gitops/values/otel-cluster.yaml`: one Deployment replica, `k8s_objects` watching `events.k8s.io` (DELETED dropped), RBAC get/list/watch on Events only.
- `gitops/values/loki.yaml`: monolithic (single binary), filesystem on a 5 Gi `longhorn` volume, schema v13 with TSDB, 48 h retention by the
  compactor, `auth_enabled: false`, no gateway, canary, test pod, caches or rules sidecar, no ClusterRole (`rbac.namespaced`).
  Index labels are Loki's OTLP defaults plus `k8s.node.name`; everything else stays structured metadata.
- `gitops/values/tempo.yaml`: single binary, local storage on a 5 Gi `longhorn` volume, 48 h, OTLP gRPC in.
- `gitops/values/monitoring.yaml`: Loki and Tempo data sources with links both ways (a `trace_id` opens the trace in Tempo; a trace opens
  its logs in Loki), and `ruleSelectorNilUsesHelmValues: false`.
- `gitops/monitors/observability.yaml` (PodMonitors) and `observability-rules.yaml` (`LogPipelineSilent`, `LogExportFailing`).
- `talos/patches/logging.yaml`, both roles: `machine.logging.destinations` `tcp://127.0.0.1:54170/` `json_lines`, and a `KmsgLogConfig`
  `tcp://127.0.0.1:54171/`.
- Tooling: `scripts/check/rules.sh` (`make rules`, part of `make check`: promtool check and unit tests in `tests/rules/`), `scripts/check/render.sh`
  (part of `make gitops-lint`: each collector config validated with the pinned `otelcol-contrib` / `otelcol-k8s` 0.166.0, and every
  StatefulSet with volumes must have `whenDeleted: Delete`), pins for promtool and the two collector binaries in `tools/pins.tsv`.

Versions, each the newest stable release at least 7 days old on 2026-12-07 (repository `index.yaml` `created`, then `helm pull`):
opentelemetry-collector 0.184.1 (2026-11-30), loki 21.6.4 (2026-11-28), tempo 3.2.1 (2026-10-21). Loki and Tempo come from the Grafana
community repository `https://grafana-community.github.io/helm-charts`: `grafana.github.io/helm-charts` now publishes `loki` as Grafana
Enterprise Logs and its `tempo` is deprecated.

Decisions with evidence:

- **The agent uses the contrib image, the events collector the k8s image.** Talos can only send logs over the network (`json_lines` over TCP
  or UDP; no document for service logs, `KmsgLogConfig` takes `tcp://` or `udp://`). The k8s distribution (0.166.0 manifest) has no
  socket log receiver; `tcp_log` is contrib only. Cost: a bigger image and attack surface. Same version for both (0.166.0). A custom OCB
  distribution is tracked in OPEN.
- **TCP, not UDP**: machined redials a closed connection, a datagram to a restarting agent is lost.
- **`hostNetwork: true` with `ClusterFirstWithHostNet`** for the agent: machined sends from the host network namespace and one machine config
  serves every node, so the destination is `127.0.0.1`; only a host-network Pod listens there. Talos v1.14 offers no better local path.
- **The agent runs as root** (read-only root filesystem, all capabilities dropped, no escalation, only `/var/log/pods` read-only plus the
  checkpoint directory). Evidence from a node (`talosctl ... ls -l`):

  ```
  drwxr-xr-x  0 0  /var/log/pods/kube-system_cilium-envoy-kstml_<uid>/cilium-envoy
  -rw-r-----  0 0  26274  0.log
  drwxr-xr-x  0 0  /var/lib/otel-agent
  -rw-------  0 0  262144  receiver_filelog_
  ```

  Pod logs are `0640 root:root`. Non-root is not less risky here: it would need group 0 (which is root's group) to read them, plus an
  init container running as root to chown the checkpoint directory, because a hostPath is created root-owned and ignores `fsGroup`.
  That is more moving parts for no smaller privilege. A live non-root test was not run.

## Commands

All from the repository root, on branch `feat/logs-traces` (Argo CD reads the branch from GitHub, so push first). Nothing here prints a secret.

```
make tools
make check
make gitops-lint
make addons-verify
make up
GITOPS_REVISION=feat/logs-traces make gitops-up
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n argocd get applications
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n monitoring get pods,pvc
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/loki 3100:3100
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/tempo 3200:3200
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/monitoring-kube-prometheus-prometheus 9090:9090
make gitops-down
make down
scripts/status.sh --check
```

(Each port-forward blocks: its own terminal, stop with Ctrl-C.) The queries of the run (LogQL, Tempo search, PromQL, the smoke Jobs) are in
[operate.md](../docs/operations/operate.md#logs-events-and-traces-loki-tempo-and-grafana) and the debugging steps in
[debug.md](../docs/operations/debug.md); problems and fixes in
[troubleshooting.md](../docs/operations/troubleshooting.md#a-prometheusrule-is-not-loaded-logpipelinesilent-is-missing-from-prometheus).

## Expected

- `make gitops-up` ends with ten Applications Synced and Healthy: the six from before plus `otel-agent`, `otel-cluster`, `loki`, `tempo`.
- A LogQL query returns `kube-system` Pod logs from all three nodes, labelled by namespace, Pod and node; the kubelet, etcd and kernel logs
  of Talos arrive from each node (`service_name` `kubelet`, `etcd` on the control plane, `talos-kernel`).
- The Events of a deleted namespace are still in Loki.
- `telemetrygen` (pinned by digest) sends 10 traces; Tempo's search API lists all 10; a log line with their `trace_id` is found by `| trace_id="..."`.
- After deleting the Loki and Tempo Pods, data written before the restart is still queryable.
- `LogPipelineSilent` and `LogExportFailing` are loaded and inactive, with three per-node series behind `LogPipelineSilent`.
- No node over 80 % of its memory; `make gitops-down` leaves no Terminating namespace, PV or Longhorn CRD.

## What happened

### The real run

Branch `feat/logs-traces`, three lab VMs (1 control plane, 2 workers, 5.9 GiB each). Times are local.

```
make up                                                  # 20 s
GITOPS_REVISION=feat/logs-traces make gitops-up          # 23:54 to 00:02, about 8 min
```

First try, no fixes needed to sync: all ten Applications Synced and Healthy. What the run then showed:

- **Logs.** `sum by (k8s_node_name) (count_over_time({k8s_namespace_name="kube-system"}[10m]))` gave about 1700 lines per node on all three. Talos:
  `kubelet` and `talos-kernel` from every node, `etcd` from `orrery-cp1`. Stream labels: `service_name`, `k8s_namespace_name`, `k8s_pod_name`,
  `k8s_container_name`, `k8s_node_name`.
- **Events outlive the namespace.** Namespace `ev-test`, a Pod with the image `registry.invalid/nope:1`, deleted with its namespace: Loki still returned
  `Scheduled`, `Pulling`, `Failed ErrImagePull`, `BackOff`, `Failed ImagePullBackOff` (9 records, again after the restart below). Events carry
  `k8s.namespace.name`, so `{service_name="k8s-events", k8s_namespace_name="ev-test"}` works without a transform.
- **Traces.** A `telemetrygen` Job (image digest `sha256:991d61b8cd49382d912cbd9c58ba9759c6df8e7991ff8b5859ee5cc3cec433dc`, collector 0.166.0)
  sent 10 traces to the node IP; Tempo's search listed 2, then 7, then 10 within 30 s (it is eventually complete), and `/api/traces/<id>` returned
  the spans. A `telemetrygen logs` Job with `--trace-id` produced three Loki lines whose structured metadata has `trace_id`, and
  `{service_name="orrery-smoke"} | trace_id="..."` finds them. The agent's `k8s_attributes` added the Pod name by the connection.
- **Restart.** Deleting `loki-0` and `tempo-0`: 9 Events, 3 logs and 10 traces all still there (volumes, `storage-loki-0` and `storage-tempo-0`).
- **Grafana.** The provisioning log shows `inserting datasource from configuration` for Loki (`uid=loki`) and Tempo (`uid=tempo`), no error.
  The click-through itself needs the Grafana login and is an owner step ([operate.md](../docs/operations/operate.md#the-grafana-click-through-owner-only-it-needs-the-grafana-login)).
- **Targets.** `monitoring/otel-agent` (3, with a `node` label from the PodMonitor), `otel-cluster`, `loki`, `tempo`: all `up`.

### Findings (each is a troubleshooting entry, a test, or both)

1. **The alert rules were never loaded.** Prometheus selects only rules with the Helm release label; `ruleSelectorNilUsesHelmValues: false` fixes it.
   After the fix both rules are `inactive`, health `ok`, and `sum by (node) (rate(otelcol_receiver_accepted_log_records{job="monitoring/otel-agent"}[10m]))`
   returns exactly three series (`orrery-cp1`, `orrery-w1`, `orrery-w2`). Test: a bats test on the value; promtool unit tests cover the rules themselves.
2. **Metric names have no `_total` in collector 0.166** (`otelcol_receiver_accepted_log_records`, `otelcol_exporter_sent_log_records`); written
   from the documentation, the first version of the rules queried series that do not exist. The failure counters appear only after the first failure.
3. **Argo CD's application controller was OOM-killed 5 times in the first 10 minutes** (limit 512Mi, ten Applications syncing at once;
   the kernel log, now in Loki, said `Memory cgroup out of memory: Killed process ... (argocd-applicat) anon-rss:517380kB`). Prometheus' 30 s samples
   had shown only 353 MiB. Fixed: request 450Mi, limit 1Gi; afterwards 0 restarts and no new OOM line.
4. **`make gitops-lint` now validates the collector configs**, and on its first run found `file_storage` needs its directory to exist when
   validating (`create_directory: true`).
5. **Live stop of an agent was replaced by unit tests.** Root's self-heal reverts every clean way to stop one agent, so the alert is checked by
   `promtool test rules` (`tests/rules/observability-rules.test.yaml`: fires when one node's counter is flat for 10 minutes, stays quiet when all
   three flow, fires for a node with no agent series, and `LogExportFailing` fires after 5 minutes of failures) plus the live checks of finding 1.

### Memory

After the fixes (everything Healthy, the rollout done), nodes at 58.5 %, 58.3 % and 57.7 % (`MemTotal - MemAvailable`), none over 80 %.
Max working set over 10 minutes against the values now in the repository (request, limit):

| Container | Max MiB | Request / limit |
|---|---|---|
| otel-agent (3 nodes) | 88, 101, 223 (log file cache) | 280Mi / 512Mi |
| otel-cluster | 94 | 120Mi / 256Mi |
| Loki (includes a restart) | 157 | 200Mi / 448Mi |
| Tempo (includes a restart) | 115 | 145Mi / 320Mi |
| Argo CD controller | 411 | 450Mi / 1Gi |
| Grafana, Prometheus (unchanged) | 333, 530 | 490Mi / 768Mi, 600Mi / 1Gi |

Request = measured maximum plus 25 %, limit about twice that; no CPU limits. These were measured about a minute after the rollout that applied the Argo CD and collector changes, with the first run's numbers for Loki and Tempo
in the window, so the next run should confirm them after a quiet 10 minutes.

### Teardown

`make gitops-down` took 2 min 34 s (00:20:52 to 00:23:26) with watchers on (controller log, `get events -A -w`, `get pv` and namespaces every 2 s):

- 00:20:53 the controller starts deleting `otel-cluster`, `loki`, `tempo`, `otel-agent`, `monitoring` (wave 0); Longhorn (wave -1) waits.
- 00:21:09 to 00:21:32 the three PVCs (Prometheus, Loki, Tempo) go (`Terminating`); the PVs turn `Released`.
- 00:21:28 Longhorn's PreDelete Job `longhorn-uninstall` is created, after every monitoring resource was gone. Two PV objects were still listed
  (`Released`, one `Terminating`) for 6 seconds of that, until 00:21:34, as in Task 6: "volume users gone before the Job" held for the PVCs
  and the workloads, not quite for the PV objects. The uninstall succeeded.
- Then the argocd Application, the AppProjects, Argo CD, the three namespaces and the Longhorn CRDs. Afterwards: no namespace besides the system ones,
  `get pv` empty, 0 Longhorn CRDs. `make down` 8 s, `scripts/status.sh --check` exit 0.

### Checks

```
make check; make gitops-lint; make addons-verify          # all exit 0 (make tools first)
```

## Time taken

`make up` 20 s; `gitops-up` about 8 min (the controller restarts cost minutes at the start); `gitops-down` 2 min 34 s; `make down` 8 s.

## What to remember

- Validate what the cluster would only reject at runtime: collector configs (`validate` with the release binary), rules (promtool, plus unit tests), PVC retention
  (on the render). Each caught or would have caught a real problem here.
- Read metric names from the live Prometheus before writing a rule; do not trust documentation across versions.
- Prometheus loads only rules and monitors with its selector's labels: both `NilUsesHelmValues` switches must be false for GitOps-managed objects.
- Kernel logs in Loki found an OOM kill that the 30-second metrics hid. Working-set metrics miss spikes between scrapes: set limits with headroom.
- Talos logs can only be pushed over the network, so the agent needs host networking and a receiver the k8s collector distribution lacks (contrib).
- The agent as root is the smaller change here, not the larger risk: the logs are `root:root 0640` and the offsets directory is root-owned.
