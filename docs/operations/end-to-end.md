# End to end: an empty machine to a running platform, and back

One runbook, in order. It links to the category runbooks for detail and does not repeat them. Every command runs from the
repository root, in zsh:

```
cd ~/Documents/projects/k8s/repo/orrery
export PATH="${PWD}/.tools/bin:${PATH}"
```

(the second line puts the pinned `kubectl`, `talosctl`, `tofu` and `helm` first, for this shell only). Steps marked **Owner:** need you (sudo, a secret, a login). An agent never runs them and never prints their output.
Times are wall-clock. Every time below is from the timed rebuild of this runbook (2026-12-10, from a fresh clone, empty libvirt, image cached,
`~/.config/orrery` files in place, `ORRERY_YES=1` answering the approvals; three control plane nodes that also run workloads, 4 vCPU and 11 GiB each, 60 GiB system and 40 GiB data disks);
expect the same within about 20 %. The summary table is at the end.

**OpenTofu's approval.** Every apply and destroy runs from a saved plan, and orrery asks, not tofu: `make up` asks for the machines plan (the guard has read it), and `make up`'s Talos step, `make down` and their parts print one line per change
(`+ create`, `~ update`, `- destroy`, `-/+ replace`, then the address; never a value) and a count, then ask "apply these N changes to <root> (<environment>)?": read them, then
type `yes`. `ORRERY_YES=1` answers all of these: an unattended run is `ORRERY_YES=1 make up` (no `yes |` pipe). It does not answer a break-glass operation (`etcd-recover`, `certs-rotate`, `talos-secrets-import`): those need `ORRERY_BREAK_GLASS=<operation>`, and so does `make gitops-down` while the [deletion guard](deletion-guard.md) is installed (`ORRERY_BREAK_GLASS=gitops-down`).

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
| `argocd-deploy-key`, `argocd-deploy-key.pub` | Argo CD reads this repository, read-only | 600 | `make gitops-keygen`; **Owner:** adds the public key ([setup, section 5](setup.md#5-the-argo-cd-deploy-key)) |
| `grafana-admin-password` | your copy of Grafana's `admin` password (the value lives in OpenBao) | 600 | `make gitops-up`, when nobody holds one |
| `backup-age.key` | the age key that encrypts the etcd snapshots and the secrets bundle; keep a copy off this computer | 600 | `make backup-keygen`, once ([operate.md](operate.md#back-up-and-recover-etcd)) |
| `~/.config/orrery/<env>/openbao-unseal.key.age` | OpenBao's unseal key, encrypted to `backup-age.key`; keep a copy off this computer: without both, the store cannot be opened | 600 | `make openbao-keygen`, once ([openbao.md](openbao.md#set-up)) |
| `~/.config/orrery/<env>/openbao-ca-root.crt`, `openbao-ca-root.key.age` | the root CA above the Gateway's certificate, its key encrypted to `backup-age.key`; keep copies off this computer, the key apart from `backup-age.key` | 644, 600 | `make openbao-ca-keygen`, once ([openbao.md](openbao.md#the-certificate-authority)) |
| `backup-s3.env` | the R2 credentials for the database backups | 600 | **Owner:** writes it ([operate.md](operate.md#back-up-and-restore-the-database-cloudflare-r2)) |
| `~/.config/orrery/<env>/talos-secrets.yaml.age`, `talos-secrets.yaml.age.prev` | the environment's encrypted Talos secrets bundle and its previous copy | 600 | `make up` (the bundle step; [operate.md](operate.md#the-encrypted-talos-secrets-bundle)) |

```
make tools
stat -c '%a %n' ~/.config/orrery ~/.config/orrery/*
```

*Expected:* `make tools` ends with `✓ N checks passed`; the directory is `700`, each file `600`.

## 2. Checks before building

```
make check
make gitops-lint
make gitops-scan
make addons-verify
make status
```

Optionally, `make addons-scan` (advisory, needs network, about 12 minutes): grype over the third-party images the lab runs. *Expected:* `✓ N third-party images to scan: from the renders A, from args, env and ConfigMaps B, from gitops/ manifests C, Talos system D` and `✓ skipped M: ... built by the template, ... Helm test hook`, `✓ vulnerability DB in .tools/cache/grype/db`, one `⚠` or `✓` line per image, a table of critical and high findings per image with its digest, and `✓ 2 checks passed`, exit 0. Findings never fail it; the JSON reports are `.tools/cache/grype/report-<image>.json`. It downloads the vulnerability DB (about 3.6 GB on disk) once, then only when a newer one exists. CI runs it weekly (`images.yml`). It names what the manifests and Talos name; to compare with the running lab, use the read-only `kubectl … | diff` in [scripts.md](scripts.md) (`addons-scan.sh`).

`make gitops-scan` fails on a high or critical finding without an exception (kubescape over the same render and the plain manifests under `gitops/`, for local and ovh; it needs network for the chart pulls). *Expected:* `✓ control artifacts verified`, `✓ gitops/kubescape-exceptions.json: N exceptions, each with a reason and a reviewBy`, then one `⚠` (findings) or `✓` line per framework (NSA, MITRE) and environment with the compliance score and the failed controls by severity, and `✓ N checks passed`, exit 0. Medium and low findings never fail it; a high or critical one without an exception is a `✗` line naming the environment, the control and the resource (see troubleshooting). The JSON reports are in `.tools/cache/kubescape/report-<env>.json`. An exception goes in `gitops/kubescape-exceptions.json` with a `reason` and a `reviewBy` date; one due within 30 days is a `⚠` line.

*Expected:* each of the first four exits 0 and ends with its `✓ N checks passed` line (`gitops-lint`, `gitops-scan` and `addons-verify` need
network). `make status` prints `✓ no orrery- domains`, `✓ no orrery- leftovers`, `✓ 2 checks passed`. Anything else on a clean
machine: [teardown.md](teardown.md#verify). Time: `make tools` 66 s (fresh clone, first install), `make check` 232 s, `make gitops-lint` 46 s,
`make addons-verify` 14 s, `make status` 1 s.

## 3. The cluster

```
make up
```

It runs the pre-flight, fetches the image (first time only), applies the `machines/` root (13 resources), then the `talos/`
root (7), writes `talosconfig` and `kubeconfig` (mode 600) and **waits** until `/readyz` answers and all three nodes are Ready.
Read each list of changes, then type `yes` at both of orrery's questions (tofu never asks). Detail: [build.md](build.md#2-the-quick-way) and
[build.md, section 5](build.md#5-from-code-the-talos-cluster).

*Expected:* `Apply complete! Resources: 13 added`, `✓ the machines are up`, `Apply complete! Resources: 7 added`,
`==> waiting for the API and 3 Ready nodes (up to 300s)`, three `condition met` lines, then `✓ the secrets bundle is written`, then `✓ the cluster is up (...)`. `make up` took
181 s, of which `✓ the cluster is up (170s)` is the cluster part. It also writes the encrypted Talos secrets bundle to `~/.config/orrery/local/talos-secrets.yaml.age` (ovh: `ovh/talos-secrets.yaml.age`; mode 600, the plaintext removed; [operate.md](operate.md#the-encrypted-talos-secrets-bundle)). The `✓` means usable: the checks below
are confirmations, not waits.

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get nodes -o wide
talosctl --talosconfig ~/.local/state/orrery/local/talosconfig health
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n kube-system get pods -l k8s-app=cilium
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n kube-system get pods -l k8s-app=kube-proxy
```

*Expected:* three nodes `Ready`; `health` ends `waiting for all k8s nodes to report schedulable: OK`; three Cilium agent Pods `1/1`; no `kube-proxy` Pod (the last command prints `No resources found`). If a node stays
NotReady: [troubleshooting](troubleshooting.md#nodes-stay-notready-no-cni). If `make up` timed out:
[troubleshooting](troubleshooting.md#make-up-stops-with-did-not-answer-readyz-or-not-ready).

A second plan in both roots finds nothing to do (this is also the check after any change of `machines/` or `talos/`):

```
TF_VAR_image_file="$(scripts/image.sh)" scripts/tofu.sh machines plan -detailed-exitcode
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

**Owner (once for each environment):** OpenBao's unseal key, now that the cluster answers. It needs `backup-age.key`
(`make backup-keygen`, once). Then copy both files off this computer ([openbao.md](openbao.md#set-up)):

```
make openbao-keygen
```

*Expected:* `✓ made the Secret openbao/openbao-unseal and kept ~/.config/orrery/local/openbao-unseal.key.age`. After a rebuild skip
this step: `make gitops-up` puts the kept key back. Without a key OpenBao's Pods wait.

**Owner (once for each environment):** the root CA above the Gateway's certificate. It needs no cluster. Then copy both files off this
computer ([openbao.md](openbao.md#create-the-root-once-for-each-environment)):

```
make openbao-ca-keygen
```

*Expected:* `✓ made the root CA: ~/.config/orrery/local/openbao-ca-root.crt and its encrypted key ...; copy both off this computer`.
After a rebuild skip this step too: the root stays. Without it `make gitops-up` stops before it applies anything.

```
make gitops-up
```

It checks the deploy key, OpenBao's kept unseal key, the root CA and the Grafana password file, pulls and verifies the Argo CD chart, installs Argo CD, creates the repository
Secret, applies the root Application, waits for an active OpenBao, writes the values it lacks and sets up its certificate authority (the Gateway gets its certificate then), then waits (up to `ORRERY_GITOPS_TIMEOUT_SECONDS`, 1200 s) until every Application is Synced and Healthy.
The waves: `coredns` first (-2, and deleted last: Argo CD needs DNS to reach its repo-server); `longhorn` (-1); then `argocd`, `cilium-config`, `monitoring`, `loki`, `tempo`, `otel-agent`, `otel-cluster`,
`cert-manager`, `gateway`, `openbao`, `cnpg`, `kyverno`, `external-secrets` and `deletion-guard` (0); then `monitors`, `policies`, `barman-cloud` and `velero` (1); `app-db`, the database (2); and `app` (3). The
[lab's own Secrets](openbao.md#the-labs-own-secrets) come from OpenBao, so their users wait until `gitops-up` has written the values. From the owner's `~/.config/orrery/backup-s3.env` ([operate.md](operate.md#back-up-and-restore-the-database-cloudflare-r2), [build.md](build.md#database-backups-need-a-file-before-make-gitops-up-owner-once)) it also makes the ObjectStore `app-db-r2`. Detail: [build.md, section 8](build.md#8-argo-cd-installed-once-then-self-managed).

*Expected:* on a fresh build the first lines include `==> bootstrapping CoreDNS from gitops/coredns` and `✓ bootstrapped CoreDNS: 3 ready kube-dns endpoint(s)` (a cluster that already has CoreDNS prints neither; the step is [build.md, section 8](build.md#8-argo-cd-installed-once-then-self-managed)); then `backup build id <8 hex>: WAL and base backups go to <bucket>/orrery/<id>`, `✓ OpenBao has the lab's own values (...)`, `✓ made the ObjectStore app-db-r2 in namespace app (not printed)`, and `✓ every Application is Synced and Healthy`. A fresh cluster pulls every image and starts Longhorn, so this takes about 13 minutes on this build (775 s measured); the wait allows 20.
A second run ends in about 10 s (it writes no value). See
[troubleshooting](troubleshooting.md#make-gitops-up-times-out-or-gitops-down-leaves-applications).

```
make gitops-status
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd get applications
```

*Expected:* the Applications `app`, `app-db`, `argocd`, `barman-cloud`, `cert-manager`, `cilium-config`, `cnpg`, `coredns`, `deletion-guard`, `external-secrets`, `gateway`, `kyverno`, `loki`,
`longhorn`, `monitoring`, `monitors`, `openbao`, `otel-agent`, `otel-cluster`, `policies`, `root`, `tempo` and `velero`, each `Synced` and `Healthy`; nothing `OutOfSync`. Otherwise:
[an Application is stuck OutOfSync](troubleshooting.md#an-application-is-stuck-outofsync) and
[gitops-up times out](troubleshooting.md#make-gitops-up-times-out-or-gitops-down-leaves-applications).

**The self-apply check, after a push to `main`.** Argo CD polls Git every 60 s. After a merge, root follows the new commit
without any command from you:

```
git fetch origin main
git rev-parse origin/main
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd get application root -o jsonpath='{.status.sync.revision}{"\n"}'
```

*Expected:* the two commits agree within about two minutes of the push, and `make gitops-status` is back to all `Synced`.
If root keeps an old revision: [debug.md](debug.md#a-sync-keeps-retrying-an-old-revision).

## 5. Each add-on, verified

Every UI is reached by port-forward on 127.0.0.1 only. `make ui-open` opens all of them in one terminal (see [uis.md](uis.md)); the commands below are the manual way, one per terminal, each blocks until Ctrl-C.

### Argo CD

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd get pods
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd port-forward --address 127.0.0.1 svc/argocd-server 8080:443
```

*Expected:* the controller, server, repo-server and redis Pods Running. https://127.0.0.1:8080 shows the Applications (self-signed
certificate; user `admin`). **Owner:** the initial password, printed to your terminal only:
`kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo`.
More: [operate.md](operate.md#argo-cd-the-ui-and-the-applications).

### Longhorn: replicas, and a test volume

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n longhorn-system get nodes.longhorn.io
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get storageclass
```

*Expected:* the three nodes `Ready`, scheduling `true`; the StorageClasses `longhorn (default)`, `longhorn-single` and `longhorn-static`. Now a 1 GiB volume and a Pod that writes to it:

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig create namespace lh-test
cat <<'EOF' | kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n lh-test apply -f -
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
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n lh-test wait --for=condition=Ready pod/writer --timeout=120s
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n longhorn-system get volumes.longhorn.io,replicas.longhorn.io
```

*Expected:* the Pod Ready; every volume `attached` and `healthy`: Prometheus, Loki, Tempo and the test one with two replicas each, on two of the three nodes each, and the database and OpenBao volumes (`longhorn-single`) with one replica each. The Pod's PodSecurity warning is harmless. Delete the test before going on
(a volume left over makes `make gitops-down` stop):

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig delete namespace lh-test
```

If a volume is degraded: [troubleshooting](troubleshooting.md#a-longhorn-volume-is-degraded). More:
[operate.md](operate.md#longhorn-the-ui-and-volume-health), [the record](../../records/addons-longhorn.md).

### Monitoring: targets, Watchdog, Grafana

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/monitoring-kube-prometheus-prometheus 9090:9090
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
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/loki 3100:3100
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring port-forward --address 127.0.0.1 svc/tempo 3200:3200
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

Details and real output: [records/app.md](../../records/app.md). The template's chart (8.0.0) is the Application `app` (wave 3, project `apps`, namespace `app`); its migration Job runs first, then two backends and two frontends.

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd get applications
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n app get pods,jobs
make ca-export
curl --cacert ~/.local/state/orrery/local/orrery-ca.crt --resolve app.orrery.test:443:10.231.0.210 https://app.orrery.test/api/v1/health
```

*Expected:* `app` Synced and Healthy, the Job `app-your-service-name-migrate-c<8 hex>` Complete, and `{"status":"ok"}`. Create and read an item (the smoke flow), then find its request in Loki and its trace in Tempo ([operate.md](operate.md#the-app)). The upgrade from chart 4.5.2 to 8.0.0 has not been run on the lab yet ([operate.md](operate.md#the-app)).

The probe: `make probe-run DURATION_SECONDS=30` prints thirty `✓ HH:MM:SS 5/5` lines and `✓ 150 requests, 0 failed; 200 ×150; longest failed run 0 s`. To prove the app under a node drain, run it for 300 s and drain the node that holds the database primary ([operate.md](operate.md#the-request-probe-and-draining-a-node-safely), measured with two workers in [records/app-disruption.md](../../records/app-disruption.md)).

### Step 6's checks: admission, certificates, etcd, backups, capacity

```
K=~/.local/state/orrery/local/kubeconfig
kubectl --kubeconfig "$K" get imagevalidatingpolicies
kubectl --kubeconfig "$K" -n kyverno get pods
make drill-check-images
make certs-check
make etcd-snapshot
```

*Expected:* `app-images` with `READY true` and six Kyverno Pods Running (three admission controllers, one each of background, cleanup and reports); `make drill-check-images` five `✓` lines and `✓ 5 checks passed`; `make certs-check` five `✓` lines (the Talos CA, the talosconfig client certificate, the Kubernetes CA, the kubeconfig client certificate and the API server serving certificate); `make etcd-snapshot` `✓ snapshot encrypted (mode 600), the plaintext removed` and the path `~/.local/state/orrery/local/etcd/<UTC time>.db.age`. More: [Kyverno](operate.md#kyverno-only-signed-or-allowlisted-images-run-in-app), [certificate expiry](operate.md#check-certificate-expiry), [etcd](operate.md#back-up-and-recover-etcd).

The database backups ([operate.md](operate.md#back-up-and-restore-the-database-cloudflare-r2)): the build id equals the last part of the ObjectStore's path, archiving is on, and a manual Backup completes.

```
kubectl --kubeconfig "$K" get namespace kube-system -o jsonpath='{.metadata.uid}' | cut -c1-8
kubectl --kubeconfig "$K" -n app get objectstores.barmancloud.cnpg.io app-db-r2 -o jsonpath='{.spec.configuration.destinationPath}'
kubectl --kubeconfig "$K" -n app get cluster app-db -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")]}{"\n"}'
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

*Expected:* the 8 characters equal the last part of the path (`.../orrery/<id>`); `ContinuousArchiving` has `status: "True"`; the Backup goes `started`, then `completed` (10 s in the rebuild, on a standby). Stop the watch with Ctrl-C.

```
make capacity-check
```

*Expected:* three `✓ all requests fit with orrery-cpN down` and `✓ requests cover the p95 of use` (the worst one node down: 18239 of 19112 MiB). On a fresh build, containers under 1 h old are not judged: run it again after a day ([operate.md](operate.md#capacity-do-the-requests-fit-with-one-node-down)).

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
  repository's `index.yaml`; Renovate's settings are in `renovate.json`, but its app is not switched on yet, so this is by hand). Edit the version (`addons/cilium/Chart.yaml`, or `targetRevision` in `gitops/apps/templates/<app>.yaml`),
  then `make addons-lock` (appends the new sha256; never edit an existing line), `make addons-verify` and `make gitops-lint`.
  On a kube-prometheus-stack (Grafana) bump, compare the Grafana chart's `templates/clusterrole.yaml` rules with `monitoring-grafana-clusterrole` in
  `gitops/values/monitoring.yaml`: a new sidecar may need more than ConfigMaps.
  For Cilium also `make cilium-render` and `make cilium-check`. A tool pin changes in `tools/pins.tsv` with its sha256, then
  `make tools`. Detail: [setup, section 4](setup.md#4-the-tools-and-the-checks).
- **A Talos patch** (`talos/patches/*.yaml`): edit, `scripts/tofu.sh talos plan` and read it, then `make cluster-up`. The Talos
  provider applies in its default `auto` mode: a change that can apply live does, and Talos reboots the node for one that can't,
  so read the plan first. Check with the second plan of section 3. Cilium inline changes only take effect on a
  live cluster by `helm upgrade` ([build.md, section 6](build.md#6-the-network-cilium-comes-with-make-up)).

## 8. Teardown

```
make gitops-down && make down
scripts/status.sh --check
```

- `make gitops-down` (with the [deletion guard](deletion-guard.md) you type `gitops-down`, else `yes`; `make down` runs only when it succeeded): deletes the root Application with cascade (Longhorn's uninstall Job runs after
  every other Application is gone), Argo CD, the namespaces `argocd`, `longhorn-system`, `monitoring`, `cert-manager`,
  `gateway-system`, `app`, `cnpg-system`, `velero`, `kyverno`, `openbao` (with every stored secret), `external-secrets` and `deletion-guard`, and the CRDs of every add-on. The volumes' data, the database included, is gone. 237 s. Delete your own
  test volumes first. *Expected at the end:* `✓ no CRD of longhorn.io, monitoring.coreos.com, ... or argoproj.io remains`, `✓ no webhook configuration matching cert-manager|longhorn-webhook|kyverno|cnpg|externalsecret-validate|secretstore-validate remains`
  and `✓ 2 checks passed`; a `⚠` line names an orphan it removed.
- `make down` (asks you to type `yes` once; each destroy then runs from a saved plan): destroys the `talos/` state and removes `talosconfig` and
  `kubeconfig` (7 resources), then the network, pool, volumes (the `-data` ones too) and the three VMs (13 resources). 8 s
  (3 s and 5 s).
- `scripts/status.sh --check`: `✓ no orrery- domains`, `✓ no orrery- leftovers`, `✓ 2 checks passed`, exit 0.

*Expected after all three:* nothing from `scripts/virt.sh list --all | grep orrery-`, the same for `net-list` and `pool-list`;
the `default` network as before; `scripts/tofu.sh talos state list | wc -l` prints `0` (its init lines go to stderr, above the number); `~/.local/state/orrery/local` has no
`talosconfig` or `kubeconfig`. Kept on purpose: the encrypted state files, `~/.cache/orrery`, the files under
`~/.config/orrery` (the age key `backup-age.key`, `backup-s3.env`, the secrets bundle and its `.prev` among them), the etcd snapshots (`~/.local/state/orrery/local/etcd/`), the database backups in R2 (each build archives under its own `orrery/<build id>` prefix and nothing is deleted from the bucket: [operate.md](operate.md#back-up-and-restore-the-database-cloudflare-r2)), and `~/.local/state/orrery/local/orrery-ca.crt` (the old cluster's lab CA: `make ca-export` replaces it on the next build). Detail: [teardown.md](teardown.md#verify). Time: 245 s in all (`make gitops-down` 237 s, `make down` 8 s).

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

## OVHcloud (built, live checks pending (step 7))

The image step, the machines and the ovh machine configs exist so far (`ORRERY_ENV=ovh make up` now renders and applies them; the gitops step is written but has not run live; the teardown check, `make ovh-check`, exists too; the live run is pending). They need `~/.config/orrery/ovh-openstack.env` (mode 600, the eight `OS_*` keys of [scripts.md](scripts.md#ovh-imagesh-and-libovh-envsh-ovhcloud-step-7-built-live-checks-pending)), `~/.config/orrery/ovh.env` (mode 600, one line `OWNER_CIDRS=<your address>/32`, see [the ovh root](scripts.md#the-ovh-root-and-its-scripts-ovhcloud-step-7-built-live-checks-pending)) and `make tools`.

```
chmod 600 ~/.config/orrery/ovh-openstack.env ~/.config/orrery/ovh.env
ORRERY_ENV=ovh make ovh-image
ORRERY_ENV=ovh make ovh-allowlist-check   # once, before the first servers: proves the load balancer's allow-list, makes no server
ORRERY_ENV=ovh make machines-up           # ORRERY_OVH_SECURITY_GROUP_ENABLED=0 if the preflight says the security group quota has no room
ORRERY_ENV=ovh make up        # renders the ovh configs from endpoints.json and applies them (scripts.md, ovh/)
ORRERY_ENV=ovh make openbao-keygen      # once
ORRERY_ENV=ovh make openbao-ca-keygen   # once; both need backup-age.key (make backup-keygen)
ORRERY_ENV=ovh make gitops-up   # the root Application gets env=ovh (scripts.md, "The add-ons and the app on ovh")
ORRERY_ENV=ovh make ca-export
ORRERY_ENV=ovh make probe-run DURATION_SECONDS=60   # through the load balancer's floating IP, port 443
# your address changed: edit OWNER_CIDRS in ovh.env, then
ORRERY_ENV=ovh make ovh-firewall
ORRERY_ENV=ovh make gitops-down && ORRERY_ENV=ovh make down   # with the deletion guard it asks for gitops-down
ORRERY_ENV=ovh make ovh-check          # read-only: nothing billable left (KEEP_IMAGE=1 keeps the Talos image)
```

The owner's one-time steps (account, project, vRack, quota, OpenStack user, the two files, the EUR 20 alert) are in [setup.md, section 7](setup.md#7-ovhcloud-the-account-the-project-and-the-two-files-owner-once-step-7); the build in [build.md](build.md#8b-ovhcloud-the-machines-and-the-cluster-step-7); a changed address, the cost center and the teardown in [operate.md](operate.md#ovhcloud-your-address-changed), [operate.md](operate.md#ovhcloud-reading-the-cost) and [teardown.md](teardown.md#ovhcloud-teardown-and-the-empty-check); the failures in [troubleshooting.md](troubleshooting.md#ovh-the-preflight-says-a-flavor-the-qos-policy-ext-net-or-the-quota-is-missing).

*Expected:* `gitops-up` ends with every Application Synced and Healthy (not yet run live); `probe` prints `✓` lines and never the address. The first `ovh-image` run downloads the factory image, uploads it and prints `orrery-talos-v1.14.7-<12 hex> <image ID>`; a second run prints the same line with `reusing` and no upload. `machines-up` runs the preflight, shows the plan's summary line, asks you to type yes and writes `endpoints.json` into `~/.local/state/orrery/ovh/`. `ovh-firewall` never touches the image (no download, no upload): it lists only listener changes, or says `no changes`, and refuses anything else. `ovh-allowlist-check` makes no server and restores your addresses on every way out.

## Timings

The timed rebuild, 2026-12-10, from a fresh clone of main with the 20-minute wait, with its own `make tools`. Nodes: three control planes that also run workloads, 4 vCPU and 11 GiB each, 60 GiB system and 40 GiB data disks. The last column is the rebuild of 2026-12-08, for comparison:

| Step | Time | Before (2026-12-08) |
|---|---|---|
| `make tools` (fresh clone) | 66 s | 51 s |
| `make check` | 232 s | 108 s |
| `make gitops-lint` | 46 s | 33 s |
| `make addons-verify` | 14 s | 12 s |
| `make status` | 1 s | 0 s |
| `make up` (machines 11 s, cluster 170 s) | 181 s | 138 s |
| second plan, machines / talos | 5 s / 3 s, `No changes` | - |
| `make gitops-up` (plain, no override; a second run takes about 10 s) | 775 s | 449 s |
| section 5's checks (all of them, one script) | 235 s | - |
| `make probe-run DURATION_SECONDS=30` | 30 s, 150 requests, 0 failed | same |
| `make drill-check-images` | 17 s, ✓ 5 | - |
| `make certs-check` | 1 s, ✓ 5 | - |
| `make etcd-snapshot` | under 1 s, encrypted | - |
| a manual database backup | completed in 10 s (on a standby) | - |
| `make capacity-check` | 1 s, ✓ 4 (worst one node down: 18239 of 19112 MiB) | - |
| `make gitops-down` | 237 s | 215 s |
| `make down` | 8 s | 8 s |
| `scripts/status.sh --check` | 0 s | 0 s |
| Build to a platform that is Synced and Healthy (`make up` and `make gitops-up`) | 956 s, about 16 minutes | 587 s |

`make gitops-up` is slower, most likely because step 6 replaced one control plane and two workers with three control planes and added the backup plugin, three Kyverno admission replicas and more images; per-Application times were not recorded, so this is a likely cause, not a measured one.
