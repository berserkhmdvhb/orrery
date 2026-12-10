# End to end: an empty machine to a running platform, and back

One runbook, in order. It links to the category runbooks for detail and does not repeat them. Every command runs from the
repository root, in zsh:

```
cd ~/Documents/projects/k8s/repo/orrery
export PATH="${PWD}/.tools/bin:${PATH}"
```

(the second line puts the pinned `kubectl`, `talosctl`, `tofu` and `helm` first, for this shell only). Steps marked **Owner:** need you (sudo, a secret, a login). An agent never runs them and never prints their output.
Times are wall-clock. Every time below is from the timed rebuild of this runbook (2026-12-08, from a fresh clone, empty libvirt, image cached,
`~/.config/orrery` files in place, tofu's approval fed on stdin; nodes of 4 vCPU, 11 GiB each (three control plane nodes that also run workloads), 60 GiB system and 40 GiB data disks);
expect the same within about 20 %. The summary table is at the end.

**OpenTofu's approval.** `make up` asks orrery's own confirmation for the machines plan (the guard has read it; `ORRERY_YES=1` answers), and `make up`'s Talos step, `make down` and their parts show a plan and stop at tofu's own prompt: read the plan, then
type `yes`. `ORRERY_YES=1` answers only orrery's own confirmations. An unattended run feeds the approval on stdin:
`ORRERY_YES=1 bash -c 'yes yes | make up'` (plain `yes` prints `y`, which tofu refuses).

## 1. Prerequisites

Once per workstation, in detail in [setup.md](setup.md).

| What | Why | How |
|---|---|---|
| libvirt with qemu, and your user in the `libvirt` group | the VMs | `id -nG` lists `libvirt` ([setup, section 1](setup.md#1-libvirt-and-the-libvirt-group)) |
| git, curl, openssl, python3, `gh` | clone, downloads, the passphrase, the scripts, the deploy key | your distribution's packages |
| `virt-viewer` (optional) | a node's console | **Owner:** [setup, section 2](setup.md#2-a-console-viewer-optional) |
| `.tools/bin` | the pinned `talosctl`, `kubectl`, `tofu`, `helm` and the rest | `make tools` ([setup, section 4](setup.md#4-the-tools-and-the-checks)) |
| 37 GiB of free memory | 4 GiB plus 11 GiB for each of the three nodes | `scripts/preflight.sh` ([setup, section 6](setup.md#6-memory-and-the-pre-flight)) |

The files under `~/.config/orrery/` (the directory is mode 700). Never `cat` them into a log:

| File | Used for | Mode | Made by |
|---|---|---|---|
| `state-passphrase` | encrypts the OpenTofu state and plans; back it up | 600 | **Owner:** [setup, section 3](setup.md#3-the-state-passphrase) |
| `argocd-deploy-key`, `argocd-deploy-key.pub` | Argo CD reads this private repository, read-only | 600 | `make gitops-keygen`; **Owner:** adds the public key ([setup, section 5](setup.md#5-the-argo-cd-deploy-key)) |
| `grafana-admin-password` | Grafana's `admin` login | 600 | `make gitops-up` on its first run |

```
make tools
stat -c '%a %n' ~/.config/orrery ~/.config/orrery/*
```

*Expected:* `make tools` ends with `✓ N checks passed`; the directory is `700`, each file `600`.

## 2. Checks before building

```
make check
make gitops-lint
make addons-verify
make status
```

*Expected:* each of the first three exits 0 and ends with its `✓ N checks passed` line (`gitops-lint` and `addons-verify` need
network). `make status` prints `✓ no orrery- domains`, `✓ no orrery- leftovers`, `✓ 2 checks passed`. Anything else on a clean
machine: [teardown.md](teardown.md#verify). Time: `make tools` 51 s (fresh clone, first install), `make check` 108 s, `make gitops-lint` 33 s,
`make addons-verify` 12 s, `make status` 0 s.

## 3. The cluster

```
make up
```

It runs the pre-flight, fetches the image (first time only), applies the `machines/` root (13 resources), then the `talos/`
root (6), writes `talosconfig` and `kubeconfig` (mode 600) and **waits** until `/readyz` answers and all three nodes are Ready.
Read each plan, then type `yes` at both tofu prompts. Detail: [build.md](build.md#2-the-quick-way) and
[build.md, section 5](build.md#5-from-code-the-talos-cluster).

*Expected:* `Apply complete! Resources: 13 added`, `✓ the machines are up`, `Apply complete! Resources: 6 added`,
`==> waiting for the API and 3 Ready nodes (up to 300s)`, three `condition met` lines, then `✓ the cluster is up (...)`. `make up` took
138 s, of which `✓ the cluster is up (132s)` is the cluster part. The `✓` means usable: the checks below
are confirmations, not waits.

```
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig get nodes -o wide
talosctl --talosconfig ~/.local/state/orrery/talosconfig health
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n kube-system get pods -l k8s-app=cilium
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n kube-system get pods -l k8s-app=kube-proxy
```

*Expected:* three nodes `Ready`; `health` ends `waiting for all k8s nodes to report schedulable: OK`; three Cilium agent Pods `1/1`; no `kube-proxy` Pod (the last command prints `No resources found`). If a node stays
NotReady: [troubleshooting](troubleshooting.md#nodes-stay-notready-no-cni). If `make up` timed out:
[troubleshooting](troubleshooting.md#make-up-stops-with-did-not-answer-readyz-or-not-ready).

A second plan in both roots finds nothing to do (this is also the check after any change of `machines/` or `talos/`):

```
TF_VAR_image_path="$(scripts/image.sh)" scripts/tofu.sh machines plan -detailed-exitcode
scripts/tofu.sh talos plan -detailed-exitcode
```

*Expected:* `No changes. Your infrastructure matches the configuration.` twice (exit 0). More: [operate.md](operate.md#talosctl-and-kubectl),
[the Cilium checks](operate.md#cilium-status-hubble-flows).

## 4. GitOps

**Owner (once):** the deploy key. Generate it, then add the public half to the repository as a read-only deploy key:

```
make gitops-keygen
gh repo deploy-key add ~/.config/orrery/argocd-deploy-key.pub --title orrery-argocd
gh repo deploy-key list
```

*Expected:* the list has `orrery-argocd`, not writable. Detail: [setup, section 5](setup.md#5-the-argo-cd-deploy-key).

```
make gitops-up
```

It checks the key and the Grafana password file, pulls and verifies the Argo CD chart, installs Argo CD, creates the repository
Secret, applies the root Application, then waits (up to `GITOPS_TIMEOUT`, 1200 s) until every Application is Synced and Healthy.
The waves: `coredns` first (-2, and deleted last: Argo CD needs DNS to reach its repo-server); `longhorn` (-1); then `argocd`, `cilium-config`, `monitoring`, `loki`, `tempo`, `otel-agent`, `otel-cluster`,
`cert-manager`, `cnpg` and `kyverno` (0); then `monitors`, `gateway` and `policies` (1); `app-db`, the database (2); and `app` (3). It
also creates the two database Secrets `app-db-credentials` and `app-secrets` in namespace `app` (never printed; a second run keeps them). Detail: [build.md, section 8](build.md#8-argo-cd-installed-once-then-self-managed).

*Expected:* on a fresh build the first lines include `==> bootstrapping CoreDNS from gitops/coredns` and `✓ bootstrapped CoreDNS: 1 ready kube-dns endpoint(s)` (a cluster that already has CoreDNS prints neither; the step is [build.md, section 8](build.md#8-argo-cd-installed-once-then-self-managed)); then `✓ every Application is Synced and Healthy`. A fresh cluster pulls every image and starts Longhorn, so this takes about 7 to 8 minutes (449 s measured; up to 12 on a busy machine); the wait allows 20.
A second run ends in about 10 s (it keeps the database Secrets). See
[troubleshooting](troubleshooting.md#make-gitops-up-times-out-or-gitops-down-leaves-applications).

```
make gitops-status
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n argocd get applications
```

*Expected:* the 18 Applications `app`, `app-db`, `argocd`, `cert-manager`, `cilium-config`, `cnpg`, `coredns`, `gateway`, `kyverno`, `loki`,
`longhorn`, `monitoring`, `monitors`, `otel-agent`, `otel-cluster`, `policies`, `root` and `tempo`, each `Synced` and `Healthy`; nothing `OutOfSync`. Otherwise:
[an Application is stuck OutOfSync](troubleshooting.md#an-application-is-stuck-outofsync) and
[gitops-up times out](troubleshooting.md#make-gitops-up-times-out-or-gitops-down-leaves-applications).

**The self-apply check, after a push to `main`.** Argo CD polls Git every 60 s. After a merge, root follows the new commit
without any command from you:

```
git fetch origin main
git rev-parse origin/main
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n argocd get application root -o jsonpath='{.status.sync.revision}{"\n"}'
```

*Expected:* the two commits agree within about two minutes of the push, and `make gitops-status` is back to all `Synced`.
If root keeps an old revision: [debug.md](debug.md#a-sync-keeps-retrying-an-old-revision).

## 5. Each add-on, verified

Every UI is reached by port-forward on 127.0.0.1 only; one command per terminal, each blocks until Ctrl-C.

### Argo CD

```
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n argocd get pods
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n argocd port-forward --address 127.0.0.1 svc/argocd-server 8080:443
```

*Expected:* the controller, server, repo-server and redis Pods Running. https://127.0.0.1:8080 shows the Applications (self-signed
certificate; user `admin`). **Owner:** the initial password, printed to your terminal only:
`kubectl --kubeconfig "${HOME}/.local/state/orrery/kubeconfig" -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo`.
More: [operate.md](operate.md#argo-cd-the-ui-and-the-applications).

### Longhorn: replicas, and a test volume

```
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n longhorn-system get nodes.longhorn.io
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig get storageclass
```

*Expected:* the three nodes `Ready`, scheduling `true`; the StorageClasses `longhorn (default)`, `longhorn-single` and `longhorn-static`. Now a 1 GiB volume and a Pod that writes to it:

```
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig create namespace lh-test
cat <<'EOF' | kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n lh-test apply -f -
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: data
spec:
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 1Gi
---
apiVersion: v1
kind: Pod
metadata:
  name: writer
spec:
  containers:
    - name: writer
      image: busybox:1.37
      command: [sh, -c, "echo orrery > /data/hello && sleep 3600"]
      volumeMounts:
        - {name: data, mountPath: /data}
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: data
EOF
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n lh-test wait --for=condition=Ready pod/writer --timeout=120s
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n longhorn-system get volumes.longhorn.io,replicas.longhorn.io
```

*Expected:* the Pod Ready; six volumes `attached` and `healthy`: Prometheus, Loki, Tempo and the test one with two replicas each, on two of the three nodes each, and the two database volumes (`longhorn-single`) with one replica each. The Pod's PodSecurity warning is harmless. Delete the test before going on
(a volume left over makes `make gitops-down` stop):

```
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig delete namespace lh-test
```

If a volume is degraded: [troubleshooting](troubleshooting.md#a-longhorn-volume-is-degraded). More:
[operate.md](operate.md#longhorn-the-ui-and-volume-health), [the record](../../records/addons-longhorn.md).

### Monitoring: targets, Watchdog, Grafana

```
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/monitoring-kube-prometheus-prometheus 9090:9090
```

In a second terminal:

```
curl -sG 127.0.0.1:9090/api/v1/query --data-urlencode 'query=count(up == 0)'
curl -sG 127.0.0.1:9090/api/v1/query --data-urlencode 'query=ALERTS{alertname="Watchdog",alertstate="firing"}'
```

*Expected:* the first result is empty (no target is down); the second lists `Watchdog` firing, which proves the alert path.
A target is down: [troubleshooting](troubleshooting.md#a-prometheus-target-is-down).

**Owner:** Grafana. Port-forward `svc/monitoring-grafana 3000:80`, open http://127.0.0.1:3000, user `admin`; the password is in
`~/.config/orrery/grafana-admin-password` (`cat` it in your terminal only). *Expected:* the Kubernetes dashboards show data for all
three nodes. More: [operate.md](operate.md#monitoring-grafana-prometheus-and-alertmanager).

### Logs and traces: a LogQL query, Events of a deleted namespace, a test trace

```
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/loki 3100:3100
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/tempo 3200:3200
```

In a third terminal:

```
curl -sG 127.0.0.1:3100/loki/api/v1/query --data-urlencode 'query=sum by (k8s_node_name) (count_over_time({k8s_namespace_name="kube-system"}[10m]))'
```

*Expected:* the three node names with counts above 0.

Events of a deleted namespace, and a test trace: run the two exercises in
[operate.md, "Find the logs and Events of a deleted namespace"](operate.md#find-the-logs-and-events-of-a-deleted-namespace) and
[operate.md, "Follow a trace"](operate.md#follow-a-trace). *Expected:* after the delete, the query still returns `Scheduled`,
`Pulling`, `ErrImagePull`, `BackOff`; the trace search lists 10 traces of `orrery-smoke`. Nothing arrives: [debug.md](debug.md).

**Owner:** the Grafana click-through (log line to trace, trace to logs):
[operate.md](operate.md#the-grafana-click-through-owner-only-it-needs-the-grafana-login).

### The app: through the Gateway, a request, its log and its trace

Details and real output: [records/app.md](../../records/app.md). The template's chart (4.5.2) is the Application `app` (wave 3, project `apps`, namespace `app`); its migration Job runs first, then two backends and two frontends.

```
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n argocd get applications
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n app get pods,jobs
make ca-cert
curl --cacert ~/.local/state/orrery/orrery-ca.crt --resolve app.orrery.test:443:10.231.0.210 https://app.orrery.test/api/v1/health
```

*Expected:* `app` Synced and Healthy, the Job `app-your-service-name-migrate-r1` Complete, and `{"status":"ok"}`. Create and read an item (the smoke flow), then find its request in Loki and its trace in Tempo ([operate.md](operate.md#the-app)). The upgrade to a newer template release is not run yet: it waits for the template release with `migration.jobName: checksum` and `migration.ttlSecondsAfterFinished` (orrery then sets `checksum` and `null`).

The probe: `make probe DURATION=30` prints thirty `✓ HH:MM:SS 5/5` lines and `✓ 150 requests, 0 failed; 200 ×150; longest failed run 0 s`. To prove the app under a worker drain, run it for 300 s and drain the worker that holds the database primary ([operate.md](operate.md#the-request-probe-and-draining-a-worker-safely), measured in [records/app-disruption.md](../../records/app-disruption.md)).

## 6. Day to day

```
make stop
make start
make status
```

`make stop` shuts the nodes down (27 to 63 s); `make start` starts what is off (the nodes answer
about a minute later, volumes pass through `degraded` and return to `healthy`). Both in [operate.md](operate.md#stop-the-nodes).
The UIs are the port-forwards of section 5. **Owner:** the passwords are read only in your terminal, by the commands of
section 5.

## 7. Changing things

- **A values change** (`gitops/values/*.yaml`, `gitops/apps/templates/*`): edit, `make gitops-lint`, commit, push (a pull request
  to `main`). Argo CD applies it within about a minute (the check of section 4). Never edit the live objects.
- **A chart or pin bump:** take the newest stable release that is at least 7 days old (check the `created` date in the chart
  repository's `index.yaml`; orrery has no Renovate, so this is by hand). Edit the version (`addons/cilium/Chart.yaml`, or `targetRevision` in `gitops/apps/templates/<app>.yaml`),
  then `make addons-lock` (appends the new sha256; never edit an existing line), `make addons-verify` and `make gitops-lint`.
  For Cilium also `make render-cilium` and `make render-check`. A tool pin changes in `tools/pins.tsv` with its sha256, then
  `make tools`. Detail: [setup, section 4](setup.md#4-the-tools-and-the-checks).
- **A Talos patch** (`talos/patches/*.yaml`): edit, `scripts/tofu.sh talos plan` and read it, then `make cluster-up`. The Talos
  provider applies in its default `auto` mode: a change that can apply live does, and Talos reboots the node for one that can't,
  so read the plan first. Check with the second plan of section 3. Cilium inline changes only take effect on a
  live cluster by `helm upgrade` ([build.md, section 6](build.md#6-the-network-cilium-comes-with-make-up)).

## 8. Teardown

```
make gitops-down
make down
scripts/status.sh --check
```

- `make gitops-down` (asks you to type `yes`): deletes the root Application with cascade (Longhorn's uninstall Job runs after
  every other Application is gone), Argo CD, the namespaces `argocd`, `longhorn-system`, `monitoring`, `cert-manager`,
  `gateway-system`, `app`, `cnpg-system` and `kyverno`, and the CRDs of every add-on. The volumes' data, the database included, is gone. 215 s. Delete your own
  test volumes first. *Expected at the end:* `✓ no CRD of longhorn.io, monitoring.coreos.com, ... or argoproj.io remains`, `✓ no webhook configuration matching cert-manager|longhorn-webhook|kyverno|cnpg remains`
  and `✓ 2 checks passed`; a `⚠` line names an orphan it removed.
- `make down` (asks you to type `yes`, then tofu asks twice): destroys the `talos/` state and removes `talosconfig` and
  `kubeconfig` (6 resources), then the network, pool, volumes (the `-data` ones too) and the three VMs (13 resources). 8 s
  (3 s and 5 s).
- `scripts/status.sh --check`: `✓ no orrery- domains`, `✓ no orrery- leftovers`, `✓ 2 checks passed`, exit 0.

*Expected after all three:* nothing from `scripts/virt.sh list --all | grep orrery-`, the same for `net-list` and `pool-list`;
the `default` network as before; `scripts/tofu.sh talos state list | wc -l` prints `0` (its init lines go to stderr, above the number); `~/.local/state/orrery` has no
`talosconfig` or `kubeconfig`. Kept on purpose: the encrypted state files, `~/.cache/orrery`, the files under
`~/.config/orrery`, and `~/.local/state/orrery/orrery-ca.crt` (the old cluster's lab CA: `make ca-cert` replaces it on the next build). Detail: [teardown.md](teardown.md#verify). Time: 223 s in all.

## 9. When something fails

Start with [debug.md](debug.md): it gathers the evidence before anything is changed, and every session ends in a
troubleshooting entry. Where each symptom shows up:

| You are at | Symptom | Entry |
|---|---|---|
| `make up` | a node has no IP | [A node has no IP](troubleshooting.md#a-node-has-no-ip-and-talosctl-gets-no-answer) |
| `make up` | `did not answer /readyz` or `not Ready` | [make up stops](troubleshooting.md#make-up-stops-with-did-not-answer-readyz-or-not-ready) |
| `make up` | nodes stay NotReady | [no CNI](troubleshooting.md#nodes-stay-notready-no-cni) |
| `make up`, `make start` | memory refusal | [MemAvailable](troubleshooting.md#make-start-refuses-memavailable-is-n-gib-need-at-least-m-gib) |
| `make stop` | a node stays running | [forces the nodes off](troubleshooting.md#make-stop-forces-the-nodes-off-or-virsh-shutdown-leaves-a-node-running) |
| `make gitops-up` | timeout, or Applications left | [times out](troubleshooting.md#make-gitops-up-times-out-or-gitops-down-leaves-applications) |
| `make gitops-up` | `monitoring` Degraded | [storage class](troubleshooting.md#monitoring-stays-degraded-storage-class-longhorn-does-not-exist) |
| an Application | OutOfSync | [stuck OutOfSync](troubleshooting.md#an-application-is-stuck-outofsync) |
| Longhorn | a volume is degraded | [degraded](troubleshooting.md#a-longhorn-volume-is-degraded) |
| Prometheus | a target is down | [target down](troubleshooting.md#a-prometheus-target-is-down) |
| logs, traces | missing | [debug.md](debug.md#a-nodes-logs-are-missing), [traces](debug.md#traces-do-not-arrive) |
| `make gitops-down` | hangs or leaves a PV | [stuck deleting](troubleshooting.md#make-gitops-down-hangs-the-root-application-is-stuck-deleting), [a PV remains](troubleshooting.md#a-longhorn-pv-remains-after-root-is-deleted) |
| `make gitops-down` | times out with a DNS error | [lookup argocd-repo-server i/o timeout](troubleshooting.md#make-gitops-down-times-out-applications-stuck-deleting-with-lookup-argocd-repo-server--io-timeout) |
| `make gitops-down` | `longhorn-system` stuck Terminating | [stuck Terminating](troubleshooting.md#longhorn-system-stuck-terminating-after-gitops-down) |

## Timings

The timed rebuild, 2026-12-08, from a fresh clone of the branch with the 20-minute wait, with its own `make tools`. Nodes: 4 vCPU each, 6 GiB (control plane) and 8 GiB (workers), 60 GiB system and 40 GiB data disks:

| Step | Time |
|---|---|
| `make tools` | 51 s |
| `make check`, `make gitops-lint`, `make addons-verify`, `make status` | 108 s, 33 s, 12 s, 0 s |
| `make up` (machines 6 s, cluster 132 s) | 138 s |
| `make gitops-up` (plain, no override; a second run takes about 10 s) | 449 s |
| `make probe DURATION=30` | 30 s, 150 requests, 0 failed |
| `make gitops-down` | 215 s |
| `make down` | 8 s |
| `scripts/status.sh --check` | 0 s |
| Build to a platform that is Synced and Healthy (`make up` and `make gitops-up`) | 587 s, about 10 minutes |
