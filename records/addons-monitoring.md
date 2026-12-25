# Monitoring: kube-prometheus-stack, installed by Argo CD

Talos v1.14.7, Kubernetes v1.36.7, kube-prometheus-stack 94.3.0 (Grafana 13.3.2), Argo CD v3.6.3, Longhorn 1.13.0.

## Goal

Metrics and dashboards for the lab cluster: Prometheus, Alertmanager and Grafana, with every control plane component and the
add-ons as targets, installed by GitOps, and removable without leftovers.

What is installed, and why (the files):

- `gitops/apps/templates/monitoring.yaml`: the chart, server-side apply (the CRDs are too large for client-side), namespace `monitoring` labelled
  privileged (node-exporter needs host access). `monitors.yaml`: `gitops/monitors/` (PodMonitors for Cilium, the ServiceMonitor for Longhorn,
  the NetworkPolicy for Prometheus to Longhorn's port 9500); it skips the dry run (the CRDs come with `monitoring`) and retries.
- `gitops/values/monitoring.yaml`, and why:
  - Prometheus: 2 days, 4 GiB cap, 5 Gi Longhorn volume; picks up every monitor (the `NilUsesHelmValues` switches are false);
    `persistentVolumeClaimRetentionPolicy.whenDeleted: Delete` so the PVC goes with the StatefulSet.
  - Controller manager and scheduler: Talos binds them to localhost, so `talos/patches/controlplane.yaml` sets `bind-address 0.0.0.0`; the Services select
    the static Pods by `k8s-app` and scrape over https without verification.
  - etcd: `listen-metrics-urls` on 2381 in the Talos patch, scraped by a static job `kube-etcd` (the chart's Endpoints are excluded by Argo CD).
  - `kubeProxy` off (Cilium replaces it); the operator's admission webhook and TLS off (Argo CD loses the hook Job); Grafana admin password from the
    Secret `grafana-admin`, which External Secrets makes from OpenBao ([openbao.md](../docs/operations/openbao.md#the-labs-own-secrets); until 2026-12-25 `scripts/gitops.sh up` made it from the file); Grafana without persistence.
  - Memory requests and limits on every container, no CPU limits.
- `scripts/gitops.sh`: Grafana password and Secret; `down` reads and checks first, then deletes root, then lists leftover Longhorn PVs (CSI driver
  `driver.longhorn.io`, any class) and stops if there are any.
- `scripts/addons.sh render-apps` and `make gitops-lint`: render every chart-backed Application from its locked archive, check with kubeconform.

## Commands

All from the repository root, on branch `feat/monitoring` (Argo CD reads the branch from GitHub, so push first). Nothing here shows a secret: the Grafana
password file is made by `gitops-up` and never printed.

```
make check
make gitops-lint
make addons-verify
make up
make gitops-up REVISION=feat/monitoring
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n argocd get applications
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n monitoring get pods,pvc
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/monitoring-kube-prometheus-prometheus 9090:9090
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/monitoring-kube-prometheus-alertmanager 9093:9093
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/monitoring-grafana 3000:80
curl -s 127.0.0.1:9090/api/v1/targets
curl -s 127.0.0.1:9093/api/v2/alerts
curl -s 127.0.0.1:3000/api/health
make gitops-down
make down
scripts/status.sh --check
```

(The port-forwards each block: run them in their own terminals, stop them with Ctrl-C.) Memory was read from Prometheus with
`max_over_time(container_memory_working_set_bytes{container!=""}[10m])` per container, and `node_memory_MemTotal_bytes - node_memory_MemAvailable_bytes`
per node. During `gitops-down` the controller log (`kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n argocd logs -f statefulset/argocd-application-controller`), the events
(`kubectl --kubeconfig ~/.local/state/orrery/kubeconfig get events -A -w`) and `kubectl --kubeconfig ~/.local/state/orrery/kubeconfig get pv` every 2 s were recorded. Runbooks:
[operate](../docs/operations/operate.md#monitoring-grafana-prometheus-and-alertmanager), [build](../docs/operations/build.md#monitoring-arrives-through-make-gitops-up),
[teardown](../docs/operations/teardown.md), [troubleshooting](../docs/operations/troubleshooting.md#a-prometheus-target-is-down).

## Expected

- `make gitops-up` ends with `monitoring` and `monitors` Synced and Healthy next to the others.
- Prometheus targets all `up`: kubelet, apiserver, etcd, scheduler, controller manager, kube-state-metrics, node-exporter, Cilium agent and
  operator, Hubble, Longhorn, CoreDNS.
- `Watchdog` fires in Alertmanager; Grafana's `/api/health` answers; no node over 80 % of its memory.
- `make gitops-down` deletes monitoring before Longhorn's uninstall Job starts, and leaves no PV, CRD or Terminating namespace.

## What happened

### The real run

Branch `feat/monitoring`, three lab VMs (1 control plane, 2 workers, 5.9 GiB each).

```
make up                                                  # 21 s
make gitops-up REVISION=feat/monitoring           # about 7.5 min
```

First attempts failed three ways, each now a bats test and a troubleshooting entry: the hook-Job sync loop, the missing operator TLS
setting, and Grafana OOM at 256Mi. A stuck sync did not clear after the fixes, so the second attempt started fresh (`gitops-down`, `make down`,
`make up`). Then: all Applications Synced and Healthy; Grafana `{"database": "ok", "version": "13.3.2"}`; Alertmanager alerts `['Watchdog']`.

Targets (Prometheus API): apiserver 1, coredns 2, kube-controller-manager 1, kube-scheduler 1, kube-state-metrics 1, kubelet 9, node-exporter 3,
cilium-agent 3 + hubble 3, cilium-operator 2, grafana, alertmanager 2, operator, prometheus 2. Two were missing at first and fixed:
`kube-etcd` (Endpoints excluded by Argo CD, now a static job; `up` afterwards) and `longhorn-backend` (Cilium `drop (Policy denied) ... :9500`, Longhorn's
own NetworkPolicy; now `up` with `longhorn-metrics-policy.yaml`).

### Memory

Ten minutes after everything was Healthy (23:20): nodes at 54 %, 50 % and 58 % of 5908 MiB (`MemTotal - MemAvailable`), so none over 80 %. Container
working sets (max over 10 or 30 minutes) against request/limit are in the `fix: memory requests from measured working sets` commit message and in the values:
Longhorn manager 96 MiB (request 192 -> 120), global manager 23 (25 -> 29), CSI sidecars 6 to 40; Grafana 391 (request 128 -> 490, limit 768), its sidecars 78
(64 -> 100), Prometheus 483 (400 -> 600, limit 1024), Argo CD controller 386 (request 256, limit 512: not changed here). These values are applied only after the
push of that commit; the run measured the earlier ones.

### Teardown

`make gitops-down` took 2 min 13 s with watchers on (controller log, events, PVs every 2 s). Times (local):

- 23:21:40 `gitops-down` starts; the flag is patched, root deleted.
- 23:21:41 the controller starts deleting `monitors` and `monitoring` (reverse sync wave: they are wave 0, Longhorn is -1); `monitoring`'s last
  resources go at 23:21:55.
- 23:21:54 Prometheus's PVC is deleted (the PV turns `Released`); the PV object disappears at 23:22:01.
- 23:21:56 Longhorn's PreDelete hook Job `longhorn-uninstall` is created, after every monitoring resource was gone. The PV was still listed for 5 s
  of that (`Released`; Longhorn was deleting the volume), so "PV gone before the Job starts" held for the PVC, not quite for the PV object. The uninstall succeeded.
- Then the argocd Application, the AppProjects, Argo CD, the three namespaces and the Longhorn CRDs: `namespace "argocd" deleted`, `"longhorn-system"`, `"monitoring"`.
- No namespace Terminating, `get pv` empty, 0 longhorn CRDs. `make down` 9 s, `scripts/status.sh --check` exit 0.

Why it needs the order: without it, Longhorn's uninstall ran while Prometheus still held a volume (the Task 5 teardown bug); a leftover Longhorn PV now
stops `down` with a message instead of leaving a stuck namespace.

### Checks

```
make check; make gitops-lint; make addons-verify          # all exit 0
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/monitoring-kube-prometheus-prometheus 9090:9090
curl -s 127.0.0.1:9090/api/v1/targets                      # health per target
```

## Time taken

`make up` 21 s; `gitops-up` about 7.5 min (first attempts failed and are not counted); `gitops-down` 2 min 13 s; `make down` 9 s.

## What to remember

- Render upstream charts with your values before a sync: `make gitops-lint` catches the operator TLS error that cost a sync cycle.
- Argo CD excludes `Endpoints` and `EndpointSlice` by default, so a chart that builds a Service by hand (etcd) gets no address. Scrape it statically.
- A Helm hook Job that deletes itself on success can make Argo CD see it as missing and loop the sync. Turn the hook off, not the sync.
- Longhorn 1.13 ships its own NetworkPolicies: anything that must reach its manager (Prometheus, port 9500) needs its own policy.
- Grafana 13 needs more memory to start than the chart's 256Mi example; measure, then set requests from the working set plus 25 %.
- Delete volume users before the storage system: Longhorn is sync wave -1, and a leftover Longhorn PV stops `down` with a message.
