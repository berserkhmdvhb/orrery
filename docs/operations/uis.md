# The lab's web UIs

One command reaches them all, on 127.0.0.1 only (no Ingress, no LoadBalancer, no browser opened by the script):

```
cd ~/Documents/projects/k8s/repo/orrery
make ui-list                          # the table below, with what holds each port now; starts nothing
make ui-open                          # the six default UIs; stays in the foreground, Ctrl-C stops what it started
make ui-open UI="grafana prometheus"     # only those
make ui-open UI=loki                  # the APIs (loki, tempo) only by name
ORRERY_ENV=ovh make ui-open           # the same, through the ovh kubeconfig
```

*Expected:* one `✓` line per UI with its URL, what it is for and how to sign in; then it waits. Open the URLs in your browser. A port that
already holds a port-forward of the same Service is reused (`✓ <name> already open`) and left running at Ctrl-C. A forward that stops
(a Pod restarted) is restarted after 1 s, 2 s, then 5 s; the 4th stop within 60 s is a `✗` for that UI, and the others go on. When something
does not work: [troubleshooting.md](troubleshooting.md#a-ui-port-is-in-use-or-a-port-forward-keeps-restarting-or-a-ui-never-answers).

## The table

| Name | Namespace / Service | Local → remote | Default | What it is for | Sign in |
|---|---|---|---|---|---|
| grafana | `monitoring` / `monitoring-grafana` | http 3000 → 80 | yes | logs, traces, dashboards | `admin`; password in `~/.config/orrery/grafana-admin-password` (a [copy of OpenBao's](openbao.md#the-labs-own-secrets)) |
| prometheus | `monitoring` / `monitoring-kube-prometheus-prometheus` | http 9090 → 9090 | yes | metrics and targets | none |
| alertmanager | `monitoring` / `monitoring-kube-prometheus-alertmanager` | http 9093 → 9093 | yes | alerts | none |
| argocd | `argocd` / `argocd-server` | https 8080 → 443 (self-signed) | yes | apps, sync and health | `admin`; the Secret `argocd-initial-admin-secret` |
| hubble | `kube-system` / `hubble-ui` | http 12000 → 80 | yes | network flows | none |
| longhorn | `longhorn-system` / `longhorn-frontend` | http 8081 → 80 | yes | volumes, replicas, backups | none |
| loki | `monitoring` / `loki` | http 3100 → 3100 | no (API) | log API | none |
| tempo | `monitoring` / `tempo` | http 3200 → 3200 | no (API) | trace API | none |

A forward counts as the same one only when its command line names the same kubeconfig path, namespace, Service and ports; the kubeconfig is compared as the text of its path, so a forward started with a symlinked or relative path to the same file is reported as in use (the safe side): stop it and run `make ui-open` again.

Each `✗` line is the signal that a UI did not open: after a later Ctrl-C the exit status is 130 whatever happened before.

The script never prints a password: it names the file or the Secret. Read them in your own terminal (owner only), with the commands in
[operate.md](operate.md#argo-cd-the-ui-and-the-applications) and [operate.md](operate.md#monitoring-grafana-prometheus-and-alertmanager).
The manual form of each forward stays in those sections.

## Grafana: <http://127.0.0.1:3000>

Sign in as `admin`. Start with **Explore** (compass icon):

- **Logs.** Data source **Loki**. In *Builder* mode pick the label filter `k8s_namespace_name` and a namespace; in *Code* mode type
  `{k8s_namespace_name="monitoring"}`. To browse without writing a query, use **Go queryless** (or **Drilldown → Logs**).
- **Traces.** Data source **Tempo**, query type *Search*. A log line with a `trace_id` has a **Trace in Tempo** button; the click-through
  is in [operate.md](operate.md#the-grafana-click-through-owner-only-it-needs-the-grafana-login).
- **Dashboards.** The default dashboards of kube-prometheus-stack (this repository sets none of its own), such as *Kubernetes / Compute
  Resources / Namespace (Pods)* and *Cluster*, *Node Exporter / Nodes*, *CoreDNS*, etcd and the API server. Nothing you edit is saved across a
  Grafana Pod restart. To add a dashboard or a data source, ship it as a ConfigMap labelled `grafana_dashboard: "1"` or
  `grafana_datasource: "1"`: only ConfigMaps are picked up (the sidecars have `resource: configmap`, and Grafana's ClusterRole
  `monitoring-grafana-clusterrole` cannot read Secrets), so one delivered as a Secret is ignored.

## Prometheus: <http://127.0.0.1:9090>

- **Status → Targets:** every target `UP` (a down one: [troubleshooting.md](troubleshooting.md#a-prometheus-target-is-down)).
- **Graph:** `{__name__=~"otelcol_.+"}` lists the OpenTelemetry Collector's own metrics, the health of the log pipeline.

## Alertmanager: <http://127.0.0.1:9093>

`Watchdog` always fires: it is there to prove the alert path works, so its absence is the problem. `critical` and `warning` alerts
are also sent to Telegram ([alerts.md](alerts.md)); `Watchdog`, `InfoInhibitor` and `info` go to the `null` receiver.

## Argo CD: <https://127.0.0.1:8080>

The certificate is self-signed (accept it). Sign in as `admin`; the password is in the Secret `argocd-initial-admin-secret`
(the command is in [operate.md](operate.md#argo-cd-the-ui-and-the-applications)). Each Application shows **Sync** (`Synced` or
`OutOfSync`: Git against the cluster) and **Health** (`Healthy`, `Progressing`, `Degraded`). Open an `OutOfSync` Application and click
**App Diff**: red lines are what the cluster has and Git does not, green the other way round. After a push, give it about a minute.

## Hubble: <http://127.0.0.1:12000>

Pick a namespace at the top, then read the boxes (workloads) and arrows (flows); click a box to filter on it. Good first looks:

- `monitoring`: the `otel-agent` Pods sending to Loki and Tempo, Prometheus scraping, Grafana querying.
- `argocd`: `argocd-repo-server` reaching GitHub (shown as `world`).
- `kube-system`: everything asking CoreDNS.

The table below the map has a **verdict** column: `forwarded` is normal; a red `dropped` is a network policy or a broken path.

## Longhorn: <http://127.0.0.1:8081>

**Volume** lists each volume (`healthy`, `attached` or `detached`) and its replicas: two on different nodes, or one for a `longhorn-single` volume (the database and OpenBao). **Node** shows the three disks and
whether scheduling is on. **Backup** lists backups when a target is set. A volume that stays `degraded`:
[troubleshooting.md](troubleshooting.md#a-longhorn-volume-is-degraded).

## Loki and Tempo: APIs with no page

`make ui-open UI=loki` or `UI=tempo` opens the API port. Use Grafana to read them, or `curl` as in
[operate.md](operate.md#logs-events-and-traces-loki-tempo-and-grafana).

## The logs' collector has no UI

Logs are collected by the OpenTelemetry Collector (the `otel-agent` Pods), not Vector. It has no page: its health shows as metrics in
Prometheus (`{__name__=~"otelcol_.+"}`) and as the `LogPipelineSilent` alert.
