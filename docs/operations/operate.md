# Operate day to day

The whole path in order, with these steps in their place: [end-to-end.md](end-to-end.md).

```
cd ~/Documents/projects/k8s/repo/orrery
```

## Stop the nodes

```
make stop
```

It stops the workers first (a nodes file with workers), then the control planes: with three control planes the one group is every node. For each group it asks every running node to shut down
through libvirt (the guest-agent path), in parallel, and waits up to `ORRERY_STOP_TIMEOUT_SECONDS` seconds (default
120, per group). Any node still running after that is a forced power-off, and that asks first: it names the machines and says a forced
power-off loses what the guests have not synced (etcd and Longhorn writes); type `yes`. With no terminal and no `ORRERY_YES=1` it refuses
with exit 2 before any `destroy`, and the VMs stay as they are. A graceful stop never asks.

*Expected:* `▶ .../scripts/virt.sh shutdown orrery-cp1`, `Domain 'orrery-cp1' is being shutdown`, `stop.sh: ✓ orrery-cp1 is off`, and so on, ending
`✓ every node is off (63s)` (27 to 63 s for the whole cluster), with no `did not shut down` warning.
Nodes already off print `stop.sh: ✓ orrery-cp1 is already off`. Exit 1 if a node is still running.

The facts behind it, measured on Talos v1.14.7:

- Talos shuts down gracefully on a libvirt `shutdown`, on `--mode=acpi` and on `talosctl shutdown`, in about 10 s
  for one node, **but only if the domain has ACPI**. Without it the guest finishes its shutdown sequence
  (`sync done`) and cannot power itself off, so the domain stays `running` for ever. `machines/main.tf` sets
  `features = { acpi = true }` for this. See [troubleshooting](troubleshooting.md).
- With workers in the nodes file (the lab had two until step 6): stopped all at once, the workers cannot drain against a control plane that is going down, and the stop took
  about 62 s; hence the order.
- A node in Talos maintenance mode (no config yet, no guest agent) also shuts down gracefully once the domain
  has ACPI: all three stopped in 4 s, through the ACPI power button. No forced power-off was needed.

For a faster forced stop: `ORRERY_YES=1 ORRERY_STOP_TIMEOUT_SECONDS=10 make stop`. After `make start`, `talosctl health` passed within
about a minute, and all three nodes were `Ready`.

## Start the nodes

```
make start
```

It starts only the nodes that are not running, and runs the pre-flight only if one needs starting.

*Expected:* `start.sh: ✓ <node> is already running` for running nodes. Otherwise the pre-flight prints its three `✓` lines (`✓ 3 checks passed`) and
each node that is off starts (`▶ .../scripts/virt.sh start orrery-cp1`, `Domain 'orrery-cp1' started`), ending `✓ started 3 node(s) (2s)`. If everything runs already, it ends
`✓ every node is running` with no pre-flight. Allow about 10 s before
`talosctl` answers.

After the nodes start it waits, with one progress line (`waiting up to 15 min for the API server, the nodes and every Pod to be Ready`), until the API server
answers, every node is `Ready` and every Pod is Running and Ready (or Succeeded). Then `✓ the nodes are Ready and every Pod is Running and Ready, or Succeeded (N)`.
The add-ons need about 8 to 10 minutes after a start (their Longhorn volumes attach first). If 15 minutes pass first it prints
`⚠ the lab runs, but the add-ons are late: after 15 min pods not Ready: <namespace>/<name> ...` and still exits 0: `make status` shows them
([troubleshooting](troubleshooting.md#make-start-ends-with-the-lab-runs-but-the-add-ons-are-late)). With no kubeconfig yet it does not wait.

## talosctl and kubectl

Needs a cluster from [build.md section 5](build.md#5-from-code-the-talos-cluster). Always pass the two files,
never `~/.talos/config` or `~/.kube/config`:

```
cd ~/Documents/projects/k8s/repo/orrery
.tools/bin/talosctl --talosconfig "${HOME}/.local/state/orrery/local/talosconfig" health
.tools/bin/talosctl --talosconfig "${HOME}/.local/state/orrery/local/talosconfig" -n 10.231.0.13 -e 10.231.0.11 service
.tools/bin/kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" get nodes -o wide
```

*Expected:* `health` ends with `waiting for all k8s nodes to report schedulable: OK`; the `service` call lists
the services of `orrery-cp3` through the endpoint `orrery-cp1`; `get nodes` shows three `Ready` nodes. The talosconfig
has the three node IPs as endpoints (never the VIP `10.231.0.39`: `talosctl` must work when etcd or the API server do not) and node `10.231.0.11` set, so `-n` and `-e` are only needed for other nodes. Never `cat`
either file: they are credentials. After `make stop` and `make start`, give the nodes about a minute before `health`.

## Cilium: status, Hubble, flows

Needs a built cluster (the network comes with `make up`). The `cilium` CLI is in `.tools/bin`.

```
cd ~/Documents/projects/k8s/repo/orrery
export KUBECONFIG="${HOME}/.local/state/orrery/local/kubeconfig"
.tools/bin/cilium status --namespace kube-system --wait
.tools/bin/kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status --verbose | grep -E 'KubeProxyReplacement:|Routing|Device Mode|Masquerading|BandwidthManager|Clock|Encryption'
```

*Expected:* `Cilium`, `Operator`, `Envoy DaemonSet` and `Hubble Relay` `OK`; `KubeProxyReplacement: True`,
`Routing: Network: Native   Host: BPF`, `Device Mode: netkit`, `Masquerading: BPF`, `BandwidthManager: EDT with BPF [BBR]`,
`Clock Source for BPF: jiffies`, `Encryption: Wireguard`. Full `cilium status` takes about 90 s after the nodes
are `Ready` while Hubble starts. `export KUBECONFIG` lasts only for that shell; the file is never `~/.kube/config`.

Watch the flows of one Pod (the agent image carries the `hubble` CLI, so nothing to install):

```
cd ~/Documents/projects/k8s/repo/orrery
export KUBECONFIG="${HOME}/.local/state/orrery/local/kubeconfig"
.tools/bin/kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --last 20
.tools/bin/kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --from-pod default/client --to-pod default/web --last 6
```

*Expected:* lines such as `default/client:40836 (ID:15357) -> default/web:8080 (ID:21100) to-network FORWARDED (TCP Flags: ACK, PSH)`.
`to-network` means the packet left the node (through WireGuard); `ds/cilium` is the agent of one node, so it
shows that node's view.

The Hubble UI, on 127.0.0.1 only. The command keeps running; stop it with Ctrl-C:

```
cd ~/Documents/projects/k8s/repo/orrery
.tools/bin/kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" -n kube-system port-forward svc/hubble-ui 12000:80
```

*Expected:* `Forwarding from 127.0.0.1:12000 -> 8081`; open `http://127.0.0.1:12000` and pick a namespace.

The full connectivity test deploys test Pods in `cilium-test-*` namespaces and takes about 15 minutes. Talos enforces
the `baseline` Pod Security level, so the label is needed (see [troubleshooting](troubleshooting.md#cilium-connectivity-test-hangs-at-waiting-for-deployment-cilium-test-1client-to-become-ready)):

```
cd ~/Documents/projects/k8s/repo/orrery
export KUBECONFIG="${HOME}/.local/state/orrery/local/kubeconfig"
.tools/bin/cilium connectivity test --namespace kube-system --namespace-labels pod-security.kubernetes.io/enforce=privileged
```

*Expected:* see [the record](../../records/addons-cilium.md#the-connectivity-test) for the tests that are
skipped on this cluster, and why.

## The data volume

Check on every node that the Longhorn disk is formatted and mounted (the volume is `u-longhorn`; its mount is
`/var/mnt/longhorn`):

```
cd ~/Documents/projects/k8s/repo/orrery
for ip in 10.231.0.11 10.231.0.12 10.231.0.13; do
  .tools/bin/talosctl --talosconfig "${HOME}/.local/state/orrery/local/talosconfig" -n "$ip" get volumestatus u-longhorn
done
scripts/virt.sh vol-list --pool=orrery-pool | grep -e '-data'
.tools/bin/talosctl --talosconfig "${HOME}/.local/state/orrery/local/talosconfig" -n 10.231.0.12 get mountstatus u-longhorn
.tools/bin/talosctl --talosconfig "${HOME}/.local/state/orrery/local/talosconfig" -n 10.231.0.11 list -l /var/mnt/longhorn
```

*Expected:* three lines with `PHASE` `ready` and the three `orrery-<node>-data` volumes. `make stop` and
`make start` keep the volumes attached: the data on them survives (see [the record](../../records/data-disk.md)).

## Argo CD: the UI and the Applications

```
make gitops-status
kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" -n argocd port-forward --address 127.0.0.1 svc/argocd-server 8080:443
```

Open <https://127.0.0.1:8080> (the certificate is self-signed). The UI is reached only this way: no Ingress, no
LoadBalancer. The user is `admin`.

(owner only, never an agent) The initial admin password, printed to your terminal:

```
kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
```

Argo CD changes itself: edit `gitops/values/argocd.yaml`, push, and the `argocd` Application applies it. It polls Git every 60 s
(`configs.cm."timeout.reconciliation"`; the chart's default is 120 s plus 60 s jitter, so the very first pickup of that
setting can take about 4 minutes). A change to these values restarts Argo CD's own controller, server and repo-server, so
the `argocd` Application shows `OutOfSync` for about 30 seconds and a new `argocd-redis-secret-init` Job runs; it
returns to `Synced` / `Healthy` by itself. Check: `kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" -n argocd get cm argocd-cm -o jsonpath='{.data.timeout\.reconciliation}'`. If
`make gitops-up` is run again it applies the same render and is safe to repeat.

## Longhorn: the UI and volume health

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n longhorn-system port-forward --address 127.0.0.1 svc/longhorn-frontend 8081:80
```

Open <http://127.0.0.1:8081>. The UI is reached only this way: no Ingress, no LoadBalancer. In another terminal, the
same facts without a browser:

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n longhorn-system get volumes.longhorn.io,replicas.longhorn.io,nodes.longhorn.io
```

*Expected:* every volume `healthy` (`attached` while a Pod uses it, `detached` otherwise), two replicas per volume on
different nodes (one for a `longhorn-single` volume: the database and OpenBao), and the three nodes `Ready` with scheduling `true`. After `make stop` and `make start`, volumes pass
through `unknown` or `degraded` for a short while and return to `healthy`. If one stays, see
[troubleshooting](troubleshooting.md#a-longhorn-volume-is-degraded).

## Open the UIs: `make ui-open`

```
make ui-open
```

opens Grafana, Prometheus, Alertmanager, Argo CD, Hubble and Longhorn in one command (`make ui-list` shows the table, `UI="grafana prometheus"`
picks some). What each one is for and what to look at first: [uis.md](uis.md). The per-UI port-forward commands in the sections here stay as the
manual way.

Right after `make start` a UI's Pod may still be Pending. `make ui-open` then prints `⏳ <ui>: the pod is still starting; waiting up to 10 min`, waits for the Pod to be
Ready (`kubectl wait`, bounded), and forwards. A Pod that is still not Ready after 10 minutes is a `✗` naming it and the `kubectl describe` that shows why. That wait is not
counted as a restart: the 3 restarts in 60 s limit starts only once the Pod has been Ready.

## Monitoring: Grafana, Prometheus and Alertmanager

Each UI is reached only by port-forward on 127.0.0.1: no Ingress, no LoadBalancer. Run one command per terminal (each blocks
until you press Ctrl-C). The Services are named after the Helm release, `monitoring`:

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/monitoring-grafana 3000:80
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/monitoring-kube-prometheus-prometheus 9090:9090
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/monitoring-kube-prometheus-alertmanager 9093:9093
```

Open <http://127.0.0.1:3000> (Grafana, user `admin`), <http://127.0.0.1:9090/targets> (every target should be `UP`: the kubelets,
the API server, etcd, the scheduler, the controller manager, kube-state-metrics, node-exporter, CoreDNS, Cilium, Hubble,
Longhorn) and <http://127.0.0.1:9093> (the `Watchdog` alert is always firing: it proves the alert path works; `critical` and `warning` alerts
go to Telegram when the bot is set up, the rest to the `null` receiver: [alerts](alerts.md)).

(owner only, never an agent) The Grafana admin password, printed to your terminal from the file `make gitops-up` made:

```
cat ~/.config/orrery/grafana-admin-password; echo
```

Nothing in Grafana is saved across a Pod restart (no persistence); Prometheus data is on a Longhorn volume and keeps 2 days.

## Logs, Events and traces: Loki, Tempo and Grafana

Everything is in the namespace `monitoring`. The node agents (`otel-agent`, one per node) send Pod logs, Talos service and kernel
logs, and OTLP from apps to Loki; the `otel-cluster` Deployment (one replica) sends Kubernetes Events to Loki; traces go to Tempo.
Loki and Tempo keep 48 hours on a 5 Gi Longhorn volume each. The UI is Grafana's Explore; for the API checks below, port-forward
(one command per terminal, each blocks until Ctrl-C):

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/loki 3100:3100
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/tempo 3200:3200
```

### LogQL examples (Grafana Explore, data source Loki, or `curl` against 127.0.0.1:3100)

The stream labels are `service_name`, `k8s_namespace_name`, `k8s_pod_name`, `k8s_container_name` and `k8s_node_name`. Dots become underscores.

| What | Query |
|---|---|
| Logs of a namespace | `{k8s_namespace_name="kube-system"}` |
| One Pod's logs, errors only | `{k8s_pod_name=~"coredns-.*"} \|= "error"` |
| Lines per node of a namespace | `sum by (k8s_node_name) (count_over_time({k8s_namespace_name="kube-system"}[10m]))` |
| Talos kubelet or etcd logs | `{service_name="kubelet"}` or `{service_name="etcd", k8s_node_name="orrery-cp1"}` |
| Kernel log (OOM kills) | `{service_name="talos-kernel"} \|= "out of memory"` |
| Kubernetes Events | `{service_name="k8s-events"}` |
| Events of one namespace, readable | `{service_name="k8s-events", k8s_namespace_name="ev-test"} \| json \| line_format "{{.object_reason}} {{.object_note}}"` |
| Lines carrying a trace | `{service_name="orrery-smoke"} \| trace_id="<32 hex characters>"` |

From a terminal (`--data-urlencode` so the braces and quotes survive):

```
curl -sG 127.0.0.1:3100/loki/api/v1/query --data-urlencode 'query=sum by (k8s_node_name) (count_over_time({k8s_namespace_name="kube-system"}[10m]))'
curl -s 127.0.0.1:3100/loki/api/v1/labels
curl -s 127.0.0.1:3100/loki/api/v1/label/k8s_node_name/values
```

*Expected:* the three nodes `orrery-cp1`, `orrery-cp2`, `orrery-cp3` with counts above 0; the labels list shows the five above (and `__stream_shard__`).

### Find the logs and Events of a deleted namespace

Events and logs live in Loki, not in the cluster objects, so they outlive the namespace (the evidence Task 5's namespace delete lost).
Try it:

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig create namespace ev-test
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n ev-test run bad --image=registry.invalid/nope:1 --restart=Never
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n ev-test get events
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig delete namespace ev-test
curl -sG 127.0.0.1:3100/loki/api/v1/query_range --data-urlencode 'query={service_name="k8s-events", k8s_namespace_name="ev-test"} | json | line_format "{{.object_reason}} {{.object_note}}"'
```

*Expected:* after the delete the Events are gone from `kubectl get events`, but the query returns `Scheduled`, `Pulling`, `Failed ... ErrImagePull`,
`BackOff` and `Failed ... ImagePullBackOff`. (The `Warning: would violate PodSecurity` line of `run` is harmless.) In Grafana: Explore, Loki,
the first query of this section with the namespace you want; set the time range wide enough (default 1 hour).

### Follow a trace

Apps send OTLP to the node IP (the downward API `status.hostIP`), port 4317 (gRPC) or 4318 (HTTP). To try it, a smoke Job with the
`telemetrygen` image (pinned by digest, the same collector version as the agents):

```
cat <<'EOF' | kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig apply -f -
apiVersion: batch/v1
kind: Job
metadata:
  name: telemetrygen-traces
  namespace: default
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 600
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: telemetrygen
          image: ghcr.io/open-telemetry/opentelemetry-collector-contrib/telemetrygen@sha256:991d61b8cd49382d912cbd9c58ba9759c6df8e7991ff8b5859ee5cc3cec433dc
          args: [traces, --otlp-endpoint=$(HOST_IP):4317, --otlp-insecure, --traces=10, --service=orrery-smoke]
          env:
            - name: HOST_IP
              valueFrom:
                fieldRef:
                  fieldPath: status.hostIP
EOF
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n default wait --for=condition=complete job/telemetrygen-traces --timeout=120s
curl -sG 127.0.0.1:3200/api/search --data-urlencode 'q={ resource.service.name = "orrery-smoke" }'
curl -s 127.0.0.1:3200/api/traces/<traceID from the search>
```

*Expected:* the Job completes; the search lists 10 traces (give Tempo up to a minute); the trace fetch returns JSON with its spans.
(`<traceID ...>` is the only thing you fill in.) The OTLP ports are open on the node IP, so anything on the lab network can send to
them: acceptable in this lab, not on a shared network.

### The Grafana click-through (owner only: it needs the Grafana login)

Port-forward Grafana as in the section above and sign in as `admin` with the password from the file. Then:

1. Log line to trace. Explore (compass icon), data source **Loki**, query `{service_name="orrery-smoke"} | trace_id!=""`, time range
   "Last 1 hour". Expand a log line: the field `trace_id` (structured metadata) has a **Trace in Tempo** button. Click it: Tempo opens the
   trace with its spans. This needs a log with a `trace_id`; send one with the same Job form, args
   `[logs, --otlp-endpoint=$(HOST_IP):4317, --otlp-insecure, --otlp-http=false, --logs=3, --service=orrery-smoke, --trace-id=<a traceID from the search>, --span-id=0123456789abcdef]`.
2. Trace to logs. Explore, data source **Tempo**, query type *Search*, service name `orrery-smoke`, run it, open a trace and click the
   **Logs** button next to a span: Explore opens in Loki with `{service_name="orrery-smoke"} | trace_id="<the trace id>"`.

*Expected:* both clicks land on the other signal. If the button is missing, see
[troubleshooting.md](troubleshooting.md#grafana-has-no-trace-in-tempo-button-or-the-logs-link-finds-nothing).

## The lab CA and the Gateway: HTTPS on `*.orrery.test`

`gitops-up` installs cert-manager, a lab CA (a self-signed ECDSA CA, 10 years, in the Secret `cert-manager/orrery-ca`, for OpenBao's
own certificate), and the Gateway `gateway-system/orrery-gateway` on `10.231.0.210`: HTTPS on 443 for `*.orrery.test` (a certificate
from OpenBao's CA, [openbao.md](openbao.md#the-certificate-authority), 90 days, renewed 30 days before expiry) and HTTP on 80, which only redirects to https (301). Only the namespaces `app` and `gateway-system` may
attach routes. The address is announced by the `orrery-l2` policy on the nodes' one NIC, which is on `orrery-net`'s bridge: nothing
outside this computer sees it.

A client needs the root of OpenBao's CA. The export writes it to a file, with the lab CA beside it as long as that one still signs a
certificate in use. The lab CA lives only in the cluster, so every install makes a new one: export after each `gitops-up` (it does so
itself at its end). The browser: [openbao.md](openbao.md#export-and-import-in-the-browser).

```
make ca-export
```

*Expected:* `✓ wrote 1 CA certificate (orrery OpenBao root CA (local)) to ~/.local/state/orrery/local/orrery-ca.crt` (mode 644,
certificates only, never a key). Then curl through the Gateway. `--resolve` stands in for DNS (`*.orrery.test` has no DNS record):

```
curl --cacert ~/.local/state/orrery/local/orrery-ca.crt --resolve x.orrery.test:443:10.231.0.210 -sS -o /dev/null -w '%{http_code}\n' https://x.orrery.test/
curl -sS -o /dev/null -w '%{http_code} %{redirect_url}\n' --resolve x.orrery.test:80:10.231.0.210 http://x.orrery.test/
```

*Expected:* `404` (the Gateway answers over TLS that verifies, and no route matches) and `301 https://x.orrery.test:443/`.

Look at the Gateway and the certificates:

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n gateway-system get gateway,svc,certificate
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get certificate -A
```

*Expected:* the Gateway is `PROGRAMMED True` with address `10.231.0.210`; the Service `cilium-gateway-orrery-gateway` is a LoadBalancer with
that external IP; the Certificates are `READY True`. The alert `CertificateExpiringSoon` fires when one expires in under 14 days or
is not Ready for 15 minutes ([troubleshooting](troubleshooting.md#a-certificate-is-not-ready)).

## Test a LoadBalancer address and a Gateway

Temporary objects in the namespace `lb-test`. The image is pinned by digest (the echo server from the Kubernetes
test images, `registry.k8s.io/e2e-test-images/echoserver`; resolve a newer digest from the registry API when you
update it). The Service sets `allocateLoadBalancerNodePorts: false`, so no node port is opened.

```
cd ~/Documents/projects/k8s/repo/orrery
export KUBECONFIG="${HOME}/.local/state/orrery/local/kubeconfig"
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata: {name: lb-test}
---
apiVersion: v1
kind: Pod
metadata: {name: echo, namespace: lb-test, labels: {app: echo}}
spec:
  containers:
    - name: echo
      image: registry.k8s.io/e2e-test-images/echoserver@sha256:dfea63b61ff846270f5c678365423c0c47735825bb6bc96427e58d60dae3b9b4
      ports: [{containerPort: 8080}]
---
apiVersion: v1
kind: Service
metadata: {name: echo-lb, namespace: lb-test}
spec:
  type: LoadBalancer
  allocateLoadBalancerNodePorts: false
  selector: {app: echo}
  ports: [{port: 80, targetPort: 8080}]
---
apiVersion: v1
kind: Service
metadata: {name: echo, namespace: lb-test}
spec:
  selector: {app: echo}
  ports: [{port: 80, targetPort: 8080}]
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: gw, namespace: lb-test}
spec:
  gatewayClassName: cilium
  listeners:
    - {name: http, port: 80, protocol: HTTP}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: echo, namespace: lb-test}
spec:
  parentRefs: [{name: gw}]
  rules:
    - backendRefs: [{name: echo, port: 80}]
EOF
kubectl -n lb-test wait --for=condition=Ready pod/echo --timeout=120s
kubectl -n lb-test get svc,gateway
```

*Expected:* `kubectl apply` prints a PodSecurity warning for the echo Pod (a warning only: the namespace enforces nothing). `echo-lb` has an `EXTERNAL-IP` from `10.231.0.200`-`10.231.0.239` and `PORT(S)` reads `80/TCP` with no
node port (not `80:3xxxx/TCP`); the Gateway `gw` shows `PROGRAMMED True` and the next address from the pool. The
Gateway's own Service made by Cilium may still show a node port; that is Cilium's, and is tracked separately.

```
curl -s -m 10 http://<EXTERNAL-IP of echo-lb>/ | grep ^Hostname
curl -s -m 10 http://<ADDRESS of gw>/ | grep ^Hostname
kubectl delete namespace lb-test
```

*Expected:* `Hostname: echo` from both.

## Compare two clusters' configs

Save each node's effective machine config from each cluster to files (mode 700 directory, never printed), then
compare. This is how [exercise 1](../../records/0001-build-by-hand-then-from-code.md#the-configs-the-nodes-really-run)
compares the by-hand and the from-code build. For the cluster from code (use that cluster's own talosconfig;
use `b` for the second cluster, and delete the first before building the second, since the names and IPs
are shared):

```
cd ~/Documents/projects/k8s/repo/orrery
(
  umask 077
  mkdir -p -m 700 "${HOME}/.local/state/orrery/local/compare/a"
  for n in cp1:11 cp2:12 cp3:13; do
    .tools/bin/talosctl --talosconfig "${HOME}/.local/state/orrery/local/talosconfig" -n "10.231.0.${n#*:}" -e 10.231.0.11 \
      get machineconfig -o yaml > "${HOME}/.local/state/orrery/local/compare/a/orrery-${n%:*}.yaml"
  done
)
python3 -I scripts/compare_configs.py "${HOME}/.local/state/orrery/local/compare/a" "${HOME}/.local/state/orrery/local/compare/b"
rm -rf "${HOME}/.local/state/orrery/local/compare"
```

*Expected:* one line per difference and a `summary:` line. Redacted fields (certificates, tokens, keys) are
reported as `redacted value differs` and never printed. Exit 0: no structural difference. The saved files hold
secrets: delete them when done. The tool needs PyYAML (`python3-yaml`).

## Status

```
make status
```

*Expected:* on a defined lab (running or stopped), `✓ the lab is defined: 3 nodes (3 shut off)` and `✓ its network, pool and 7 volumes are present`; an `orrery-` volume no node owns is `⚠ leftover volume: NAME`, and a missing network or pool is a `⚠ the lab's network orrery-net is missing` line. With no domain, `✓ no orrery- domains`, then `✓ no orrery- leftovers` or one `⚠ leftover network|pool|volume: NAME` line per object still in libvirt.

*Is it healthy?* While a node runs and the client files exist, a health section follows the lab report: `✓ every Talos service runs on 3 nodes`, `✓ every node is Ready (3)` and `✓ every Argo CD Application is Synced and Healthy (N)`, `✓ every pod is Running and Ready, or Succeeded (N)`, or a `✗` that names the node, service, Application or pods. The exit is 1 when one fails. Right after `make start` the add-ons are still coming up (about 10 minutes): a pod that is not ready is then a `⚠ N pod(s) not ready yet: <namespace>/<name> ...; still starting` (exit 0) while the newest node's Ready transition is under 15 minutes old, and a `✗` after that. Pods that `Failed` (a CronJob's kept attempts) are a separate `⚠ failed pods ...`, never a `✗` ([how to read and remove them](troubleshooting.md#a-post-check-fails)). While the API server does not answer yet it says `✗ the Kubernetes API server is not answering yet, though the machines are running`: wait a minute and run `make status` again (`make cluster-up` is for a cluster that was never built). On a stopped lab it says `the lab is stopped: start it with make start to check its health` and calls nothing. Each `✗` is explained in [troubleshooting.md](troubleshooting.md#a-post-check-fails).

*On ovh* (`ORRERY_ENV=ovh make status`) the same question reads the OpenStack project: `✓ every server is ACTIVE (3)`, one `✓ pool orrery-api-50001: member ... (port 50000) is ONLINE` per Talos pool member, then the Talos services, the nodes and the Applications as above, and `✓ the image orrery-talos-... has hw_qemu_guest_agent=yes`. A `✗` names the server, the pool and member, or the image. No `orrery-` server is `no lab in the region (make up builds one)`; no ACTIVE server is `the lab is not running`; a missing `talosconfig`, `kubeconfig` or `endpoints.json` is `no health section: ... is missing`. `ORRERY_ENV=ovh scripts/status.sh --check` is the teardown read-back: it names every `orrery-` server, volume, port, load balancer, router and network still in the region and any floating IP tagged `orrery=lab`, and exits 1 when something is left (`make down` runs it).

More detail:

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/virt.sh dominfo orrery-cp1
scripts/virt.sh domstate orrery-cp1
scripts/virt.sh net-dhcp-leases orrery-net
```

## The console

```
virt-viewer --connect qemu:///system orrery-cp1

Until you log in again after joining the libvirt group, run it as `sg libvirt -c "virt-viewer --connect qemu:///system orrery-cp1"`.
```

*Expected:* a window with the Talos dashboard. The console listens on 127.0.0.1 only. Keys:

- F1 Summary (state, IP, services)
- F2 Monitor
- F3 Network Config
- F4 Resources
- `/` filters the log (for example `/` then `virtio`)

## Screenshots without a window

`virt.sh` refuses a file argument, so this uses virsh directly, on an `orrery-` domain:

```
cd ~/Documents/projects/k8s/repo/orrery
sg libvirt -c "virsh -c qemu:///system screenshot orrery-cp1 ${HOME}/.local/state/orrery/local/cp1.png"
sg libvirt -c "virsh -c qemu:///system send-key orrery-cp1 KEY_F2"
sg libvirt -c "virsh -c qemu:///system screenshot orrery-cp1 ${HOME}/.local/state/orrery/local/cp1-f2.png"
```

*Expected:* `Screenshot saved to ...cp1.png, with type of image/png`. The file is a PNG whatever the name. Screenshots go to `~/.local/state/orrery/local`, outside the repository; open one with `xdg-open "${HOME}/.local/state/orrery/local/cp1.png"`. Switch
tabs with `KEY_F1` to `KEY_F4`. Delete them when done.

## Recreate one node's disk

This gives a node a clean disk on the base image. Plan the replacement and read it:

```
cd ~/Documents/projects/k8s/repo/orrery
TF_VAR_image_file="$(scripts/image.sh)" scripts/tofu.sh machines plan -replace='libvirt_volume.node["orrery-cp1"]' -out="${HOME}/.local/state/orrery/local/machines.tfplan"
```

*Expected:* the volume `orrery-cp1-disk` is replaced, and the domain `orrery-cp1` with it (it uses the
volume's path). Nothing else changes. Then apply with the same image path:

```
cd ~/Documents/projects/k8s/repo/orrery
TF_VAR_image_file="$(scripts/image.sh)" scripts/tofu.sh machines apply "${HOME}/.local/state/orrery/local/machines.tfplan"
rm -f "${HOME}/.local/state/orrery/local/machines.tfplan"
```

*Expected:* `Apply complete!` with the volume and the domain each added and destroyed, but a running VM keeps its old disk until it restarts (same path: the domain is not replaced). Power it off and start it again (`scripts/virt.sh destroy orrery-cp1`, then `scripts/virt.sh start orrery-cp1`) for the fresh disk; see [a replaced system disk changed nothing](troubleshooting.md#a-replaced-system-disk-changed-nothing).

## Back up and recover etcd

Git holds the desired state; etcd holds what the cluster made itself (generated Secrets, CloudNativePG's credentials, Argo CD's state, Longhorn's volume objects). Snapshots are encrypted with age. The record is [05](../../records/0005-etcd-recovery.md).

```
cd ~/Documents/projects/k8s/repo/orrery
make backup-keygen                                          # once: ~/.config/orrery/backup-age.key, mode 600; it never overwrites
make etcd-snapshot                                          # prints ~/.local/state/orrery/local/etcd/<UTC time>.db.age
make etcd-recover SNAPSHOT_FILE=~/.local/state/orrery/local/etcd/<UTC time>.db.age
```

- **Keep a copy of the key off this computer** (a password manager or an encrypted drive). A snapshot cannot be opened without it, and the snapshots live on the same disk as the key. Never read or print the key; never commit it.
- **Snapshot.** It asks the first control plane whose etcd answers, encrypts, removes the plaintext on every exit and prints the path (mode 600). *Expected:* `✓ snapshot encrypted (mode 600), the plaintext removed`, then the path.
- **Recover.** It is a break-glass operation: type `etcd-recover` to continue (`ORRERY_BREAK_GLASS=etcd-recover` answers an unattended run; `ORRERY_YES=1` does not, and a refusal exits 2 naming the variable). It resets etcd on every control plane, bootstraps from the snapshot on the first one only, and waits for three etcd members and every Node Ready. What was created after the snapshot is gone; the data disks and Longhorn's data are not touched. *Expected:* `✓ etcd has 3 members, none a learner, and every one answers`, `✓ every one of the 3 Nodes is Ready` and `✓ the plaintext is removed`, about 4 minutes.
- **After a recovery,** do not trust a green `make gitops-status` at once: the restored API serves the status stored in the snapshot. Wait until every Application's `status.reconciledAt` is later than the recovery's end (`kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd get applications -o custom-columns=N:.metadata.name,R:.status.reconciledAt,S:.status.sync.status,H:.status.health.status`), then until all are Synced and Healthy. Longhorn volumes (faulted, degraded, detached) and the database ("Waiting for the instances") heal alone in a few minutes.

**Every control plane lost (the system disks).** Replace the root volumes, restart the VMs, re-apply the Talos config, recover. Each tofu run goes through `scripts/tofu.sh`; use `TF_VAR_image_file="$(scripts/image.sh)"` for the machines root, and plan before you apply:

```
cd ~/Documents/projects/k8s/repo/orrery
R=(); for n in orrery-cp1 orrery-cp2 orrery-cp3; do R+=(-replace="libvirt_volume.node[\"${n}\"]"); done
TF_VAR_image_file="$(scripts/image.sh)" scripts/tofu.sh machines plan "${R[@]}"        # 3 to add, 3 to change, 3 to destroy; no data volume
TF_VAR_image_file="$(scripts/image.sh)" scripts/tofu.sh machines apply "${R[@]}"       # a line per change, then type yes (orrery asks; tofu never does)
for n in orrery-cp1 orrery-cp2 orrery-cp3; do scripts/virt.sh destroy "${n}"; done     # the VMs keep the old disk until they restart
for n in orrery-cp1 orrery-cp2 orrery-cp3; do scripts/virt.sh start "${n}"; done
talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n <node IP> -e <node IP> version --insecure   # each node, until it answers (maintenance mode)
T=(); for n in orrery-cp1 orrery-cp2 orrery-cp3; do T+=(-replace="talos_machine_configuration_apply.this[\"${n}\"]"); done
scripts/tofu.sh talos plan "${T[@]}"                                                   # 3 to add, 0 to change, 3 to destroy; no bootstrap, no secrets
scripts/tofu.sh talos apply "${T[@]}"                                                  # a line per change, then type yes (orrery asks; tofu never does)
make etcd-recover SNAPSHOT_FILE=~/.local/state/orrery/local/etcd/<UTC time>.db.age
```

Stop if a plan touches a `libvirt_volume.data`, `talos_machine_bootstrap` or `talos_machine_secrets`. The data disk is found by its selector (`talos/patches/common.yaml`) and is not formatted. *Expected:* about 16 minutes in all, and the rows written after the snapshot still there.

## Keep etcd off site, and restore from the off-site copy

A snapshot on the laptop's disk does not survive the laptop. `make etcd-offsite-backup` keeps an encrypted copy in the R2 bucket of `~/.config/orrery/backup-s3.env` (the second company's storage, decision 9A). The record is [14](../../records/0014-offsite-restore.md).

```
cd ~/Documents/projects/k8s/repo/orrery
make etcd-offsite-backup
```

It runs `scripts/etcd.sh snapshot` (a fresh snapshot, encrypted with age to the recipient of `~/.config/orrery/backup-age.key`; only the public recipient is used), refuses to go on unless the file starts with `age-encryption.org/v1`, uploads it as `etcd/<UTC time>.db.age` under `orrery/<build id>/` (the build id is the first 8 characters of the kube-system namespace UID, as for the database's backups), and deletes all but the newest 7 copies by name. It prints only object names and sizes, the bucket as `<bucket>`; the credentials reach `s5cmd` through its environment and its commands (with the bucket in them) on stdin, never in argv. *Expected:* `✓ uploaded <bucket>/orrery/<build id>/etcd/<UTC time>.db.age (<N> bytes)`, one `✓ kept <name> (<N> bytes)` for each of up to 7 copies, and `✓ etcd snapshot <UTC time>.db.age is off site (the newest 7 kept)`. Run it before a risky step and daily while the lab is up; nothing schedules it.

**Restore from an off-site copy** (the laptop's state is gone, or you want to check a copy). You need `~/.config/orrery/backup-s3.env` and `~/.config/orrery/backup-age.key` (your copies from the password manager) and `make tools` (it installs `s5cmd`, `age` and `etcdutl`). `make etcd-offsite-fetch` does the download, the header check, the decryption and the check in one step; the file `backup-s3.env` is read as data and never sourced.

```
cd ~/Documents/projects/k8s/repo/orrery
make etcd-offsite-fetch                                          # the newest copy of the running cluster's build
make etcd-offsite-fetch SNAPSHOT_NAME=<UTC time>.db.age                   # a named copy, such as 20261211T101500Z.db.age
make etcd-offsite-fetch BUILD_ID=<build id>                         # the cluster is gone: 8 hex characters; no cluster needed
make etcd-offsite-fetch BUILD_ID=<build id> OUTPUT_DIR=~/etcd-copy KEEP=1   # keep the files in DIR (made with mode 700, outside ~/.local/state/orrery/local)
make etcd-recover SNAPSHOT_FILE=~/etcd-copy/<UTC time>.db.age             # the existing recovery, above; type etcd-recover
rm -rf ~/etcd-copy
```

It lists `s3://<bucket>/orrery/<build id>/etcd/`, downloads the copy into a new `mktemp -d` directory (or `OUTPUT_DIR`), refuses a file that lacks the `age-encryption.org/v1` header, decrypts it with `~/.config/orrery/backup-age.key` to a mode 600 file, prints `etcdutl snapshot status` of it (hash, revision, total keys, total size) and deletes the plaintext and the download. With `ARGS=--keep` both stay and it warns: the plaintext is etcd, every Secret of the cluster, so delete it when done. The build id of a gone cluster is the one in the `uploaded <bucket>/orrery/<build id>/etcd/...` line of its last `make etcd-offsite-backup`.

*Expected:* the table with a revision and a total key count that are not zero, then `removed the decrypted file and the download`. `make etcd-recover` decrypts the `.db.age` itself, so use `--keep` for the recovery and delete the directory after it. Keep `etcdutl` at the etcd version Talos ships (`tools/pins.tsv`). If a command fails, see [etcd-offsite fails or lists nothing](troubleshooting.md#etcd-offsite-fails-or-lists-nothing).

## Velero: back up and restore a namespace's objects

Velero keeps the cluster's objects (not volume data: the database has its own backups) in the same bucket, under `orrery/<build id>/velero`. The Application `velero` (`gitops/values/velero.yaml`) installs it with no node agent and no snapshots; `scripts/gitops.sh up` makes the `BackupStorageLocation` `r2` from `backup-s3.env` (never in git); External Secrets makes its Secret `velero-r2-credentials` from OpenBao. A `Schedule` `velero-daily` backs up every namespace at 03:00 UTC and keeps each backup 72 hours. The commands use `kubectl` with the full resource names (`backups.velero.io`, not `backups`, which Longhorn also defines).

```
K=~/.local/state/orrery/local/kubeconfig
kubectl --kubeconfig "${K}" -n velero get backupstoragelocations.velero.io                       # r2, PHASE Available
kubectl --kubeconfig "${K}" -n velero get schedules.velero.io,backups.velero.io                  # velero-daily and its backups
kubectl --kubeconfig "${K}" create namespace drill
kubectl --kubeconfig "${K}" -n drill create configmap probe --from-literal=k=v
kubectl --kubeconfig "${K}" apply -f - <<'EOS'
apiVersion: velero.io/v1
kind: Backup
metadata:
  name: drill-1
  namespace: velero
spec:
  includedNamespaces: [drill]
  snapshotVolumes: false
  storageLocation: r2
  ttl: 72h
EOS
kubectl --kubeconfig "${K}" -n velero get backups.velero.io drill-1 -o jsonpath='{.status.phase}{"\n"}'      # Completed
kubectl --kubeconfig "${K}" delete namespace drill
kubectl --kubeconfig "${K}" apply -f - <<'EOS'
apiVersion: velero.io/v1
kind: Restore
metadata:
  name: drill-1
  namespace: velero
spec:
  backupName: drill-1
  includedNamespaces: [drill]
EOS
kubectl --kubeconfig "${K}" -n velero get restores.velero.io drill-1 -o jsonpath='{.status.phase}{"\n"}'     # Completed
kubectl --kubeconfig "${K}" -n drill get configmaps probe -o jsonpath='{.data.k}{"\n"}'                      # v
```

*Expected:* the location `Available`, the backup and the restore `Completed`, and `v` from the restored ConfigMap. With the Velero CLI the same is `velero backup create drill-1 --include-namespaces drill` and `velero restore create --from-backup drill-1` (the CLI is not pinned here). The location's prefix is the build id: after `make down` and `make up` the new cluster has a new location, and the old build's backups stay in the bucket under their own path (to restore from one, make a `BackupStorageLocation` with `accessMode: ReadOnly` and that prefix by hand). If the location is not `Available`: [Velero's location is not Available](troubleshooting.md#veleros-location-is-not-available).

## Check certificate expiry

Read-only. The record is [06](../../records/0006-certificates.md).

```
cd ~/Documents/projects/k8s/repo/orrery
make certs-check
```

*Expected:* five `✓` lines: the Talos CA, the talosconfig's client certificate, the Kubernetes CA, the kubeconfig's client certificate and the API server's serving certificate (read through the VIP). Each reads `<subject>, issued <date time> UTC, not after <date> (<N> days)`. A `✗` means fewer than 30 days left (`CERT_MIN_DAYS=60 make certs-check` moves the line), or the API server did not answer within `ORRERY_CERT_TIMEOUT_SECONDS` seconds (default 10). The client and serving certificates last a year; the CAs 10 years (87600 h, which ends 3 days before the anniversary). Nothing secret is printed.

To renew a client or serving certificate, rotate: [Rotate the Talos and Kubernetes CAs](#rotate-the-talos-and-kubernetes-cas).

## The encrypted Talos secrets bundle

`~/.config/orrery/local/talos-secrets.yaml.age` (the local cluster; the OVHcloud cluster's is `~/.config/orrery/ovh/talos-secrets.yaml.age`, with `ORRERY_ENV=ovh`; mode 600, the folders mode 700) holds the cluster's Talos secrets, including both CAs, encrypted with age to the recipient of `~/.config/orrery/backup-age.key` (`make backup-keygen`). It is what lets you make a new talosconfig after losing yours.

```
make talos-secrets-export
```

- `make cluster-up` writes it, and fails with a hint if the age key is missing. `make certs-rotate` rewrites it.
- Run `make talos-secrets-export` yourself on a cluster built before this step. It reads the machine config of the first control plane that answers, checks 14 fields and that its CA equals your talosconfig's, and writes nothing if either check fails.
- The previous bundle stays as `<bundle>.prev` (`talos-secrets.yaml.age.prev` in the same folder).
- `make talos-secrets-check` (`ORRERY_ENV=ovh make talos-secrets-check`) proves, offline, that the environment's bundle holds the CA of that environment's talosconfig.
- It is **never printed**, and the plaintext exists only in `$XDG_RUNTIME_DIR` (a tmpfs), removed on every exit. Do not decrypt it by hand. The age key is the only way in: keep a copy off this computer.

## Rotate the Talos and Kubernetes CAs

Every older talosconfig and kubeconfig stops working. Needs the age key, a working talosconfig, `XDG_RUNTIME_DIR`, and a cluster with every control plane up. Start `make probe-run` in a second terminal if you want to see the blips.

```
cd ~/Documents/projects/k8s/repo/orrery
make certs-check                       # before: note the issue dates
make certs-rotate                # break-glass: type certs-rotate, twice (once to start, once to apply the plan); unattended: ORRERY_BREAK_GLASS=certs-rotate
make certs-check                       # after: the issue dates are new
```

What it does, in order (about 12½ minutes in the drill):

1. Keeps `talosconfig.pre-rotate` and `kubeconfig.pre-rotate` in `~/.local/state/orrery/local`.
2. `talosctl rotate-ca` for both CAs on every control plane. Its output holds the CA keys, so it goes to a private file; you see only `✓` (or `✗` and its last lines without keys). About 2 to 3 minutes.
3. Installs the new talosconfig and fetches the kubeconfig again.
4. Restarts every Pod that started before the rotation and uses the API's token, in order: kube-system (Cilium, its operator, CoreDNS), Kyverno, the other owners by namespace, then the CloudNativePG Clusters. About 9 minutes. See the next section.
5. Refreshes the bundle and imports it into the talos root's state.
6. Plans the talos root and reads the plan. Only these may change: the config applies, the bootstrap's client configuration and the kubeconfig resource. Anything else is `✗`, named, and nothing is applied. The drill's plan was 0 to add, 5 to change, 0 to destroy; no node rebooted.
7. Asks to confirm, applies that exact saved plan, and plans again: it must say `No changes`.

*Expected:* exit 0 and no `✗`. After it, the `.pre-rotate` configs are refused (`talosctl --talosconfig ~/.local/state/orrery/local/talosconfig.pre-rotate version` fails with a TLS error; `kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig.pre-rotate get nodes` with `unknown authority`). Delete both files when you have checked.

**The probe will show blips**, so the app is not at 0 failed seconds: about 3 s of curl 28 or 7 at the Talos CA rotation, about 6 s while the API servers and Cilium restart, and, in that measurement, about 32 s of 503 while the database restarted its primary in place. The Cluster now uses `primaryUpdateMethod: switchover`, which cut a rolling restart from 16 to 7 failed seconds ([records/0009](../../records/0009-lost-storage-node.md)); a rotation has not been measured again. Nothing else failed.

**A `✗` means:**

- *"no control plane answers" or a missing key, runtime dir or state file:* nothing was changed; fix the named thing and run again.
- *"talosctl rotate-ca failed":* see [rotate-ca failed midway](troubleshooting.md#rotate-ca-failed-midway).
- *"Pods still older than ...":* a restart did not finish; see [x509 in Pods](troubleshooting.md#x509-certificate-signed-by-unknown-authority-in-pods-after-a-ca-rotation).
- *"outside the gate":* the plan wants something else (a replace, a destroy, the secrets). Nothing was applied. Read the named resources; do not apply by hand.
- *"applied, but a second plan still shows changes (talos)":* the rotation's `verify --strict`; run `scripts/tofu.sh talos plan` and read it (see [a second plan still shows changes](troubleshooting.md#applied-but-a-second-plan-still-shows-changes-or-the-second-plan-failed)).

Then check `make gitops-status` and `make certs-check`.

## Restart the API clients after a CA change

After a Kubernetes CA change the Pods keep the old CA in memory. `make certs-rotate` does this itself. Run it alone after a rotation that stopped midway, or when you see `x509: certificate signed by unknown authority` in a Pod:

```
cd ~/Documents/projects/k8s/repo/orrery
make certs-restart SINCE=2026-12-10T09:30:00Z     # RFC3339 UTC: the time of the rotation; without SINCE, the API serving certificate's issue date
```

It asks to confirm, restarts what started before `SINCE`, and ends with `✗` for any Pod still older. It skips static Pods, Longhorn's instance-manager, engine-image and share-manager Pods (restarting those would cut a volume), finished Jobs and Pods without an owner. `DRY_RUN=1 make certs-restart` prints the restarts and runs none (reads still run).

## Import the bundle into the state

`make certs-rotate` does this. Run it yourself when the talos root's state lost its machine secrets, or after a rotation that stopped before the import:

```
make talos-secrets-import        # break-glass: type talos-secrets-import; unattended: ORRERY_BREAK_GLASS=talos-secrets-import
scripts/tofu.sh talos plan       # read it: No changes, or only config applies
```

It copies the encrypted state to `talos.tfstate.pre-import`, then removes `talos_machine_secrets.this` from the state and imports it from the bundle. If the import fails after the removal, the state has no machine secrets: **do not plan or apply the talos root**. Run the import again, or copy `talos.tfstate.pre-import` back over `talos.tfstate`. The resource ignores `talos_version` (the provider's import sets `v1.3`).

## Regain a lost talosconfig

Needs only the age key and the bundle, and one control plane that accepts the new certificate.

```
cd ~/Documents/projects/k8s/repo/orrery
mv ~/.local/state/orrery/local/talosconfig ~/.local/state/orrery/local/talosconfig.moved    # only if one exists: regain refuses otherwise
make talosconfig-regain          # type yes
talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n 10.231.0.11 -e 10.231.0.11 version
talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n 10.231.0.11 -e 10.231.0.11 etcd members
rm ~/.local/state/orrery/local/talosconfig.moved
```

*Expected:* about a second, a mode 600 talosconfig, `version` for the node and three etcd members, none a learner. The kubeconfig comes back with `talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n 10.231.0.11 -e 10.231.0.11 kubeconfig --force --merge=false ~/.local/state/orrery/local/kubeconfig`. If the bundle is stale (a rotation ran without refreshing it), the new talosconfig is refused: the script says so and installs nothing.

## Where to look after a failed run

Every mutating run (`make up`, `down`, `gitops-up`, `certs-rotate`, `etcd-recover`, an upgrade, a node change) keeps a private, masked, timestamped copy of its output. The last line of the run names it: `log: ~/.local/state/orrery/local/logs/<UTC time>-<run id>-<target>.log` (on ovh `~/.local/state/orrery/ovh/logs/`). The newest 30 are kept.

```bash
ls -t ~/.local/state/orrery/local/logs | head -3
less ~/.local/state/orrery/local/logs/<name>.log          # every line starts with its UTC time
grep -n '✗\|error' ~/.local/state/orrery/local/logs/<name>.log
```

*Expected:* the failing command and its message, with every secret shown as `***`, the load balancer as `<api>`. `make up` writes two logs with the same run id (machines, cluster); the run id is in the banner. `ORRERY_LOG_ENABLED=0 make ...` writes none. Then look at the message in `troubleshooting.md`.

## Move to the per-environment layout

Since task 10c1 each environment has its own state folder, `~/.local/state/orrery/<env>`, and its own bundle folder, `~/.config/orrery/<env>/`. Until you move, every script keeps using the old places and prints `⚠ the local state is still in ~/.local/state/orrery; make state-move moves it to ~/.local/state/orrery/local` (and one for the bundle) once per run. The old places stop working on 2027-01-15. Stop any other orrery run first (the move takes the run lock). `ovh/` and the files you wrote yourself (`backup-s3.env`, `ovh.env`, the keys) stay where they are.

```
DRY_RUN=1 make state-move      # prints each mv; moves nothing
make state-move                # moves local's state and the bundles, the old .lock last
```

*Expected:* each `▶ mv -- <old> <new>` line, a `left in ~/.local/state/orrery, not local's: ovh ...` line naming what stayed, and one `✓ moved N entries` line. A second `make state-move` says `✓ nothing to move`. After the first `make tofu-check`-based run (for example `make cluster-up`), OpenTofu starts a fresh data directory in `~/.local/state/orrery/local/tf-data` and downloads the providers again (network needed once).

A move that stopped half way (Ctrl-C, a full disk) is finished by running `make state-move` again: it moves what is left. Until then the scripts say `⚠ the local state is split ...` and every run that changes state refuses. It also refuses while another run holds the local or the ovh lock, and when a name it would move is already in the new place. See troubleshooting, "make state-move stops" and "the local state is split".

## Where state lives

`~/.local/state/orrery/<env>` (`local` or `ovh`; see [Move to the per-environment layout](#move-to-the-per-environment-layout)), directory mode 700, files mode 600. It holds `machines.tfstate` (encrypted), the encrypted etcd snapshots in `etcd/`,
`talos.tfstate` (encrypted, with the cluster secrets), saved plans (encrypted), and the `talosconfig` and `kubeconfig` (mode 600). `talosconfig.pre-rotate` and `kubeconfig.pre-rotate` (transient: made by a rotation, deleted once you checked the old ones are refused), and `talos.tfstate.pre-import` (the encrypted state before the last import; delete it when the import worked). It is outside the repository so a
`git add` can never pick it up, and the mode keeps other users out. The cache of the downloaded image is in
`~/.cache/orrery` (not secret). The age-encrypted Talos secrets bundle is outside it, in `~/.config/orrery/local/talos-secrets.yaml.age` and `~/.config/orrery/ovh/talos-secrets.yaml.age`, mode 600, each with its `.prev`, next to the age key and the state passphrase.

## Kyverno: only signed or allowlisted images run in `app`

`gitops-up` installs Kyverno and the policy `app-images` (an `ImageValidatingPolicy`) for the namespace `app` only. An image of
`ghcr.io/lodestar-platform/fullstack_template/` must be referenced by tag or digest and carry a keyless signature of one of two
signers: the template's own `reusable-build.yml` on a release tag (releases before 6.0.0), or the shared
`reusable-build-sign-attest.yml` of `lodestar-platform/pipelines` on a release tag, run by the template's repository for a release
tag the policy names (since 6.0.0; a build of the template's main branch is refused). Before the chart of a new release, add that
release's attestor to the policy and keep the old one while its Pods may run or the way back is wanted. Kyverno rewrites the tag to its digest. Any other image must be in the allowlist (the variable
`allowed` in `gitops/policies/app-images.yaml`), by repository and digest. See the policy and the webhooks:

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get imagevalidatingpolicies
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n kyverno get pods
```

*Expected:* `app-images` with `READY true`, and six Kyverno Pods Running (three admission controllers, one each of the background, cleanup and reports controllers). To add a third-party image: put its
repository and digest (with the reason) into `allowed`, run `make check`, and push. The record
[addons-kyverno.md](../../records/addons-kyverno.md) has the admit and refuse commands.

To check that the policy still refuses what it must, without creating anything:

```
cd ~/Documents/projects/k8s/repo/orrery
make drill-check-images
```

*Expected:* five `✓` lines (two refused by the allowlist rule, one by the signature rule, the template's backend admitted by tag and by digest) and `✓ 5 checks passed`. A `✗` names the case and
gives Kyverno's answer. See [records/0011-refused-images.md](../../records/0011-refused-images.md). A network policy that broke DNS in a namespace: [troubleshooting](troubleshooting.md#dns-times-out-after-a-network-policy-change).

## The app's database (CloudNativePG)

The credentials come from [OpenBao](openbao.md#the-labs-own-secrets): External Secrets makes `app-db-credentials` (for the database's
first user) and `app-secrets` (the same password, for the app) in namespace `app`; `gitops-up` writes the password once and never
replaces it. Argo CD then
installs the operator (`cnpg`, namespace `cnpg-system`) and the Cluster `app-db` (two instances, on two different nodes, 2Gi each on the StorageClass `longhorn-single`).
CloudNativePG makes the Service `app-db-rw.app.svc:5432` and the Secrets `app-db-ca` and `app-db-server`; with our own credentials Secret it makes no `app-db-app`.

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n app get cluster,pods,pdb -o wide
kubectl cnpg status app-db -n app --kubeconfig ~/.local/state/orrery/local/kubeconfig
```

*Expected:* `Cluster in healthy state`, two instances Ready on different nodes, and in the status a Standby `streaming`. (`kubectl cnpg` needs `--kubeconfig` after the subcommand.)

A switchover (promote the replica; writes fail for about 4 s, measured):

```
kubectl cnpg promote app-db app-db-2 -n app --kubeconfig ~/.local/state/orrery/local/kubeconfig
```

`psql` without printing the password: the database accepts only Pods in `app` labelled `orrery.io/db-client=true` (and the template's backend and migration).
Run a throwaway Pod with the allowlisted `postgres@sha256:f2f98726...` image, the restricted security context, and the password from the Secret as the env
variable `PGPASSWORD` through `secretKeyRef` (name `app-db-credentials`, key `password`); never write the value on a command line. The commands of the record
[addons-cnpg.md](../../records/addons-cnpg.md) do it.

## Back up and restore the database (Cloudflare R2)

**What runs.** The Cluster `app-db` archives every WAL file continuously, and the ScheduledBackup `app-db-daily` takes a base backup at
03:17 UTC, both through the Barman Cloud plugin into the bucket named in `~/.config/orrery/backup-s3.env` (path `orrery/<build id>/app-db/`, below). The
ObjectStore `app-db-r2` keeps 7 days (`retentionPolicy`). `make gitops-up` makes the ObjectStore from that
file and writes its keys into OpenBao when it has none, never printing a value; External Secrets makes the Secret `app-db-backup-s3`. The file is the owner's: the bucket, an API token limited to that bucket with object read and write, and the
S3 endpoint `https://<account id>.r2.cloudflarestorage.com` (region `auto`). Create it before `make gitops-up`
(see [build.md](build.md#database-backups-need-a-file-before-make-gitops-up-owner-once)).
The sidecar's egress is `gitops/app-db/backup-network-policy.yaml`: `*.r2.cloudflarestorage.com` on 443 only.
The plugin runs two replicas on different nodes (hard spread, a PodDisruptionBudget of `minAvailable` 1): while no plugin answers, the operator stops reconciling the Cluster, failover included (see [the troubleshooting entry](troubleshooting.md#the-cluster-says-it-cannot-proceed-to-reconciliation-due-to-an-error-while-interacting-with-plugins)).

**The path holds a build id.** Each cluster build archives under its own prefix, `s3://<bucket>/orrery/<build id>/app-db/`. The build id is the first 8
characters of the `kube-system` namespace's UID, which changes only when the cluster is rebuilt. Without it, a new `app-db` after `make down`
and `make up` would meet the previous build's WAL and fail the empty-archive check ([troubleshooting](troubleshooting.md#wal-archiving-fails-after-a-rebuild-expected-empty-archive)).
Older builds' paths stay in the bucket, for restores; nothing deletes them. Find the current build id, or read it from the ObjectStore:

```
K=~/.local/state/orrery/local/kubeconfig
kubectl --kubeconfig "$K" get namespace kube-system -o jsonpath='{.metadata.uid}' | cut -c1-8
kubectl --kubeconfig "$K" -n app get objectstores.barmancloud.cnpg.io app-db-r2 -o jsonpath='{.spec.configuration.destinationPath}'
```

A restore from an older build needs that build's path: its ObjectStore's `destinationPath` must name `orrery/<that build id>` (the id is in the
bucket's listing, or in the `gitops-up` output of that build: "backup build id").

**Check that archiving works.**

```
K=~/.local/state/orrery/local/kubeconfig
kubectl --kubeconfig "$K" -n app get objectstores.barmancloud.cnpg.io,scheduledbackups.postgresql.cnpg.io,backups.postgresql.cnpg.io
kubectl --kubeconfig "$K" -n app get cluster app-db -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")]}{"\n"}'
```

*Expected:* the ObjectStore `app-db-r2`, `ContinuousArchiving` with `status: "True"`, and after the first scheduled backup a `Backup` in phase `completed`. Always write the full name `backups.postgresql.cnpg.io`: a bare
`kubectl get backup` is Longhorn's `backups.longhorn.io` on this cluster ([troubleshooting.md](troubleshooting.md#kubectl-get-backup-says-notfound-or-shows-longhorns-backups)).

**Take a backup now.** A Backup is one object per run, so use a name not used before.

```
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
```

*Expected:* the phase goes `started`, then `completed` (5 s on a standby on this lab: CloudNativePG prefers a standby for the backup).

**Restore to a point in time** into a new Cluster `app-db-restore`; the live database is not touched. The template is
`gitops/app-db/restore/cluster-restore.yaml.tmpl` (Argo CD does not sync it). T is UTC, later than the end of the base backup it starts
from and earlier than the last archived WAL. T may be chosen after the fact ("just before the bad delete"): take it from the server's
clock, to the millisecond, in the form `YYYY-MM-DD HH:MM:SS.mmm+00`.

First make sure the WAL holding T is in the bucket: switch the segment on the primary, then wait until `last_archived_wal` has reached it.

```
PRIMARY=$(kubectl --kubeconfig "$K" -n app get cluster.postgresql.cnpg.io app-db -o jsonpath='{.status.currentPrimary}')
q() { kubectl --kubeconfig "$K" -n app exec "$PRIMARY" -c postgres -- psql -d service_template -qAt -c "$1"; }
q "select clock_timestamp() at time zone 'utc'"                 # a time to restore to, or take T from your own mark
q "select pg_walfile_name(pg_switch_wal())"                      # the segment that holds it
q "select last_archived_wal from pg_stat_archiver"               # repeat until it is that segment or a later one
```

Then restore (this is the drill's own T):

```
T='2026-12-10 07:46:30.437+00'
sed "s/__TARGET_TIME__/${T}/" gitops/app-db/restore/cluster-restore.yaml.tmpl | kubectl --kubeconfig "$K" apply -f -
kubectl --kubeconfig "$K" -n app get cluster.postgresql.cnpg.io app-db-restore -w
```

*Expected:* a recovery Job Pod (`app-db-restore-1-full-recovery-...`) restores the base backup and replays WAL up to `T`, then the Pod
`app-db-restore-1` runs and the Cluster reaches `Cluster in healthy state`: 81.9 s from `apply` to Ready on this lab. The instance Pod is
created once with the plugin sidecar (the template names the plugin in `externalClusters`) and rolled once without it, about 13 s; both are
normal. Look at the rows, and compare them with the source's:

```
RUN=$(head -n 1 <the .acks file the writer printed>)   # the run id: compare one run, its numbers n start at 1
R="select count(*), max(n) from writer_drill where run = '${RUN}' and at <= '${T}'::timestamptz"
kubectl --kubeconfig "$K" -n app exec app-db-restore-1 -c postgres -- psql -d service_template -qAt -c "$R"
q "$R"      # the source: the same two numbers, unless its rows were deleted: take them before the delete
```

The pass check compares the restored rows with the source rows by `at` <= T (`at` is the transaction's start time). The writer's acks file
proves which writes were acknowledged (`make writer-check`); `at` decides which side of T they fall on. In the drill 1086 rows had `at` <= T and
all were restored, 1018 acknowledged writes after T were not, and T fell inside the 243 ms between the last restored row and the first
missing one. The restore Cluster has no WAL archiver, so it never writes into the bucket path of `app-db`. The template also creates the
CiliumNetworkPolicy `app-db-restore` (the namespace's default deny gives its Pods no network otherwise: API server, DNS, R2 on 443 and the operator's port 8000 only). Delete both when done (the volume goes with the Cluster):

```
kubectl --kubeconfig "$K" -n app delete cluster.postgresql.cnpg.io app-db-restore
kubectl --kubeconfig "$K" -n app delete ciliumnetworkpolicy app-db-restore
```

If the recovery fails, read the recovery Job's log (`kubectl --kubeconfig "$K" -n app get pods`, then `logs` of the `app-db-restore-1-full-recovery` Pod);
the first suspects are in [troubleshooting.md](troubleshooting.md#wal-archiving-fails-the-objectstore-or-its-secret-is-missing).
The record is [0010-point-in-time-restore.md](../../records/0010-point-in-time-restore.md).

**Read the sidecar's memory.** Prometheus scrapes every 30 s and misses jobs shorter than that (the base backup took 5 s), so read the cgroup's
peak from inside the container. The image has no `cat`, so use `python3`:

```
kubectl --kubeconfig "$K" -n app exec app-db-2 -c plugin-barman-cloud -- python3 -c 'print(int(open("/sys/fs/cgroup/memory.peak").read())//2**20, "MiB")'
```

**Rotate the R2 token.** See [Rotate the R2 token](#rotate-the-r2-token).

## Rotate the R2 token

The token of `~/.config/orrery/backup-s3.env` serves the database backups, Velero and the off-site etcd copies. A new token in
that file is not enough: OpenBao holds its own copy, and `make gitops-up` keeps it and only warns. **Revoke the old token last**,
or the database and Velero backups stop. **Not run as a whole:** the commands are read from the scripts and the other pages.

**1. New token.** In the Cloudflare dashboard make a second token: same bucket, object read and write. Keep the old one.

**2. The file.** Put both new values into `backup-s3.env` (`S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY`), and into your copy in the
password manager. `make etcd-offsite-backup` reads the file itself.

**3. OpenBao.** Four paths hold the two values. Type the value that the line names; input is not shown.

```
ORRERY_ENV=local scripts/openbao.sh -y put platform/velero/access-key-id
ORRERY_ENV=local scripts/openbao.sh -y put platform/velero/secret-access-key
ORRERY_ENV=local scripts/openbao.sh -y put apps/app/local/backup-access-key-id
ORRERY_ENV=local scripts/openbao.sh -y put apps/app/local/backup-secret-access-key
ORRERY_ENV=local scripts/openbao.sh seed
```

| Path | Value of |
|---|---|
| `platform/velero/access-key-id`, `apps/app/local/backup-access-key-id` | `S3_ACCESS_KEY_ID` |
| `platform/velero/secret-access-key`, `apps/app/local/backup-secret-access-key` | `S3_SECRET_ACCESS_KEY` |

*Expected:* each `put` writes a new version. `seed` prints no `the file's value differs from OpenBao's` warning; such a warning
names the path and the command that replaces its value. Both environments read the same file: if the OVH lab is up too, repeat
steps 3 to 6 with `ORRERY_ENV=ovh` (the paths are the same) and its kubeconfig, `~/.local/state/orrery/ovh/kubeconfig`.

**4. The two Secrets.** Copy the values now (else within an hour):

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
kubectl -n velero annotate externalsecret velero-r2-credentials force-sync=r2-1 --overwrite
kubectl -n app annotate externalsecret app-db-backup-s3 force-sync=r2-1 --overwrite
```

A later run needs another word than `r2-1`. Then compare checksums, which shows no value:

```
sed -n 's/^S3_SECRET_ACCESS_KEY=//p' ~/.config/orrery/backup-s3.env | tr -d "\"'\n" | sha256sum
kubectl -n app get secret app-db-backup-s3 -o jsonpath='{.data.ACCESS_SECRET_KEY}' | base64 -d | sha256sum
kubectl -n velero get secret velero-r2-credentials -o jsonpath='{.data.cloud}' | base64 -d | sed -n 's/^aws_secret_access_key=//p' | tr -d '\n' | sha256sum
```

*Expected:* the same checksum three times. If not, wait and run it again before you go on.

**5. Restart what holds the old key.**

```
kubectl -n velero rollout restart deployment/velero
kubectl -n velero rollout status deployment/velero
kubectl cnpg restart app-db -n app
kubectl cnpg status app-db -n app
```

*Expected:* the rollout finishes, and `app-db` returns to a healthy state with two ready instances.

**6. One new backup of each.** Use names not used before.

```
kubectl apply -f - <<'YAML'
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: {name: app-db-r2-rotate-1, namespace: app}
spec:
  cluster: {name: app-db}
  method: plugin
  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}
---
apiVersion: velero.io/v1
kind: Backup
metadata: {name: r2-rotate-1, namespace: velero}
spec:
  includedNamespaces: [default]
  snapshotVolumes: false
  storageLocation: r2
  ttl: 72h
YAML
kubectl -n app get backups.postgresql.cnpg.io app-db-r2-rotate-1
kubectl -n velero get backups.velero.io r2-rotate-1 -o jsonpath='{.status.phase}{"\n"}'
kubectl -n app get cluster app-db -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")].status}{"\n"}'
make etcd-offsite-backup
```

*Expected* (repeat the reads until the backups end): the database backup `completed`, the Velero backup `Completed`, `True`, and
the etcd copy `is off site`.

**7. Revoke the old token** in the Cloudflare dashboard, only now. Then check once more that archiving and the location still work:

```
kubectl -n app get cluster app-db -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")].status}{"\n"}'
kubectl -n velero get backupstoragelocations.velero.io r2
```

*Expected:* `True`, and `Available`. Both are checked at intervals, so look again after a few minutes.

## The app

The template app is the Application `app` (project `apps`), at `https://app.orrery.test` (10.231.0.210). `make ca-export` writes the CA certificates that count; every request names it and the address, because `app.orrery.test` has no DNS entry:

```
make ca-export
curl --cacert ~/.local/state/orrery/local/orrery-ca.crt --resolve app.orrery.test:443:10.231.0.210 https://app.orrery.test/api/v1/health
curl --cacert ~/.local/state/orrery/local/orrery-ca.crt --resolve app.orrery.test:443:10.231.0.210 -X POST -H 'content-type: application/json' -d '{"name":"smoke","description":"orrery"}' https://app.orrery.test/api/v1/items
curl --cacert ~/.local/state/orrery/local/orrery-ca.crt --resolve app.orrery.test:443:10.231.0.210 -i https://app.orrery.test/api/v1/items
```

The `-i` shows `x-request-id`. Its logs and trace:

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n app logs deploy/app-your-service-name-backend | grep <request id>
```

The line is JSON with a `trace_id`. In Grafana (port-forward of section "Monitoring" in [end-to-end.md](end-to-end.md)), Loki: `{k8s_namespace_name="app"} |= "<request id>"`; Tempo: search by that trace ID. Metrics: the target `app-your-service-name-backend` on the Prometheus targets page.

**Upgrade.** A chart does not start the images of another major, so the chart and both digests change in one commit. **Never change a value file that the old chart reads too:** Argo CD can render the old Application with the new commit's files. Put what the new release needs (digests, new keys) in a value file of its own (`gitops/values/app-chart-8.yaml` is the one for 8.0.0), commit it first, and let the chart's commit change only `targetRevision`, the chart's name and the list of value files in `gitops/apps/templates/app.yaml`. The release needs its attestor in `gitops/policies/app-images.yaml` first. Both are signed: `make addons-lock` (and remove the old line of `addons/charts.lock`), `make addons-verify`, `make gitops-lint`. Read the template's changelog ("When adopting") and compare the rendered objects: a changed name or selector of a Deployment, or anything with data replaced or removed, stops the upgrade. Before the merge: a fresh database backup. After it, Argo CD syncs. From 4.5.2 to 8.0.0, an old backend container that restarts during the update crash-loops (`No module named 'app'`: it reads the new ConfigMap) until the rollout removes it; do not delete or restart Pods by hand then. The way back is a revert of the chart's commit alone (`app.yaml` and the lock line); the new value file stays.

### The request probe, and draining a node safely

`make probe-run DURATION_SECONDS=300` sends five requests a second through the Gateway (alternating `/api/v1/health` and `/`) and prints one line per second, `✓ HH:MM:SS 5/5` or `✗ HH:MM:SS 3/5 (000 ×1, 503 ×1: curl 28 ×1)`, then a result line with the totals, the count per code and the longest run of failed seconds (the window). After the colon, a failed second shows curl's exit code for each `000` request: 7 connect failed, 28 timeout, 52 empty reply, 56 receive failure. It exits 1 on any failure and changes nothing in the cluster. It needs `make ca-export` first. `PROBE_HOST`, `PROBE_ADDR` and `PROBE_CACERT` override its defaults.

To drain a node with the probe running (every node is a control plane that runs workloads; the node that holds the database
primary is in `kubectl cnpg status app-db -n app`):

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig drain <node> --ignore-daemonsets --delete-emptydir-data --timeout=10m
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig uncordon <node>
```

CloudNativePG switches the primary over by itself when its node is cordoned. Expect failed seconds in the probe. The measurements
in [records/app-disruption.md](../../records/app-disruption.md) are from the time of two workers; where the evicted Pods go on three
control planes is not measured there. For a restart of one node, `make nodes-reboot` moves the primary off first
([Reboot a node](#reboot-a-node)).

### The database write loop, and checking that no acknowledged write was lost

The probe sees what users see. To see what the database itself acknowledged, use the writer. It is a Pod in `app` that runs in the Cluster's own image, connects to `app-db-rw` with the bootstrap credentials through `secretKeyRef` (never printed), and starts one insert every 200 ms (an open loop: a slow insert never delays the next). A write is acknowledged only once its `psql` returned success, so every acknowledged row was committed.

```
cd ~/Documents/projects/k8s/repo/orrery
make writer-run DURATION_SECONDS=300 AVOID_NODES=<node>
make writer-check ACKS_FILE=<the .acks file the writer printed>
```

`AVOID_NODES` (comma separated) keeps the writer off a node you are about to stop (a node affinity `NotIn`); leave it out otherwise.

*Expected:*

- **While it runs:** one line per second, `✓ HH:MM:SS 5/5`, or `✗ HH:MM:SS 3/5` for a second in which some inserts failed (local time). The writer reconnects to its log if the stream breaks, and dedupes the lines it has already seen.
- **At the end:** a result line with the acknowledged and failed counts and the longest failed run, then `acknowledged numbers: …/writer-<run>.acks` (`~/.local/state/orrery/local/drills/`, mode 600). The Pod is deleted.
- **From `writer-verify`:** `✓ all N acknowledged writes are in the table`. It reads `writer_drill` on the current primary through `kubectl exec` (never `kubectl cnpg psql`, which runs a plain `kubectl exec` that ignores `--kubeconfig` and reaches the default cluster). It exits 1 if any acknowledged write is missing.

`make writer-run` exits 1 when any second failed, which is expected during a drill. It stops at once with the reason when its Pod cannot start: the waiting reason, its message and the last 3 events. The table `writer_drill (run, n, at)` keeps one row per insert; it is small (300 s is 1500 rows) and drill-only.

## Upgrade Talos

Rolls every node to a new Talos version, one at a time, drained, with the app serving. Before it touches anything it refuses (✗, nothing changed) when a node is NotReady, an etcd member is unhealthy, an Argo CD Application is not Healthy, or VERSION is a downgrade or more than one minor ahead. Run `make capacity-check` first: a ✗ there means a drained node would leave Pods Pending.

```
cd ~/Documents/projects/k8s/repo/orrery
make probe-run DURATION_SECONDS=1200 &              # in a second terminal: the app's view, five requests a second
make talos-upgrade TO_VERSION=v1.14.7
```

Every output line of `make talos-upgrade` and `make k8s-upgrade`, stdout and stderr, starts with the UTC time (`HH:MM:SSZ `), so a log shows how long each step took.

For each node, in the order of the address plan, the maintenance order (move what users depend on off the node before draining it; [records/0003-upgrades.md](../../records/0003-upgrades.md), U1): if the node holds the database primary, `kubectl cnpg promote` a ready instance on another node and wait until it is the primary, `app-db-rw` points at it and the Cluster is healthy; label the node `orrery.lab/maintenance` (the L2 policy excludes it) and wait, at most 30 s, until another node holds the Gateway's L2 lease; drain; `talosctl upgrade --wait` to the installer image of the same schematic (`image/schematic.id`); wait for Ready, etcd healthy and the new version; uncordon; remove the label. A node already at VERSION is skipped, so a re-run after a failure resumes; an error that names a node left cordoned is cleared by re-running, or `kubectl uncordon NODE`. If it names the label left on a node, re-running clears it at the end, or clear it: `kubectl label node NODE orrery.lab/maintenance-`. A ✗ that says the L2 lease is still held 30 s after the label means the policy (`gitops/cilium-config/l2-policy.yaml`) does not exclude the label, or Cilium did not give the lease up: nothing was drained.

About 4 s of 503 is expected at each planned database primary switchover, before a node is drained (measured in phase C2).

*Expected:* ends `✓ every node runs Talos v1.14.7`. The probe shows at most 10 seconds of ✗ for the node that held the primary and none for the others. After it, bring the pin in line (`image/talos-version`), so `make up` does not report the nodes as older than the pin (see [troubleshooting](troubleshooting.md#a-node-runs-an-older-talos-than-the-pin)). To start a lab one patch behind on purpose (to practise this), `make up UPGRADE_START=1` builds from `image/upgrade-start/`.

## Upgrade Kubernetes

```
cd ~/Documents/projects/k8s/repo/orrery
make k8s-upgrade TO_VERSION=v1.36.7
```

It prints the plan (`talosctl upgrade-k8s --dry-run`), asks, then upgrades the control plane components, the kubelets and the bootstrap manifests. The API stays up (three control planes behind the VIP); the app sees no failed request. One minor at a time. It skips a cluster already at VERSION. The same command (`talosctl upgrade-k8s --from V --to V`) is how a changed Cilium manifest reaches a running cluster: see [build.md](build.md#6-the-network-cilium-comes-with-make-up).

*Expected:* ends `✓ every node runs Kubernetes v1.36.7`, the probe 0 s of ✗.

**Watch the probe for the L2 lease.** The Gateway's address is announced by one node with a Cilium L2 lease of 5 s, a renew deadline of 3 s and a retry of 1 s (`addons/cilium/values.yaml`). The API restarts for about 8 s during this upgrade, which is longer than the 3 s deadline, so the lease can drop and the address can move node for about 5 s. That was a deliberate trade for a faster failover after a node loss ([records/0007-dead-nodes.md](../../records/0007-dead-nodes.md)). Keep `make probe-run DURATION_SECONDS=1200` running through the upgrade and note any failed seconds: the first measurement (a same-version run) showed 1 failed second, during the Cilium rollout. If the probe shows a gap here, set the lease back to 15 s / 10 s / 2 s, or to a middle value, and run `make cilium-render`.

## One-time: CoreDNS moved to Argo CD (done on 2026-12-10)

Done on this lab on 2026-12-10, when CoreDNS moved from Talos's bootstrap manifests to `gitops/coredns/`; a cluster built after
that date needs nothing. A cluster built before: see the two
troubleshooting entries [PodDisruptionBudget](troubleshooting.md#argo-cd-comparisonerror-minavailable-and-maxunavailable-cannot-be-both-set) and
[Pruned objects](troubleshooting.md#talosctl-upgrade-k8s---dry-run-lists-pruned-objects-for-coredns).

## Reboot a node

Reboot a node only this way. It follows the maintenance order of the Talos upgrade: switches the database primary over explicitly when the node holds it, hands the Gateway's L2 announcement to another node (the label `orrery.lab/maintenance`), drains the node, reboots it, waits until it is Ready and etcd is healthy, uncordons it and removes the label. The same pre-checks as a Talos upgrade apply: it refuses (✗, nothing changed) when a node is NotReady, an etcd member is unhealthy or an Application is not Healthy.

```
cd ~/Documents/projects/k8s/repo/orrery
make nodes-reboot NODE=orrery-cp1
```

*Expected:* ends with `✓ orrery-cp1 is rebooted and back in the cluster`. The probe window is at most 10 s for the node holding the primary and 0 s for any other. If the run stops after the drain, the error names the node left cordoned: re-run the same command, or `kubectl uncordon NODE`.

A bare `talosctl reboot` is not a planned reboot: nothing is drained and the primary is still on the node. It is the drill for an unplanned reboot (a power cut), nothing more.

## Capacity: do the requests fit with one node down

Read-only. Run it after any change of a request or a limit, and before a planned reboot or upgrade. It prints, per node, the allocatable memory, the summed requests of its Pods and the working set its containers really use, then two checks: every request still fits on the other two nodes with any one node down (DaemonSet and static Pods stay with their node), and every container, at any size, asks for at least the p95 of its working set (a memory request far above the highest p95 of its workload, or a CPU p95 above the CPU request, only warns) (read from Prometheus over the container's life, at most 24 h; a container with under 1 h of history is shown as – and not judged).

```
cd ~/Documents/projects/k8s/repo/orrery
make capacity-check
```

*Expected:* three `✓ all requests fit with orrery-cpN down` lines and `✓ requests cover the p95 of use`. A `✗ all requests fit` line means a node failure would leave Pods Pending: lower a request that is too high, or give the nodes more memory (`memory_mib` in `nodes.json`, then rebuild). A `warning:` line names a workload (namespace, owner, container; static Pods group across nodes) whose memory request is above 1.5 x the highest p95 among its replicas and at least 64 MiB above it, or a container whose CPU p95 is above its CPU request (CPU never fails). A warning does not fail, and a request is lowered only from a window of at least a day that includes an upgrade or a rebuild, as a deliberate change (a short history understates Prometheus and Loki, which fill up over hours). A configuration change that removes an allocation (for example Cilium's BPF map sizing) re-baselines the request from a fresh measurement of at least 1 h; that is not a lowering. After a rebuild the 24 h window includes the build itself; a raise from it is kept (it is real use at every rebuild and upgrade). A restarted container or a Pod re-created under the same name shows as several series; the check takes the highest. A `✗ requests cover the p95 of use` line means an RSS p95 (the memory in use that the kernel cannot reclaim) above the request; it names the container: change its request in the chart values (or, for the control plane Pods, in `talos/patches/controlplane.yaml`) to 1.1 x the RSS p95 (CPU: 1.1 x the p95 of its CPU use), rounded up to 16 MiB (CPU: 5 m). The working set counts active page cache, which the kernel reclaims and charges to the first Pod that read the file, so a working set above the request with the RSS below it is only a `warning:` (the kubelet ranks Pods for eviction by working set against request; see [troubleshooting](troubleshooting.md#capacity-a-containers-working-set-is-over-its-request-but-its-memory-in-use-is-not)). A container with no RSS series is judged on its working set. Prometheus's request covers its working set (its cache is its TSDB). A component whose Pods cannot carry a request (the Longhorn instance manager, 320 MiB per node) is listed in `capacity/unrequested.tsv` with its measured use and the reason: the fit counts the allowance for every surviving node and the use check shows it as a ✓ with the reason, or a ✗ if it uses more than the allowance. Add a line there, never a request you cannot set. `make gitops-lint` also fails a long-running container of the rendered charts without a memory request (allowlist `capacity/no-memory-request.tsv`) or without a CPU request (`capacity/no-cpu-request.tsv`); each allowlist line names the kind, workload, container and the reason, and `--strict` fails a line that matches no container.

## Memory limits: how they were set and how to re-measure

Every container the render flags under kubescape's C-0271 has a memory limit, so one runaway cannot take a node's memory. Some have none: the Longhorn chart (1.13.0) has no value for the `pre-pull-share-manager-image` container of `longhorn-manager`, the driver deployer and its init container, the UI, and the post-upgrade and uninstall Jobs, and `longhorn-manager` itself has none by decision (an OOM kill disrupts every volume on its node); they are listed in `gitops/kubescape-exceptions.json` with the reason.

**Rule.** Limit = the peak working set x 1.5, rounded up to a multiple of 64 MiB, at least 64 MiB. The stores and caches that grow with data (Prometheus, Loki, Tempo, the OpenTelemetry collector, Grafana, the Argo CD application controller and repo server) get x 2: their peak depends on how long they have run, so a short history understates it. A limit is never below the container's request. A container with no measured peak (a Job, a test Pod) gets the chart's default limit, else 256 MiB.

**Re-measure.** The metrics API is not installed, so Prometheus is the source: the highest working set of every container over 7 days, in MiB, largest first.

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get --raw '/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:http-web/proxy/api/v1/query?query=max_over_time(container_memory_working_set_bytes%7Bcontainer!%3D%22%22,container!%3D%22POD%22%7D%5B7d%5D)' | jq -r '.data.result[] | [.metric.namespace, .metric.container, (.value[1] | tonumber / 1048576 | floor)] | @tsv' | sort -k3 -n -r | head -30
```

*Expected:* lines of `namespace`, `container` and the peak in MiB, for example `monitoring prometheus 1769`. A history shorter than a day or two (a fresh build) understates the peaks: wait before changing a limit.

**An `OOMKilled` container** means its limit is below a real peak: raise the limit from a new peak with the rule above (and the request with it if the limit would end below it), in the chart values, push, and run `make capacity-check` ([troubleshooting](troubleshooting.md#a-pod-is-oomkilled-after-the-memory-limits-were-set)).

## Measure the host's budget

Read-only. How much of the laptop the three VMs may have, from a measurement: `host.sh watch` samples the host every 5 s while the lab runs (the VMs' resident memory, MemAvailable, swap, memory and CPU pressure, the scratch space, the load), and `host.sh report` turns the samples into a number. Run the watch through a whole `make up`, `make gitops-up`, the upgrades and an idle hour.

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/host.sh watch & echo $!            # prints the file, then the PID of the watch: write the PID down
# ... make up, make gitops-up, make talos-upgrade, make k8s-upgrade, one idle hour ...
kill <that PID>                            # SIGTERM: the file is complete
make host-report WATCH_FILE=~/.local/state/orrery/local/host/watch-<date>-<time>.tsv
```

`make host-watch` runs the same in the foreground (Ctrl-C ends it). Never `pkill` it: kill the one PID you wrote down. `MARGIN=<GiB>` on `host-report` replaces the default margin.

*Expected:* the report prints the duration and the sample count, then:

- **lowest MemAvailable** and when: the moment the host came closest to running out; **peak used** is RAM minus MemAvailable at its worst.
- **peak VM RSS sum** and each VM's peak: what QEMU holds in RAM for the guests.
- **host's own peak**: the most, in any one sample, of used minus the VMs minus the scratch that sits in RAM (the desktop, the browser, the page cache that cannot be dropped).
- **scratch reserve**: when the scratch filesystem (`/tmp`, or `ORRERY_HOST_TMP_DIR`) is a tmpfs it lives in RAM or swap, so its peak use is reserved separately; otherwise it is 0 (`scratch not RAM-backed`). `--scratch-gib N` (`SCRATCH_GIB=N` on `make host-report`) sets the reserve instead, for example a planned cap, and the report says so.
- **swap-in** and **swap-out**: MiB in total and the highest 60 s average in MiB/s (4 KiB pages). Swap-out of cold pages is normal; swap-in is the host waiting for its memory back.
- **memory pressure** some and full, **cpu pressure** some: the highest 10 s average, the share of time tasks stalled (`/proc/pressure`).
- **VM budget = RAM - host peak - scratch reserve - margin**, then divided by 3 nodes. The scratch is taken out of the host peak and reserved on its own because it can peak at a different time from the rest of the host's use, and counting it in both would take it twice. The margin defaults to 10 % of RAM rounded up to a whole GiB. The node size is chosen from this number.

Checks: `✗ no sustained swap-in` when swap-in averages above 1 MiB/s over any 60 s; `✗ no full memory pressure` when `full` is above 1 % over any 10 s; a `warning:` when memory `some` is above 10 % over any 10 s. A ✗ means the VMs were too big for the laptop during that run: the budget is not safe, lower the node memory and measure again. A file with fewer than 2 samples is refused: let the watch run longer. The host peak is only as good as the period measured: measure over a normal working session (browser, editor, builds), not an idle one, or the budget will be too generous.

## Add a node, remove a node, make a node bigger

The nodes file lists the nodes that exist (name, role, vCPU, memory, disks); the MAC and IP of every slot (three control planes and two workers) are in the address plan `network/hosts.json`, so a nodes file can add or drop a node without touching the network. A node whose name is not in the plan is refused with its name. See [records/0002-three-control-planes.md](../../records/0002-three-control-planes.md) for a run with every number.

**Add a node.** Copy `nodes.json` to a file outside the repository, add the node, and build from it:

```
cd ~/Documents/projects/k8s/repo/orrery
free -g
ORRERY_YES=1 make up NODES_FILE=/path/to/nodes-with-the-new-one.json
.tools/bin/talosctl --talosconfig "${HOME}/.local/state/orrery/local/talosconfig" -n 10.231.0.11 -e 10.231.0.11 etcd members
```

*Expected:* the preflight counts only the nodes not yet running (4 GiB plus the new node's memory); the guard prints `✓ no network replace under running VMs`; the plan summary is `Plan: 3 to add, 0 to change, 0 to destroy.` (a disk, a data disk and a domain); `etcd members` lists the new control plane by its `orrery-` hostname; probe window 0 s. If the guard refuses, the plan would replace the network: stop and read it.

**Remove a node.** First take it out of the cluster, then remove its VM:

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/nodes.sh remove orrery-cp3
ORRERY_YES=1 make up NODES_FILE=/path/to/nodes-without-it.json
```

`nodes.sh remove` refuses (✗, nothing changed) when the node is the last etcd member, another etcd member is unhealthy, or another Node is NotReady. It cordons, switches the database primary if the node holds it and destroys the node's instance (CloudNativePG rebuilds it on another node), evicts Longhorn's replicas and waits, drains, makes a control plane leave etcd (`talosctl reset --graceful`) and deletes the Node. A node holding the primary takes about five minutes and the probe shows a window of about 6 s.

It is for **planned** removals only. A machine that is already gone follows [Recover a lost node (unplanned)](#recover-a-lost-node-unplanned).

**Make a node bigger.** Change `memory_mib` in a copy of the nodes file and `make machines-up NODES_FILE=<file>`: libvirt changes the domain in place and the VM restarts (about 100 s for one node, a 4 s probe window with the other two holding quorum). Do one node at a time, and only when the other two are Ready.

## Recover a lost node (unplanned)

A node whose machine is gone (power cut, dead disks) and is not coming back as it was. **`scripts/nodes.sh remove` is for planned removals only**: it drains and evicts through a live node, and it refuses when another Node is NotReady. This procedure was run three times (records: [0009-lost-storage-node.md](../../records/0009-lost-storage-node.md)); the last run took 15 min 19 s from the power cut to everything healthy, the node returning with empty disks. The commands below assume a control plane was lost and the node is rebuilt with the same name. Set the shell variables once, and replace each `<...>`: `<node>` (the lost node's name, as `kubectl get nodes` shows it), `<healthy cp IP>` (the IP of a control plane that is up, from `network/hosts.json`), `<N>` (the number the lost database instance ends with: the `app-db-<N>` Pod), `<node IP>` (the lost node's IP).

```
cd ~/Documents/projects/k8s/repo/orrery
K=~/.local/state/orrery/local/kubeconfig
T=~/.local/state/orrery/local/talosconfig
```

**1. Confirm the machine is off.** Warning: the taint in step 3 makes Kubernetes delete the node's Pods and force-detach their volumes. Run it only when the machine is confirmed powered off, and never for a network partition: a node that is only unreachable may still be running its Pods, and a second writer on one volume corrupts it. Ask the hypervisor:

```
scripts/virt.sh domstate <node>
```

*Expected:* `shut off`. Anything else: stop here.

**2. Remove the lost etcd member** through a healthy control plane (skip it for a worker):

```
.tools/bin/talosctl --talosconfig "$T" -n <healthy cp IP> -e <healthy cp IP> etcd members
.tools/bin/talosctl --talosconfig "$T" -n <healthy cp IP> -e <healthy cp IP> etcd remove-member <member id>
```

*Expected:* the member whose hostname is `<node>` is listed first (its ID is in the second column); after the removal two members remain.

**3. Taint the Node out of service** and wait until no VolumeAttachment names it. Without this, Pods with Longhorn volumes wait about 6 minutes to detach ([troubleshooting](troubleshooting.md#pods-with-longhorn-volumes-stay-containercreating-after-a-node-is-lost-waiting-for-detach)):

```
kubectl --kubeconfig "$K" taint node <node> node.kubernetes.io/out-of-service=nodeshutdown:NoExecute --overwrite
kubectl --kubeconfig "$K" get volumeattachments.storage.k8s.io -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName | grep <node>
```

*Expected:* the second command prints nothing within about 10 s (repeat it). DaemonSet Pods stay on the Node until step 5; they tolerate the taint.

**4. Destroy the lost database instance** and wait for two streaming instances (CloudNativePG builds a new one on another node from the primary, 40 to 100 s). If the lost node held the primary, wait for the new primary first (`kubectl --kubeconfig "$K" -n app get clusters.postgresql.cnpg.io app-db`):

```
kubectl cnpg destroy app-db <N> -n app --kubeconfig "$K"
kubectl --kubeconfig "$K" -n app get clusters.postgresql.cnpg.io app-db -o jsonpath='{.status.phase} ready={.status.readyInstances}/{.status.instances} primary={.status.currentPrimary}{"\n"}'
PRIMARY=$(kubectl --kubeconfig "$K" -n app get clusters.postgresql.cnpg.io app-db -o jsonpath='{.status.currentPrimary}')
kubectl --kubeconfig "$K" -n app exec "$PRIMARY" -c postgres -- psql -qAtX -c "select count(*) from pg_stat_replication where state='streaming'"
```

*Expected:* `ready=2/2`, and `1` streaming standby.

**5. Delete the Node object.** Longhorn refuses to delete its own node object while this one exists ([troubleshooting](troubleshooting.md#longhorn-refuses-to-delete-the-node-of-a-lost-machine)):

```
kubectl --kubeconfig "$K" delete node <node> --wait=true --timeout=120s
```

**6. Clean Longhorn.** In this order: delete the node's failed replicas, stop scheduling on it, delete the Longhorn node:

```
for r in $(kubectl --kubeconfig "$K" -n longhorn-system get replicas.longhorn.io -o json | jq -r --arg n "<node>" '.items[] | select(.spec.nodeID==$n) | .metadata.name'); do
  kubectl --kubeconfig "$K" -n longhorn-system delete replicas.longhorn.io "$r" --wait=false
done
kubectl --kubeconfig "$K" -n longhorn-system patch nodes.longhorn.io <node> --type merge -p '{"spec":{"allowScheduling":false}}'
kubectl --kubeconfig "$K" -n longhorn-system delete nodes.longhorn.io <node> --wait=false
kubectl --kubeconfig "$K" -n longhorn-system get nodes.longhorn.io
kubectl --kubeconfig "$K" -n longhorn-system get volumes.longhorn.io -o custom-columns=NAME:.metadata.name,STATE:.status.state,ROBUSTNESS:.status.robustness
```

*Expected:* `<node>` is gone from the Longhorn nodes (repeat the delete after a few seconds if it was refused); the two-replica volumes are `degraded` and then `healthy` again in under a minute.

**7. Plan the replacement of both volumes** (the system disk and the data disk, both lost), and read the saved plan before applying it:

```
TF_VAR_image_file="$(scripts/image.sh)" scripts/tofu.sh machines plan -replace='libvirt_volume.node["<node>"]' -replace='libvirt_volume.data["<node>"]' -out="${HOME}/.local/state/orrery/local/machines.tfplan"
scripts/tofu.sh machines show "${HOME}/.local/state/orrery/local/machines.tfplan"
```

*The plan must contain only* the update of `<node>`'s libvirt domain (it uses the volumes' paths) and the replacement of its two volumes. Any other node, a network, a pool or an image in the plan: stop and read it. Then apply the saved plan:

```
TF_VAR_image_file="$(scripts/image.sh)" scripts/tofu.sh machines apply "${HOME}/.local/state/orrery/local/machines.tfplan"
rm -f "${HOME}/.local/state/orrery/local/machines.tfplan"
```

**8. Start the machine** so it takes the fresh disks (a running VM keeps its old ones, [a replaced system disk changed nothing](troubleshooting.md#a-replaced-system-disk-changed-nothing)), and wait for Talos maintenance mode:

```
scripts/virt.sh destroy <node>
scripts/virt.sh start <node>
until .tools/bin/talosctl --talosconfig "$T" -n <node IP> -e <node IP> version --insecure >/dev/null 2>&1; do sleep 4; done
```

**9. Plan the node's Talos configuration** and read it:

```
scripts/tofu.sh talos plan -replace='talos_machine_configuration_apply.this["<node>"]' -out="${HOME}/.local/state/orrery/local/talos.tfplan"
scripts/tofu.sh talos show "${HOME}/.local/state/orrery/local/talos.tfplan"
```

*The plan must contain only* `talos_machine_configuration_apply.this["<node>"]` (replaced). **Never `talos_machine_bootstrap`** (it would start a new etcd) and never `talos_machine_secrets`: stop if either appears. Then apply:

```
scripts/tofu.sh talos apply "${HOME}/.local/state/orrery/local/talos.tfplan"
rm -f "${HOME}/.local/state/orrery/local/talos.tfplan"
```

**10. Wait until everything is healthy:** three voting etcd members, the Node Ready, a schedulable Longhorn disk on it, and every Application Synced and Healthy (about 2.5 minutes after the VM start):

```
.tools/bin/talosctl --talosconfig "$T" -n <healthy cp IP> -e <healthy cp IP> etcd members
kubectl --kubeconfig "$K" get nodes
kubectl --kubeconfig "$K" -n longhorn-system get nodes.longhorn.io <node> -o jsonpath='{range .status.diskStatus.*}{.conditions[?(@.type=="Schedulable")].status}{"\n"}{end}'
make gitops-status
kubectl --kubeconfig "$K" -n app get clusters.postgresql.cnpg.io app-db
```

*Expected:* three members, none a learner; three Nodes `Ready`; `True` for the disk; every Application `Synced` and `Healthy`; the Cluster `Cluster in healthy state` with 2 of 2 instances ready.

**11. Rebalance the spread Deployments.** Nothing moves Pods back when a node rejoins, so CoreDNS and the others can sit two on one node and none on the rejoined one ([troubleshooting](troubleshooting.md#sporadic-failed-connections-or-dns-timeouts-after-a-node-loss)). List the Deployments with a hostname spread and their Pods per node:

```
kubectl --kubeconfig "$K" get deployments.apps -A -o json | jq -r '.items[] | select(any(.spec.template.spec.topologySpreadConstraints[]?; .topologyKey=="kubernetes.io/hostname")) | "\(.metadata.namespace) \(.metadata.name)"' | while read -r ns d; do
  sel=$(kubectl --kubeconfig "$K" -n "$ns" get deployments.apps "$d" -o json | jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")')
  echo "== $ns/$d"; kubectl --kubeconfig "$K" -n "$ns" get pods -l "$sel" -o custom-columns=NODE:.spec.nodeName --no-headers | sort | uniq -c
done
```

*Expected:* each Deployment's Pods spread so that no node holds more than one Pod more than another (`maxSkew: 1`). For one that is skewed (2 on one node, 0 on another), delete one Pod on the overloaded node and wait for the rollout; the PodDisruptionBudgets keep the rest serving. Do one Deployment at a time:

```
kubectl --kubeconfig "$K" -n <namespace> get pods -l <selector> -o wide
kubectl --kubeconfig "$K" -n <namespace> delete pod <a Pod on the overloaded node>
kubectl --kubeconfig "$K" -n <namespace> rollout status deployment/<name> --timeout=120s
```

*Expected* (run 3): coredns back to 1/1/1 and Ready in 7 s, `kyverno-admission-controller` in 36 s. The Argo CD apps `kyverno` and `root` show Progressing for a moment, then green.

## Run a dead-node drill

Powers one control-plane node off without warning (`virt.sh destroy`, like a power cut), with the request probe and the database writer running, and measures what recovers by itself. The results of the first six drills are in [records/0007-dead-nodes.md](../../records/0007-dead-nodes.md). Only for this lab: it stops a node on purpose. Set the shell variables once:

```
cd ~/Documents/projects/k8s/repo/orrery
K=~/.local/state/orrery/local/kubeconfig
T=~/.local/state/orrery/local/talosconfig
CPS=10.231.0.11,10.231.0.12,10.231.0.13
mkdir -p ~/.local/state/orrery/local/drills
```

**1. Preflight.** Three nodes Ready, every Application Synced and Healthy, three etcd members, no learner:

```
kubectl --kubeconfig "$K" get nodes
make gitops-status
.tools/bin/talosctl --talosconfig "$T" -n 10.231.0.11 etcd members
```

*Expected:* three `Ready` nodes, every Application `Synced Healthy`, three members and `LEARNER false` for each. If anything else shows, stop and fix it first: a drill on a cluster that is already unhealthy proves nothing.

**2. Who holds what.** Read these five, to choose the target and to read the results afterwards. Each shows a node name, or its IP for the VIP:

```
kubectl --kubeconfig "$K" -n app get pods -l cnpg.io/cluster=app-db -L cnpg.io/instanceRole -o wide
.tools/bin/talosctl --talosconfig "$T" -n "$CPS" get addresses | grep '10.231.0.39/32'
kubectl --kubeconfig "$K" -n kube-system get lease cilium-l2announce-gateway-system.cilium-gateway-orrery-gateway -o jsonpath='{.spec.holderIdentity}{"\n"}'
kubectl --kubeconfig "$K" -n kube-system get lease kube-controller-manager kube-scheduler -o custom-columns=NAME:.metadata.name,HOLDER:.spec.holderIdentity
.tools/bin/talosctl --talosconfig "$T" -n "$CPS" etcd status
```

*Expected:*

- the first command lists the two `app-db` Pods with the role `primary` or `replica` and their nodes;
- the second prints one line, from the node that holds the VIP, ending `ens3/10.231.0.39/32`;
- the third prints the L2 lease's holder, such as `orrery-cp1`;
- the fourth prints the two leaders as `orrery-cpN_<id>`;
- the fifth lists three members; the etcd leader is the row whose `MEMBER` equals its `LEADER`.

**3. Choose the target.**

| Drill | Target | Why |
|---|---|---|
| A | the node of the database primary | the database must fail over by itself; pass mark: recovery within 90 s |
| B | the node of the VIP (and not the primary) | the API through the VIP, the controller-manager takeover; pass marks: the API within 60 s, etcd quorum |
| B3 | the node of the L2 lease (and not the primary) | the Gateway's address must move |

The writer must not run on the target (`AVOID_NODES`). If the primary is on the node you want to kill for B or B3, switch it over first, with the probe and the writer running; it costs about 5 s of 503 and no write:

```
KUBECONFIG="$K" .tools/bin/kubectl-cnpg promote app-db <the replica's name, such as app-db-1> -n app
```

*Expected:* the plugin prints that it promoted the instance; within 15 s `kubectl --kubeconfig "$K" -n app get cluster app-db` shows `Cluster in healthy state` with 2 ready instances. Choose a target that holds as many as possible of the VIP, the L2 lease and the leaders (B3) or deliberately a node that holds only some (B2: the VIP and the controller-manager, not the L2 lease).

**4. Start the recorders** (probe, writer, and a loop of reads with a UTC stamp, each in the background or in its own terminal), then wait 60 s and check that all lines are `✓`:

```
make probe-run DURATION_SECONDS=1200 > ~/.local/state/orrery/local/drills/probe.txt 2>&1 &
make writer-run DURATION_SECONDS=1200 AVOID_NODES=orrery-cp3 > ~/.local/state/orrery/local/drills/writer.txt 2>&1 &
sleep 60
tail -n 3 ~/.local/state/orrery/local/drills/probe.txt ~/.local/state/orrery/local/drills/writer.txt
```

*Expected:* both files end with `✓ HH:MM:SS 5/5` lines (local time). The writer prints `the writer runs on orrery-cpN` and the path of its `.acks` file at its start; note the path.

A loop for the timeline (nodes, the `app` Pods and the Cluster), through the VIP, which stops answering during a VIP drill (see the next section for the sampler that survives it):

```
while true; do date -u +%T; kubectl --kubeconfig "$K" get nodes --no-headers --request-timeout=2s; kubectl --kubeconfig "$K" -n app get cluster app-db -o jsonpath='{.status.currentPrimary} {.status.readyInstances}{"\n"}' --request-timeout=2s; sleep 2; done > ~/.local/state/orrery/local/drills/timeline.txt 2>&1 &
```

And the API watcher (the VIP's outage):

```
while true; do printf '%s ' "$(date -u +%T.%N)"; kubectl --kubeconfig "$K" get --raw /readyz --request-timeout=2s 2>&1 | head -c 80; echo; sleep 1; done > ~/.local/state/orrery/local/drills/api.txt &
```

*Expected:* `api.txt` lines end `ok` while the API answers. Note the PIDs (`jobs -p`).

**5. T0: power the node off.**

```
date -u +%T.%N; scripts/virt.sh destroy orrery-cp3
```

*Expected:* the UTC time (T0) and `Domain 'orrery-cp3' destroyed`. Watch the probe and the writer. Drill A should recover by itself within about 90 s; a drill B shows the API failing for about a minute (see [The VIP does not answer after a node loss](#the-vip-does-not-answer-after-a-node-loss)).

**6. Start the node** after about 5 min (the 300 s `unreachable` toleration expires 5 min after NotReady and deletes the stateless Pods on the dead node; starting earlier avoids that, starting later shows it):

```
date -u +%T.%N; scripts/virt.sh start orrery-cp3
```

*Expected:* the node is Ready about 18 s later, the database is back to 2 instances (`readyInstances 2`) about 1 to 2 min after that, and every Longhorn volume is attached and healthy.

**7. Verify and stop.** After the writer has ended (about 20 min, or stop it by its PID), count the writes the database lacks, then stop the other loops and run the checks:

```
make writer-check ACKS_FILE=<the .acks path from the writer>
kill $(jobs -p)
kubectl --kubeconfig "$K" get nodes
make gitops-status
.tools/bin/talosctl --talosconfig "$T" -n 10.231.0.11 etcd members
```

*Expected:* `✓ all N acknowledged writes are in the table`, three `Ready` nodes, every Application `Synced Healthy`, three etcd members. The probe's and the writer's result lines give the failed seconds. Read the times from the timeline, the leases (`acquireTime`) and `kubectl -n kube-system get events`.

## The VIP does not answer after a node loss

**Symptom.** After a control-plane node dies, `kubectl` through the kubeconfig (server `https://10.231.0.39:6443`, the VIP) times out for up to about a minute, and `talosctl` calls that depend on etcd or the API are slow. The measured outages were 53 s, 62 s and 62 s.

**Why.** The Talos VIP is a lease in etcd with a 60 s session TTL, so after a crash the surviving nodes wait for the dead node's lease to expire. Nothing can shorten it. The other nodes' own addresses answer at once: the in-cluster clients reach the API through KubePrism on each node, not through the VIP. See [records/0007-dead-nodes.md](../../records/0007-dead-nodes.md).

**Reach the API through a surviving node.** `talosctl` first: the talosconfig's endpoints are the three node IPs, never the VIP, so it already works. Give it a survivor with `-e` and `-n` (here cp2, 10.231.0.12, when cp1 is down):

```
cd ~/Documents/projects/k8s/repo/orrery
.tools/bin/talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -e 10.231.0.12 -n 10.231.0.12 etcd members
```

*Expected:* the three members (the dead node's is still listed); the call answers while the VIP is down.

`kubectl` needs a copy of the kubeconfig whose server is the survivor. The copy is a credential: it lives in `$XDG_RUNTIME_DIR` (memory only), has mode 600, is never printed, and is deleted afterwards:

```
cd ~/Documents/projects/k8s/repo/orrery
S="${XDG_RUNTIME_DIR}/orrery-survivor.kubeconfig"
install -m 600 ~/.local/state/orrery/local/kubeconfig "${S}"
.tools/bin/kubectl --kubeconfig "${S}" config set-cluster "$(.tools/bin/kubectl --kubeconfig "${S}" config view -o jsonpath='{.clusters[0].name}')" --server=https://10.231.0.12:6443
.tools/bin/kubectl --kubeconfig "${S}" get nodes
```

*Expected:* the three nodes; the dead one shows `Ready` for up to about 50 s after its death (until the controller-manager marks it), then `NotReady`. The API server's certificate lists each node's own IP, so no `tls-server-name` is needed (checked on 10.231.0.12: `DNS:orrery-cp2, IP Address:10.231.0.12`, with the VIP and 127.0.0.1). Delete the copy when the VIP answers again:

```
rm -f "${XDG_RUNTIME_DIR}/orrery-survivor.kubeconfig"
```

*Expected:* no output. `ls "${XDG_RUNTIME_DIR}"/orrery-survivor.kubeconfig` finds nothing.

## OVHcloud: talosctl by hand

The nodes have no public address, so run talosctl through the load balancer's listener of the node: `talosctl --talosconfig ~/.local/state/orrery/ovh/talosconfig -e <api>:<5000N> -n <private IP>` (`<api>` is the load balancer's address, `<5000N>` is `50001` for `orrery-ovh-cp1`, `50002` for `cp2`, and so on; the scripts print the address as `<api>`; the talosconfig's endpoints are already the listeners). `-n` may name another node.

Anything you run by hand on ovh that can print an address ends in `| scripts/redact.sh`, which masks your addresses, the project and the account, and shows the load balancer as `<api>` (read [Redaction](scripts.md#redaction) first):

```
talosctl --talosconfig ~/.local/state/orrery/ovh/talosconfig -e <api>:50001 -n <private IP> version 2>&1 | scripts/redact.sh
kubectl --kubeconfig ~/.local/state/orrery/ovh/kubeconfig get nodes -o wide 2>&1 | scripts/redact.sh
ORRERY_ENV=ovh scripts/tofu.sh ovh state list 2>&1 | scripts/redact.sh
```

## OVHcloud: your address changed

The load balancer listeners hold the only copy of the addresses in `OWNER_CIDRS` (`~/.config/orrery/ovh.env`). When your provider gives you a new address, you are locked out until they are updated:

```
ip=$(curl -4 -s https://ifconfig.me); print -r -- "${ip}"
(umask 077; printf 'OWNER_CIDRS=%s/32\n' "${ip}" > ~/.config/orrery/ovh.env)
ORRERY_ENV=ovh make ovh-firewall
```

`ovh-firewall` plans, prints the changed listeners (addresses of resources, never your IP), refuses any other change (a security group rule change is refused too: the nodes have no public rules), asks you to type `yes` and applies exactly that plan. *Expected:* `no changes` when the file already matches the listeners. It does not touch the image or the servers. If you built with `ORRERY_OVH_SECURITY_GROUP_ENABLED=0`, pass the same value: `ORRERY_OVH_SECURITY_GROUP_ENABLED=0 ORRERY_ENV=ovh make ovh-firewall`.

## OVHcloud: reading the cost

Billing is per hour of each resource; the servers, volumes, floating IP and load balancer are the cost, the networks, rules and security groups are free. To read it: OVHcloud control panel, the `orrery` project, **Cost center**, **Estimate of my next invoice** (the running total and the per-resource lines, a day or so behind), and **Consumption history** for past months. The EUR 20 on-demand alert from [the setup](setup.md#7-ovhcloud-the-account-the-project-and-the-two-files-owner-once-step-7) emails you when the estimate passes it. A cost that keeps growing after a teardown means something remains: run `ORRERY_ENV=ovh make ovh-check` ([teardown.md](teardown.md#ovhcloud-teardown-and-the-empty-check)).

## Rehearse a restore of OpenBao

```
make openbao-canary       # once: a random value in OpenBao, only its SHA-256 kept; then take a snapshot
make openbao-rehearsal    # restore the newest off-site snapshot into a throwaway kind cluster, compare, delete
```

What it needs, what it prints and what to note down: [openbao.md](openbao.md#the-quarterly-rehearsal). It does not touch the lab or
`~/.kube/config`.

## Try OpenBao on a throwaway cluster

```
make openbao-trial
```

`scripts/openbao-trial.sh` makes a kind cluster `openbao-trial`, starts three OpenBao replicas (chart 0.30.9) with made-up values, runs the checks and deletes the cluster, also after a failure or Ctrl-C. For `node-loss` the cluster has three workers, one replica on each. It needs docker and the network, and about 6 minutes. It does not touch the lab, `~/.kube/config` or the current context. If a kind cluster named `openbao-trial` or `openbao-trial-restore` exists already, it stops with exit 2 and touches nothing.

One check, or a few (`first-start` always runs, the others need it):

```
scripts/openbao-trial.sh config-job external-secrets
```

*Expected:* one `✓ <check>` line each, then `✓ 9 checks passed` when none is named. A `✗ <check>: <reason>` line names the step that failed, followed by the last lines of that check's output. `-v` also prints each read command.

| Line | What a `✓` means |
|---|---|
| `first-start` | three replicas set themselves up, unsealed, with one cluster ID, and each has a vote (a new replica gets it some 10 s after it joins; its Pod is Ready before that); no token or key in their logs or in a Secret |
| `recovery-keys` | the admin asks once and gets one recovery key (it goes to a private file, removed at once) |
| `restart-all` | all three Pods deleted: they come back and the value is still there |
| `snapshot` | a snapshot restores into a new cluster with the same key, and is refused with another key |
| `config-job` | the narrow role writes `app-` policies and roles for External Secrets, and is refused everything else it tries |
| `external-secrets` | two namespaces read their own value; the role or path of the other gives no Secret |
| `port-forward` | the network policy blocks a Pod in `default`, admits External Secrets' namespace, and a port-forward answers |
| `node-loss` | the active replica's node is stopped while a Pod on another node writes a value every second: a new replica takes over, at most 60 s pass between two acknowledged writes, every acknowledged one reads back, and the node comes back to the same cluster. The line says how long no write was acknowledged |
| `audit-blocked` | a full audit file fails requests and a blocked standard output hangs them, while `bao status` says unsealed |
| `update` | only when named, and alone: three replicas of the release before (chart 0.30.8, OpenBao 2.7.3) are upgraded to the current one (2.7.4). No Pod restarts by itself; then the standbys are deleted one at a time and the active one last, while a Pod writes a value every second. Every acknowledged one reads back. The line says the longest time between two |

The update trial:

```
scripts/openbao-trial.sh update
```

*Expected* (2026-12-26, about three minutes; which replica is active can differ):

```text
✓ first-start
update: the release is upgraded from 2.7.3 to 2.7.4; waiting 20 s to see that no Pod restarts by itself
update: openbao-1 (standby) replaced: 2.7.3 -> 2.7.4
update: openbao-2 (standby) replaced: 2.7.3 -> 2.7.4
update: openbao-0 (the active one) replaced: 2.7.3 -> 2.7.4
✓ update (2 s at most between two acknowledged writes)
✓ 2 checks passed (191s)
```

**Clean up by hand** (only if the script was killed with `SIGKILL`, or said a cluster was not deleted):

```
kind get clusters
kind delete cluster --name openbao-trial
kind delete cluster --name openbao-trial-restore
```

Use `.tools/bin/kind` if `kind` is not on your `PATH`.

## Try OpenBao on the lab

The same trial on the environment's cluster, with `first-start`, `restart-all` and `node-loss` only. It works in one namespace, `openbao-trial`, with made-up values and a 1Gi volume of the default storage class for each replica. It needs three Ready nodes that accept Pods, and the network (the chart and the image). The script never stops or starts a machine: you do.

**1. Run it** and answer `yes` to the question:

```
make openbao-trial-lab
```

*Expected:* what it will create and delete, the question, `✓ first-start`, `✓ restart-all`, then a line that names a machine. If the namespace `openbao-trial` exists, it stops with exit 2 and touches nothing.

**2. When it says `stop the machine <node> now`,** cut that machine's power in another terminal (the local lab):

```
scripts/virt.sh destroy <node>
```

It waits up to 10 minutes for the node to be NotReady (about a minute after the power cut). The writes run inside a Pod on another machine all the while, so the time without an acknowledged write counts from the power cut, also when the Kubernetes API is away for a moment.

**3. When it says `start the machine <node> again now`:**

```
scripts/virt.sh start <node>
```

It waits up to 10 minutes for Ready, then up to 5 minutes for three unsealed replicas. *Expected:* `✓ node-loss (<N> s without an acknowledged write)`, `✓ 3 checks passed`. At the end it uninstalls the release, deletes the namespace and waits for its volumes to go.

On ovh (`ORRERY_ENV=ovh make openbao-trial-lab`) there is no `virt.sh`: stop and start that server in the OVHcloud control panel.

**If it breaks off.** A failure or Ctrl-C deletes the namespace too. Start a machine you stopped first: while its node is down, the namespace cannot finish deleting. If the script was killed with `SIGKILL`, or said something was left, look and remove it by hand, in the environment of that run (`ENVIRONMENT=ovh` after a run on ovh):

```
ENVIRONMENT=local
K="$HOME/.local/state/orrery/$ENVIRONMENT/kubeconfig"
kubectl --kubeconfig "$K" get all,pvc -n openbao-trial
.tools/bin/helm --kubeconfig "$K" uninstall openbao -n openbao-trial
kubectl --kubeconfig "$K" delete namespace openbao-trial
kubectl --kubeconfig "$K" get pv | grep openbao-trial/
kubectl --kubeconfig "$K" get clusterrolebinding openbao-server-binding
```

*Expected* after the clean-up: the last two print nothing and `NotFound`.
