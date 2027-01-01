# Findings

The lab's most useful surprises, one short entry each. The full story is in the linked record.

Each entry ends with a Lodestar line: whether the lesson applies to the Lodestar platform (infra, the template, the deploy repos, or a later phase such as P3), and its status there:
- **applied:** done, with its PR;
- **open:** an item in the planning repo's OPEN;
- **n/a:** does not apply, with the reason.

## Capacity and sizing

### Requests below real use froze a control-plane node
- **Expected:** requests that were a little low would only make scheduling optimistic.
- **Happened:**
  - The Cilium agent requested nothing and used 1.6 GiB.
  - The kube-apiserver requested 512Mi and used 1.7 GiB.
  - The scheduler packed the node, and its kernel spent about 2 of 4 cores reclaiming page cache.
  - containerd and the kubelet starved, and the node stalled for about 3 minutes.
- **Lesson:** every long-running container gets memory and CPU requests from its measured use: 1.1 × the p95 of its working set. A check (`make capacity-check`) proves the requests still fit with any one node down.
- **Record:** [03](0003-upgrades.md), [04](0004-sizing.md).
- **Lodestar:** partly. The template sets CPU and memory requests on every container, but as fixed defaults (backend and frontend 1Gi each), not measured. Neither the infra repo nor GKE has a capacity check. **Open:** measure the app on GKE and add a one-node-down capacity check for Lodestar clusters (new OPEN item) (since 2026-12-10, from the RSS p95: see 'Working set counts page cache charged to the first reader').

### No memory limit let one container take a node
- **Expected:** a container without a memory limit is harmless while the requests fit.
- **Happened:** kubescape's C-0271 flagged every container without a limit (8 resources per environment); on a 3-node laptop lab one runaway takes its node down, as the Cilium and kube-apiserver stall showed.
- **Lesson:** limit = the measured peak x 1.5 (x 2 for the stores and caches that grow with data), rounded up to 64 MiB, never below the request. Peaks are `max_over_time(container_memory_working_set_bytes[7d])` over 19 h of history (2026-12-17); re-measure from [operate.md](../docs/operations/operate.md#memory-limits-how-they-were-set-and-how-to-re-measure). The C-0271 exception stays, narrowed to five Longhorn resources (longhorn-manager, driver-deployer, ui, post-upgrade, uninstall): the chart has no value for their small containers, and a kustomize post-render or a Kyverno mutate is out of proportion for about 60 MiB (Kyverno is also invisible to the scan); longhorn-manager keeps no limit by decision.
- **Limits set:**

  | Container | Namespace | Peak MiB | Factor | Limit |
  |---|---|---|---|---|
  | longhorn-manager | longhorn-system | 212 | none | no limit, by decision (request 272Mi): an OOM kill disrupts every volume on its node, and its history reaches 250Mi |
  | longhorn-global-manager | longhorn-system | 98 | 1.5 | 192Mi (request 48Mi) |
  | secret-init (argocd-redis-secret-init Job) | argocd | none | chart has no default | 256Mi |
  | monitoring-grafana-test (Pod) | monitoring | none | chart has no default | 256Mi |

  No request was lowered. Every other container already had a limit.
  Every container's peak is in the PR #140 description; the containers not listed above already had limits.
- **Record:** PR #140.
- **Lodestar:** n/a for infra (no kubescape gate there yet); the template sets limits on its containers.

### No CPU request starved the Gateway's Envoy
- **Expected:** the Gateway keeps serving while a drain saturates a node's CPU.
- **Happened:** requests failed with 000 during drains.
- **Cause:** a container with no CPU request gets the minimum `cpu.weight` under cgroup v2.
- **Lesson:** a CPU request is a share of the CPU under contention, not only a scheduling hint.
- **Record:** [03](0003-upgrades.md).
- **Lodestar:** already true. The template sets a CPU request on every container (`values.yaml`).

### A pod's memory depends on the node's size
- **Expected:** a controller's memory is a property of the controller.
- **Happened:** moving from 10 to 11 GiB nodes made five controllers look 3 to 4 times bigger. Their own memory (RSS) was 16 to 48 MiB; the rest was active page cache.
- **Cause:** with spare memory, the kernel keeps file pages active, and the working set counts them.
- **Lesson:** split RSS from cache before deciding a container grew. Raise requests from any hour of data, lower them only from a day of it.
- **Record:** [04](0004-sizing.md).
- **Lodestar:** open, part of the Lodestar capacity-check item above.

### A short history understates what fills up over hours
- **Happened:** four requests (Loki, Tempo, the otel cluster collector, argocd-server) were lowered from 1.7 h of data, then reverted.
- **Lesson:** Loki and Prometheus grow for hours, so a request may be lowered only from at least 24 h.
- **Record:** [04](0004-sizing.md).
- **Lodestar:** same as above.

## Kubernetes

### An undrained reboot cost 60 to 100 s, not 10
- **Happened:** a reboot stopped Longhorn together with the database. The primary never terminated, and the node powered off while the database was still Running.
- **Cause:** the kubelet's single shutdown grace pair (30 s, with 10 s for critical Pods).
- **Fix:** grace periods by Pod priority. After it, an undrained reboot cost 4 to 5 s.
- **Record:** [03](0003-upgrades.md).
- **Lodestar:** n/a. GKE manages its nodes' graceful shutdown. P3 inherits it if it runs its own nodes.

### A spread constraint counted the old ReplicaSet
- **Happened:** a rolling update left Kyverno's admission Pods at 2 / 1 / 0 across the nodes.
- **Cause:** `topologySpreadConstraints` without `matchLabelKeys: [pod-template-hash]` counts the old Pods too.
- **Record:** [03](0003-upgrades.md).
- **Lodestar:** **applies to the template.** Its backend and frontend use a hard spread (`DoNotSchedule`, maxSkew 1) without `matchLabelKeys`, so a rolling update on a small cluster can leave Pods Pending. **Applied:** `lodestar-platform/fullstack_template` PR #64.

### One drain took both DNS replicas
- **Happened:** name resolution stopped for 8 s. Both CoreDNS replicas were on the drained node, and there was no PodDisruptionBudget.
- **Fix:** a PDB now. A hard spread comes in step 6 Task 5, because the Talos-owned Deployment has no placement setting.
- **Record:** [app-disruption](app-disruption.md).
- **Lodestar:** n/a for GKE, where kube-dns is managed. The lesson, "check where the system's own replicas land", applies to every platform.

## Networking (Cilium)

### A VIP numbered below the node IPs reset the datapath
- **Happened:** an upgrade lost one request.
- **Cause:** the control-plane VIP was the lowest address on the NIC, so Cilium took it as the node's fallback address. Each VIP move re-initialised that node's datapath.
- **Fix:** the VIP sits above every node IP, and a test enforces it.
- **Record:** [04](0004-sizing.md).
- **Lodestar:** n/a. GKE has no Talos VIP. The lesson, "a floating address on a CNI-selected device is seen as the node's own", applies to any self-managed cluster (P3, Hetzner).

### Default-looking map settings cost 1.4 GiB per node
- **Happened:** the Cilium agent used about 1.6 GiB, 1.37 GiB of it kernel memory for BPF maps.
- **Cause:** a tuning guide's map ratio (0.08) with distributed LRU sizes the maps from node RAM.
- **Fix:** back on the defaults, the agent uses about 490 MiB.
- **Record:** [04](0004-sizing.md).
- **Lodestar:** n/a on GKE (Dataplane V2 is managed). It applies to a self-managed Cilium (P3, Hetzner).

### Node-to-Pod traffic arrived as "world"
- **Happened:** a host-to-Pod policy failed only across nodes.
- **Cause:** libvirt's NAT masqueraded node-to-Pod packets, and `br_netfilter` applies that rule to bridged frames.
- **Fix:** the Pod CIDR now sits inside the libvirt network.
- **Record:** [addons-cilium](addons-cilium.md).
- **Lodestar:** n/a (libvirt only).

## GitOps (Argo CD)

### Sync waves ordered creation, not readiness
- **Symptom:** `make gitops-up` ends with `monitoring (Synced/Degraded)`; the Prometheus object says `storage class "longhorn" does not exist` although `kubectl get sc` lists it now, and no `prometheus-...-0` Pod exists. On an old revision, `rollout restart deploy/monitoring-kube-prometheus-operator` helped.
- **Cause:** Argo CD 3 dropped its built-in health check for Application objects, so every child counted Healthy as soon as it was created.
- **Fix:** a health Lua (`gitops/values/argocd.yaml`), since 2026-12-08.
- **Record:** PR #17.
- **Lodestar:** open (OPEN: "P3 platform GitOps: Argo CD lessons from orrery step 4").

### The root Application stripped its children's finalizers
- **Happened:** the Longhorn uninstall Job never ran.
- **Cause:** the root re-applied each child's manifest, which listed only one finalizer.
- **Fix:** all three finalizers in the manifest.
- **Record:** [addons-longhorn](addons-longhorn.md).
- **Lodestar:** open (the same P3 item).

### A mass sync OOM-killed the controller between Prometheus samples
- **Symptom:** `argocd-application-controller-0` restarts (`OOMKilled`) in the first minutes of `make gitops-up`, and Applications flip between `Unknown` and `Progressing`; the kernel log says `Memory cgroup out of memory: Killed process ... (argocd-applicat)`, `anon-rss:517380kB`.
- **Fix:** request 450Mi, limit 1Gi (`gitops/values/argocd.yaml`), since 2026-12-08 (PR #15).
- **Happened:** five OOM kills under a 512Mi limit, while the 30 s samples showed 353 MiB.
- **Lesson:** a limit must cover peaks shorter than the scrape interval. Read the kernel's log, not only the graphs.
- **Record:** [addons-logs-traces](addons-logs-traces.md).
- **Lodestar:** open (the same P3 item).

### A self-deleting Helm hook Job looped the sync forever
- **Symptom:** `monitoring` sync loops: `waiting for completion of hook batch/Job/monitoring-kube-prometheus-admission-create` or `Resource batch/Job/... is missing`; no Prometheus Pod or PVC.
- **Cause:** the chart's admission webhook comes with a hook Job that is deleted when it succeeds, and Argo CD sometimes misses that it finished.
- **Fix:** the webhook is off (`prometheusOperator.admissionWebhooks.enabled: false`), since 2026-12-07. `tls.enabled: false` goes with it: without it Argo CD cannot render the chart (`prometheusOperator.tls.enabled is true, but neither the certgen job ... nor cert-manager`).
- **Record:** PR #14.
- **Lodestar:** open (the same P3 item).

### Deleting CoreDNS with the other Applications stranded Argo CD
- **Happened:** the first `make gitops-down` since CoreDNS moved to GitOps (#34) timed out after 1202 s. CoreDNS was in wave 0 and was deleted with the other wave-0 Applications. Argo CD's controller reaches its repo-server by Service name, so with no DNS it could not render Kyverno's or Longhorn's PreDelete hooks, and `cnpg`, `kyverno` and `root` stuck deleting. Re-applying `gitops/coredns/` brought DNS back, and the rest drained in 6.5 min.
- **Fix:** `coredns` is sync wave -2, deleted last, since 2026-12-10 (PR #46).
- **Lesson:** whatever a controller needs to finish a deletion (DNS, its own API, a webhook's backend) is deleted last, and a teardown path gets a real run after every move of a base component into GitOps.
- **Record:** [troubleshooting](../docs/operations/troubleshooting.md#make-gitops-down-times-out-applications-stuck-deleting-with-lookup-argocd-repo-server--io-timeout).
- **Lodestar:** P3 platform GitOps. If Lodestar's Argo CD manages any cluster-base component, it goes in the lowest wave so a cascade deletes it last; on GKE, kube-dns is Google's, so this applies only to self-managed DNS. Test the platform's teardown path.

### Argo CD does not sync Endpoints, so etcd had no target
- **Symptom:** no `kube-etcd` job in the Prometheus targets; `ExcludedResourceWarning Resource /Endpoints monitoring-kube-prometheus-kube-etcd is excluded in the settings`.
- **Cause:** etcd is not a Pod, so the chart makes a Service and an Endpoints object, and Argo CD excludes `Endpoints` from sync.
- **Fix:** the chart's etcd part is off and a static scrape job `kube-etcd` points at the control plane IP, port 2381, since 2026-12-07.
- **Record:** PR #14.
- **Lodestar:** n/a: GKE does not expose etcd.

### argocd-server owns the `default` project
- **Symptom:** `make gitops-up` fails with `Apply failed with 3 conflicts: conflicts with "argocd-server"` on `.spec.clusterResourceWhitelist`, `.spec.destinations`, `.spec.sourceRepos`.
- **Cause:** argocd-server creates `default` (everything allowed) at start and owns its spec; our restricted one is another field manager.
- **Fix:** the AppProjects apply, and only that one, uses `--force-conflicts` (`scripts/gitops.sh`), since 2026-12-07: only there is another owner expected, elsewhere a conflict must stay visible.
- **Record:** PR #12.
- **Lodestar:** open (the same P3 item).

### The root Application deleted its own project
- **Symptom:** `make gitops-down` ends `Applications still there after 1200s: root`; `DeletionError: error getting app project "platform"`, and no AppProject is left.
- **Cause:** the AppProjects are resources of the root, which is in the `platform` project: the cascade deleted the project first.
- **Fix:** the AppProjects carry `Delete=false` and `gitops.sh down` deletes them last, since 2026-12-07. A stuck root is freed by putting the projects back ([troubleshooting](../docs/operations/troubleshooting.md#make-gitops-down-hangs-the-root-application-is-stuck-deleting))
- **Record:** PR #12.
- **Lodestar:** open (the same P3 item).

### A PrometheusRule existed and Prometheus never loaded it
- **Symptom:** `LogPipelineSilent` is missing from Prometheus: `kubectl get prometheusrule log-pipeline` exists, but `/rules` has no group `log-pipeline`.
- **Cause:** the chart makes Prometheus select only rules with its release label (`ruleSelector` `release: monitoring`).
- **Fix:** `ruleSelectorNilUsesHelmValues: false` in `gitops/values/monitoring.yaml`, since 2026-12-08. Only the live API shows that a rule is loaded; promtool does not
- **Record:** PR #15.
- **Lodestar:** open (the same P3 item).

### Kyverno's controller registered its webhooks again during the teardown
- **Symptom:** `make gitops-down` ends `webhook configurations remain: ...kyverno-cleanup-validating-webhook-cfg ...kyverno-ttl-validating-webhook-cfg` and exit 1 (seen once, 2026-12-08).
- **Cause:** a controller that still runs can register again what the pre-delete hook removed; with `failurePolicy: Fail` an orphan blocks API calls.
- **Fix:** `down` deletes every webhook configuration whose Service namespace it has just deleted, with a `⚠` line each, since 2026-12-08 ([Kyverno, Uninstalling](https://kyverno.io/docs/installation/methods/#uninstalling-kyverno))
- **Record:** PR #25.
- **Lodestar:** open (the same P3 item).

### `validate` looked for a node directory on the laptop
- **Symptom:** `make gitops-lint` fails with `extensions::file_storage: directory must exist: stat /var/lib/otel-agent: no such file or directory`.
- **Cause:** the collector's `validate` checks the directory on the machine that runs it.
- **Fix:** `create_directory: true` on `file_storage`, since 2026-12-08. Do not create the directory on your own machine
- **Record:** PR #15.
- **Lodestar:** n/a: Lodestar runs no node agent of this kind.

### A chart takes over objects that Argo CD already manages in two commits, not one
- **Expected:** moving an object from a file in git to a chart, in one commit, leaves the object alone.
- **Happened:** in the proof on a throwaway cluster (2026-12-29), the Application `velero` synced the commit before `root` had given it the new source, and `prune` deleted the SecretStore and the ServiceAccount. With `root` first, with the two steps in either order, and with both reverts, nothing was deleted. The same proof for `monitoring` showed the same.
- **Why:** the Application's spec comes from `root`, its objects from its own sources; both follow `main` and refresh by themselves.
- **Fix:** one pull request adds the chart as the last source and keeps the old objects (Argo CD warns about the repeated resource and applies the last one); a second removes them, after the live Application shows the first synced ([openbao.md](../docs/operations/openbao.md#two-stores-come-from-a-chart)). The look between the two: the Application `Synced`, both sources listed, two `RepeatedResourceWarning` lines, the store `Valid` (not around 03:00 UTC, when Velero backs up).
- **Way back:** revert the second pull request, wait until the Application is `Synced`, then revert the first; never both at once. After the first one's revert it can show `ComparisonError: ... set kind to secret-manager, openbao or infisical` until `root` has taken the source out; nothing is deleted meanwhile.
- **Lesson:** an object never leaves one source and arrives in another in the same commit when a parent Application holds the list of sources.
- **Record:** the pull requests that move the stores of `velero` and `monitoring` to the chart `secret-store`.
- **Lodestar:** applies: the deploy repository has the same parent and child shape (P4). **Open:** say so in its runbook.

### The database's store stays a file, not a chart
- **Expected:** `gitops/app-db` takes the chart `secret-store` like the other namespaces.
- **Happened:** decided against (2026-12-29).
- **Why:** the database's Application would then depend on `ghcr.io` for every sync, for about 20 lines.
- **Lesson:** a chart is worth taking where its dependency costs less than the lines it replaces.
- **Record:** this entry.
- **Lodestar:** n/a: a choice about this lab.

## Policy (Kyverno)

### A fail-closed webhook blocked the database failover
- **Happened:** the CloudNativePG operator's `primary` label patch went through a fail-closed image-policy webhook while Kyverno's only admission replica was on the drained node. The app's health stayed 503 for 88 s after a 4 s switchover.
- **Fix:** two admission replicas with a PDB, spread one per node. Planned next: `matchConditions` so that label-only updates skip the webhook.
- **Record:** [app-disruption](app-disruption.md).
- **Lodestar:** applied in docs: the docs site and ROADMAP say P3's Kyverno runs three admission replicas. The `matchConditions` hardening is open.

### cosign v3 signatures are bundles, not `.sig` tags
- **Happened:** the `sha256-<digest>.sig` tag returned 404. cosign v3 stores a Sigstore bundle as an OCI referrer.
- **Fix:** Kyverno's `ImageValidatingPolicy` verifies the bundle.
- **Record:** [addons-kyverno](addons-kyverno.md).
- **Lodestar:** already right. The template's docs verify the cosign 3 bundle format, with no `.sig` tag.

### A policy scoped to its own images let every other image pass
- **Happened:** with only the template's glob, a busybox Pod was skipped, and so it passed.
- **Fix:** match every image, and allowlist the rest.
- **Record:** [addons-kyverno](addons-kyverno.md).
- **Lodestar:** open (P3 policies).

### The Argo CD root was left on a merged feature branch
- **Happened:** the root Application still tracked `feat/sizing`, a branch already squash-merged, so a merge to `main` would not have reached the cluster. Found when planning a handover; `make gitops-up REVISION=main` re-pointed it.
- **Lesson:** after a merge, check the root's `targetRevision`. Merging is not deploying.
- **Record:** [07](0007-dead-nodes.md).
- **Lodestar:** **open** for the deploy repos and infra: a runbook step or a pipeline check that the GitOps root tracks the default branch after a merge.

## Database (CloudNativePG)

### The operator refuses a bare image digest
- **Happened:** "Can't use just the image sha".
- **Fix:** use `tag@digest`.
- **Record:** [addons-cnpg](addons-cnpg.md).
- **Lodestar:** n/a. Lodestar runs no CloudNativePG; the template ships its own PostgreSQL StatefulSet.

### `kubectl cnpg psql` ignores `--kubeconfig`
- **Expected:** the plugin uses the kubeconfig given on its command line.
- **Happened:** `psql` runs a plain `kubectl exec` that does not get `--kubeconfig`, so it reached whatever `KUBECONFIG` or `~/.kube/config` named, the wrong cluster.
- **Fix:** export `KUBECONFIG` for plugin calls. The scripts do it themselves, with a test, and `writer-verify` uses `kubectl exec` directly.
- **Lesson:** for a kubectl plugin that shells out, check which cluster it reached before trusting its output.
- **Record:** [07](0007-dead-nodes.md), [troubleshooting](../docs/operations/troubleshooting.md#kubectl-cnpg-psql-reaches-the-wrong-cluster-it-ignores---kubeconfig).
- **Lodestar:** n/a for the plugin (Lodestar runs no CloudNativePG). The habit applies as a review rule for runbooks that call plugins: show `KUBECONFIG` explicitly.

### A fixed archive path breaks the first backup after a rebuild
- **Happened:** the ObjectStore wrote to `<bucket>/orrery` for every build. A rebuilt `app-db` would meet the previous build's WAL there, and the empty-archive check ("Expected empty archive") would fail archiving and backups. Caught before the rebuild, by reading the config.
- **Fix:** each build archives under `orrery/<build id>`, the first 8 characters of the `kube-system` UID; older builds' paths stay for restores.
- **Older objects:** only an ObjectStore made before this fix has the fixed path; `make gitops-up` writes the new one.
- **Lesson:** a path that outlives the cluster needs the cluster's identity in it.
- **Record:** [operate](../docs/operations/operate.md), [troubleshooting](../docs/operations/troubleshooting.md).
- **Lodestar:** **open** (GCS paths for Lodestar's database backups need the same per-cluster prefix; OPEN item "Lodestar backups are not off the cluster yet").

## The app (the template)

### A keep-alive race gave one 503 in 4500 requests
- **Symptom:** a request fails with a `503` after a few milliseconds, one in thousands; Hubble shows the frontend answering and its log has nothing.
- **Cause:** Next closes idle connections after 5 s, while Envoy keeps upstream connections for 60 s and reused one just closed.
- **Fix:** `KEEP_ALIVE_TIMEOUT` longer than the proxy's: `"75000"`, in milliseconds (`"75"` gave `timeout=0`), in `gitops/values/app.yaml`, since 2026-12-09. Check: the response header says `keep-alive: timeout=75`.
- **Record:** PR #29.
- **Lodestar:** applied. Template #59 set `KEEP_ALIVE_TIMEOUT` to 75 s for the frontend (the backend already used 75 s), which covers an Envoy with a 60 s idle timeout. On GKE, Google's load balancer reaches the Pods directly and keeps idle connections for a fixed 600 s, and Google recommends 620 s on the server. **Applied:** `lodestar-platform/fullstack_template` PR #66 raises both servers to 620 s.

### The migration Job runs again after 24 h under Argo CD
- **Cause:** `ttlSecondsAfterFinished` deletes the finished Job, and self-heal re-creates it.
- **Fix:** a checksum-named Job.
- **Record:** [app](app.md).
- **Lodestar:** applied in the template's main (PR #56, `migration.jobName: checksum` and a configurable TTL); it waits for the v4.6.0 release.

### A ConfigMap edit never reached the Pods
- **Cause:** environment variables are read at container start, and no checksum annotation changed.
- **Record:** [troubleshooting](../docs/operations/troubleshooting.md).
- **Lodestar:** already true for the ConfigMap (`checksum/config`), and template #59 added a test that keeps it. A Secret change does not roll the Pods. **Applied:** template PR #68 (2026-12-10: `checksum/secret` on the backend when the chart renders the Secret).

### The chart could not hand the node's IP to the backend
- **Happened:** traces could not go to the node-local collector.
- **Fix:** traces go through a Service instead.
- **Record:** [app](app.md).
- **Lodestar:** applies to the template: the chart has no downward-API `HOST_IP`. **Applied:** template PR #68 (`HOST_IP` from `status.hostIP` on the backend and the frontend).

### The readiness log hides the database error
- **Happened:** it logs only `database_unreachable`, which slowed the drain investigation.
- **Lodestar:** applied. `health.py` swallowed the exception. **Applied:** `lodestar-platform/fullstack_template` PR #65 logs the exception class.

## Recovery (etcd)

### Restoring etcd brings back the cluster's past, not the data's
- **Happened:** etcd recovered to the snapshot's moment in 9 min 23 s: a deleted object came back, and a newer one vanished. The database stayed on Longhorn's disks, outside etcd.
- **Record:** [05](0005-etcd-recovery.md).
- **Drill B:** every system disk was lost and rebuilt from code, then recovered in 12 min 45 s, with all 200 rows intact and no new etcd bootstrapped.
- **Lodestar:** n/a on GKE, which manages etcd. For self-managed clusters (P3, Hetzner), the scripts and both drills carry over: open (P3).

### Right after a restore, "all green" is the snapshot's green
- **Happened:** after both recoveries, `make gitops-status` showed every Application Synced and Healthy for about 4 minutes. It then dropped to 11 of 17 before it healed.
- **Cause:** the Applications' status objects came back with etcd, from the snapshot's moment, until Argo CD reconciled them again.
- **Lesson:** after a restore, trust a status only once it was reconciled after the recovery.
- **Record:** [05](0005-etcd-recovery.md).
- **Lodestar:** open (P3 Argo CD, the same item as above).

### Replacing a VM's system disk in code needs a restart
- **Happened:** `tofu apply -replace` of the root volumes left the VMs running on the old, unlinked disks.
- **Lesson:** the procedure is replace, hard power-off and start, re-apply the node config, then recover.
- **Record:** [05](0005-etcd-recovery.md).
- **Lodestar:** n/a (libvirt). The lesson for any IaC is that a replaced resource under a running consumer may not take effect until that consumer restarts.

### Restoring from the off-site copy must not source the credentials
- **Happened:** the restore runbook sourced `backup-s3.env` into an interactive shell, against the repo's rule that the file is read only as data.
- **Fix:** `make etcd-offsite-fetch` (PR #57, merged as 88e2cc8) downloads, checks, decrypts into a mode-700 directory and reads the newest copy; with `--build` it needs no cluster.
- **Record:** [14](0014-offsite-restore.md).
- **Lodestar:** **applied (PR #57).** Script the restore, so credentials are never sourced into an interactive shell.

### The kept-copies list was empty below the limit
- **Happened:** with fewer than 7 copies the list of kept copies printed nothing: bash's `${a[@]: -7}` is empty on a shorter array.
- **Fix:** PR #57, with tests for 1 and 9 copies.
- **Record:** [14](0014-offsite-restore.md).
- **Lodestar:** **applied (PR #57).** Test retention code at sizes below and above the limit.

### A restore that says Completed may carry a warning nobody read
- **Happened:** the Velero restore was `Completed` with 1 warning and 0 errors. Velero keeps the results in object storage; reading them needs the `velero` CLI (not pinned) or a DownloadRequest.
- **Status:** open; the 4 restored objects and the identical ConfigMap data were the evidence.
- **Record:** [14](0014-offsite-restore.md).
- **Lodestar:** **open.** Make the restore result readable with the pinned tools before relying on "Completed".

## Certificates (Talos and Kubernetes CAs)

### Talos 1.14 does not serve the machine config as a file
- **Happened:** `talosctl read /system/state/config.yaml` answered NotFound, so the first drill stopped before changing anything.
- **Fix:** read the `MachineConfig` resource: `talosctl get machineconfig v1alpha1 -o yaml`, its `.spec` (31 documents).
- **Record:** [06](0006-certificates.md).
- **Lodestar:** n/a (a Talos detail). It applies to P3 or Hetzner if they run Talos.

### `talosctl rotate-ca` prints the CA keys
- **Happened:** it prints the old and new CA certificates and private keys on stdout. The second drill's output reached a transcript.
- **Fix:** the script writes its output to a private file and prints only a ✓ or ✗. The CAs of that run were rotated again.
- **Lesson:** never run it by hand without redirecting its output.
- **Record:** [06](0006-certificates.md).
- **Lodestar:** applies to any Talos platform (P3, Hetzner): run it only through a script that hides its output. Open (P3).

### Pods keep the old Kubernetes CA in memory
- **Happened:** after a Kubernetes CA rotation, in-cluster clients logged `x509: certificate signed by unknown authority`. Some healed by crashing; others failed for good (the Argo CD controller logged about 12 700 lines in 2 minutes).
- **Fix:** restart them in order: kube-system first, the admission controller before the workloads it admits, an operator before what it manages, and never Longhorn's instance-manager or engine-image Pods. `make certs-restart` does this.
- **Record:** [06](0006-certificates.md).
- **Lodestar:** applies to P3 (a self-managed cluster). On GKE the provider rotates the CA. Open (P3).

### The provider's import sets `talos_version` to `"v1.3"`
- **Happened:** after importing `talos_machine_secrets` (provider v0.12.0), the next plan updated it in place, with `machine_secrets` unknown.
- **Fix:** `ignore_changes = [talos_version]` on the resource, because the secrets are generated once.
- **Record:** [06](0006-certificates.md).
- **Lodestar:** applies to any Talos root that imports its secrets (P3). Open (P3).

### CloudNativePG restarts the primary in place by default
- **Happened:** a rolling restart with 2 instances restarted the primary where it ran (`primaryUpdateMethod: restart`, the default), and the app gave 503 for about 32 s.
- **Fix:** `switchover` should cut this. It is not measured yet: Task 8 does it with the probe.
- **Record:** [06](0006-certificates.md).
- **Lodestar:** n/a. The template uses no CloudNativePG Cluster. An orrery follow-up only.

### A Talos CA ends 3 days before its anniversary
- **Happened:** a CA lasts 87600 h, which is 3650 days, so leap days make it end 3 days before the 10-year anniversary. A same-day rotation therefore keeps the same NotAfter.
- **Lesson:** to prove a rotation, compare the fingerprint or the issue date. `make certs-check` prints the issue date.
- **Record:** [06](0006-certificates.md).
- **Lodestar:** n/a (a Talos detail).

## Losing a node

### A client-go client keeps a dead API connection for about 45 s
- **Expected:** when a control-plane node died, the controller-manager would take over leader election within the lease's 15 s.
- **Happened:** the new leader took 53 s. Its lease reads went through KubePrism and timed out until it finally got a working connection. etcd had kept quorum and its leader.
- **Cause:** client-go checks an idle HTTP/2 connection with a ping: 30 s read-idle plus 15 s ping timeout, so about 45 s before it gives up on a connection to a dead API server.
- **Fix:** `HTTP2_READ_IDLE_TIMEOUT_SECONDS=10` and `HTTP2_PING_TIMEOUT_SECONDS=5` on the controller-manager, the scheduler, and the Cilium agent and operator. The takeover took 14.6 to 17.3 s after it.
- **Lesson:** a client's idea of "dead" is its own timer, not the server's lease. Look for the client's health check before blaming the server.
- **Record:** [07](0007-dead-nodes.md).
- **Lodestar:** n/a on GKE: Google runs the control plane and its clients. It would apply to a self-managed control plane (P3, Hetzner): the same two variables in its controller-manager and scheduler settings.

### A new controller-manager leader restarts every node's grace clock
- **Expected:** a dead node is NotReady 50 s after its last heartbeat.
- **Happened:** NotReady came at the leader's takeover plus 50 s: 104 s in drill B, when the leader had died too, against 50 s when it survived.
- **Cause:** a newly elected node lifecycle controller logs `Missing timestamp for Node. Assuming now as a timestamp`, so it starts every node's clock at its own start.
- **Lesson:** the time to NotReady is the takeover plus the grace period, whenever the leader is on the lost node. Everything that waits for NotReady (endpoints, Pods, a database failover) inherits it.
- **Record:** [07](0007-dead-nodes.md).
- **Lodestar:** n/a on GKE (managed control plane). Applies to a self-managed cluster (P3): measure the takeover before setting `node-monitor-grace-period`.

### KubePrism keeps dead connections, and the survivors' kubelets stall about 40 s
- **Expected:** a survivor's heartbeat keeps its 10 s rhythm while a peer is lost. One sample (10.4 s) said so, and the grace period was lowered to 30 s on it.
- **Happened:** two later drills showed survivors' heartbeat gaps of 37.5 s and 40.7 s, above the 30 s. The nodes stayed Ready only because the leader had died as well. The 30 s was reverted.
- **Cause:** KubePrism, Talos's local API load balancer, stops sending new connections to a dead upstream only after its health checks fail (every 20 s, 15 s timeout), and never closes the connections it already proxied. Its upstream sockets time out after 30 s. The control-plane kubelets use it.
- **Lesson:** the grace period must stay above the survivors' longest stall (about 41 s), so 50 s only just clears it. Do not lower it before the stall itself is shortened. Talos 1.15 lists KubePrism recovery fixes; the kubelet's HTTP/2 environment is another lever; neither was tried.
- **Record:** [07](0007-dead-nodes.md).
- **Lodestar:** n/a on GKE. A P3 cluster on Talos inherits it: keep the default grace period.

### Talos's VIP failover is about 60 s by design
- **Expected:** `kubectl` through the VIP answers within 60 s of a node loss.
- **Happened:** 53 s, 62.4 s and 62.4 s.
- **Cause:** the VIP is an etcd lease. Talos v1.14.7 makes its session with no TTL, so etcd's default 60 s applies, and no machine config field changes it. Talos's documentation says up to a minute after a crash. In-cluster clients use KubePrism, so only administrators wait.
- **Lesson:** use a surviving node's IP meanwhile (the runbook). A fair mark is "the VIP within about 65 s, a survivor's IP at once".
- **Record:** [07](0007-dead-nodes.md), [operate](../docs/operations/operate.md#the-vip-does-not-answer-after-a-node-loss).
- **Lodestar:** n/a. GKE has a managed API endpoint; a Hetzner cluster would use the provider's floating IP or load balancer, not Talos's VIP.

### The Cilium L2 lease: faster failover, a blip at every upgrade
- **Expected:** with a 5 s lease (5 s / 3 s / 1 s, from 15 s / 10 s / 2 s) the Gateway's address would move within about 7 s of a node loss.
- **Happened:** it moved after 17.0 s in the one drill that tested it (B3), the same 17 to 20 s as the controller-manager and the scheduler, while etcd re-elected in 1.1 s. The shorter lease is a trade: the API restarts for about 8 s during `upgrade-k8s`, which is longer than the 3 s renew deadline.
- **Lesson:** a lease value is only as fast as the client that renews it; the 15 s HTTP/2 detection probably bound the agent (not isolated). Re-measure the upgrade at the next one and watch the probe for the 5 s blip.
- **Record:** [07](0007-dead-nodes.md), [operate](../docs/operations/operate.md#upgrade-kubernetes).
- **Lodestar:** n/a. GKE and Hetzner put a cloud load balancer in front of the Gateway; L2 announcements are for bare-metal labs.

### Talos's `upgrade-k8s` prunes the manifests you disable
- **Expected:** `KubeCoreDNSConfig` `enabled: false` stops Talos rendering CoreDNS and leaves the running objects alone.
- **Happened:** the node side deleted nothing, but a plain `talosctl upgrade-k8s` deletes every object of Talos's inventory that it no longer renders: all six CoreDNS objects. The dry run showed six `Pruned` lines.
- **Fix:** remove the six keys from the inventory ConfigMap once, then check that the dry run prints nothing. Removing the annotation does not help, and `--manifests-no-prune` leaves the keys in.
- **Lesson:** read the dry run of any upgrade after changing what Talos renders, and never run the real one while it lists a delete.
- **Record:** [07](0007-dead-nodes.md), [operate](../docs/operations/operate.md#one-time-coredns-moved-to-argo-cd-done-on-2026-12-10).
- **Lodestar:** n/a on GKE (no Talos). A P3 Talos cluster that disables a bootstrap manifest needs the same inventory step, in its runbook.

### Moving CoreDNS to GitOps without a bootstrap deadlocks a rebuild
- **Expected:** once Argo CD owns CoreDNS and Talos stops creating it, a rebuilt cluster would deploy it like any other Application.
- **Happened:** found in review, before any rebuild: a fresh cluster has no DNS, Argo CD's repo-server cannot reach GitHub, and CoreDNS is never deployed.
- **Fix:** `make gitops-up` applies `gitops/coredns/` itself when the Deployment is missing and waits for a ready `kube-dns` endpoint.
- **Lesson:** whatever the GitOps controller needs in order to start (DNS, the network) cannot be deployed by it. Give it a bootstrap step, and a test of a rebuild.
- **Record:** [07](0007-dead-nodes.md), [troubleshooting](../docs/operations/troubleshooting.md#a-fresh-build-has-no-dns-argo-cd-cannot-reach-the-repository).
- **Lodestar:** n/a on GKE (kube-dns is managed). **Open** for P3: any component Argo CD itself depends on needs a bootstrap step in the infra repo.

### A fail-closed webhook stalls creates for 10 s while its Pod's node is dead
- **Expected:** with three admission-controller replicas, losing one node would not be seen by the API.
- **Happened:** until the node was NotReady, the Service still listed the dead Pod. A call that picked it waited the webhook's 10 s timeout, then was refused (`failing closed ivpol.mutate.kyverno.svc-fail`, A2 03:49:27; Longhorn's `validator.longhorn.io`, B3 04:10:53). Kyverno's `monitor-webhooks`, suspected first, was harmless: it sees only Kyverno's own health Lease and failed open once (B3 04:10:33).
- **Cause:** endpoints stay until NotReady (about 50 s after the takeover), and a webhook's timeout is 10 s whatever the replica count.
- **Lesson:** a fail-closed webhook adds 10 s to each affected request for as long as a dead endpoint is listed. Scope such a webhook narrowly (here the policy matches only namespace `app`). Do not shorten the global `--webhookTimeout`: it would cut the image-verification calls, which fail closed and do registry lookups.
- **Record:** [07](0007-dead-nodes.md), [troubleshooting](../docs/operations/troubleshooting.md#pod-creates-fail-with-failing-closed-and-a-10-s-timeout-while-a-node-is-down).
- **Lodestar:** open to check, partly. The template ships example Kyverno policies (`deploy/policies/kyverno-verify-images.yaml` and `kyverno-deny-image-aliases.yaml`, both `failurePolicy: Fail`), but its chart does not install Kyverno; the infra repo (OpenTofu GKE and Cloudflare) has no Kyverno or webhook of its own. Whether a Lodestar cluster runs them depends on the cluster that installs them, and I cannot tell from these repos. A cluster that installs those policies should scope them to the app namespaces and spread the replicas over nodes, as here. **Applied:** template PR #68 (`wiki/admission-control.md` now covers a node that dies, not only one that is drained).

### A plugin on the database's failover path must be highly available
- **Expected:** the Barman Cloud plugin only ships backups, so losing its node would not touch a failover.
- **Happened:** the plugin ran one replica, on the node that lost power. CloudNativePG stopped reconciling app-db, failover included (`cannot proceed to reconciliation due to an error while interacting with plugins`), until the plugin Pod was evicted after 300 s. The new primary came after about 6 min 23 s instead of 91 s.
- **Fix:** 2 replicas, a hard hostname spread and a PDB (PR #41).
- **Lesson:** anything the operator calls on every reconcile is on the failover path, so it needs the database's own availability.
- **Record:** [09](0009-lost-storage-node.md).
- **Lodestar:** open (OPEN: "Lodestar backups are not off the cluster yet"). If Lodestar's CloudNativePG uses the Barman Cloud plugin, run it with 2 replicas and a PDB.

### Longhorn deletes a lost node only in one order
- **Happened:** Longhorn refuses to delete a node while `allowScheduling` is true, while failed replicas are on it, and while the Kubernetes Node exists.
- **Fix:** delete the Node, delete its failed replicas, set `allowScheduling=false`, then delete the Longhorn node.
- **Record:** [09](0009-lost-storage-node.md).
- **Lodestar:** n/a. Lodestar on GKE uses Persistent Disk, not Longhorn.

### A lost node's volumes wait 6 minutes to detach without the out-of-service taint
- **Happened:** Prometheus, Loki and Tempo waited for the attach-detach controller's 6-minute force-detach, and monitoring was down about 15 min. With `node.kubernetes.io/out-of-service=nodeshutdown:NoExecute` the attachments were gone in 10 s.
- **Lesson:** set the taint only for a machine confirmed off.
- **Record:** [09](0009-lost-storage-node.md).
- **Lodestar:** n/a. GKE node auto-repair recreates the VM, and Persistent Disk attachments follow it.

### Nothing rebalances spread Deployments after a node rejoins
- **Happened:** after one node loss, 2 of 3 CoreDNS sat on one node. The next loss took both, and the writer saw sporadic failures (about 1 %) while one CoreDNS served alone. The DNS failure mode is not proven: it is a correlation over two runs.
- **Fix:** a rebalance step by hand in the runbook. Open: `nodeTaintsPolicy: Honor` and a descheduler.
- **Record:** [09](0009-lost-storage-node.md).
- **Lodestar:** open. GKE node repairs and upgrades skew spreads the same way, so a descheduler belongs in the platform design.

### switchover halves a rolling restart's errors; synchronous replication was not needed at this load
- **Happened:** `primaryUpdateMethod: switchover` took a rolling restart from 16 to 7 failed probe seconds. Asynchronous replication lost no acknowledged write in two node losses at about 5 writes/s, so by the rule agreed beforehand app-db stays asynchronous.
- **Record:** [09](0009-lost-storage-node.md).
- **Lodestar:** open. The platform's CloudNativePG defaults should be switchover, with synchronous replication decided per project by its write load.

## Checks and evidence

### Every UI needed its own terminal and its own command
- **Happened:** following the end-to-end runbook, each web UI needed its own `kubectl port-forward` in its own terminal, and what to look at in each was spread over two runbooks.
- **Fix:** `make ui-open` / `make ui-list` (`scripts/ui.sh`) reach all of them in one command, reuse a forward that is already open, restart one that stops and stop only what they started; `docs/operations/uis.md` explains each UI. PR #128.
- **Lodestar:** applies as a pattern for any platform with several UIs: one command and one page. Not yet applied there (no open item).

### The Python files had no linter, formatter or type checker
- **Happened:** `scripts/compare_configs.py`, `scripts/safe_extract.py` and `tests/docs_check.py` were checked only by the tests that run them. Eleven functions had no type hints, and an unused import or a wrong argument type would have passed `make scripts-check`.
- **Fix:** `ruff check` and `ruff format --check` (rule sets E, F, W, I, B, UP, S) and `mypy --strict` are steps of `make scripts-check`, both pinned (`tools/pins.tsv`, `tools/requirements/mypy.txt`); `make scripts-fmt` applies the fixes; each step refuses to pass over zero files. PR #129.
- **Lodestar:** applies to any repo with Python files; the template and infra already run ruff and mypy. No open item.
- **Record:** PR #129.

### A linter passed while checking nothing
- **Happened:** kubeconform reported `0 resource found` on every step. It reads only files ending in `.yaml`, `.yml` or `.json`, and the bare `mktemp` files were skipped.
- **Fix:** `--suffix=.yaml`, and a floor on the resource count.
- **Record:** [troubleshooting](../docs/operations/troubleshooting.md).
- **Lodestar:** already safe. The template renders to files with a `.yaml` suffix. A floor on the resource count: **applied**, template PR #68 (its render-floor check, floor 27).

### A read-back reported "clean" when libvirt could not be listed
- **Happened:** `status.sh --check` swallowed every virsh error, so an unreachable libvirt printed "no orrery- leftovers" and exited 0.
- **Cause:** `|| true` around each listing turned an error into an empty answer.
- **Fix:** a failed `list`, `net-list` or `pool-list` is a `✗ libvirt could not be listed` with exit 1; volumes are listed only when `orrery-pool` exists (a missing pool is still the clean case). PR #71.
- **Lodestar:** applies as a review rule for every repo: a check that hides its tool's errors cannot fail. No code change.

### A node was reported "off" when its state could not be read
- **Happened:** `stop.sh` and `start.sh` read `virsh domstate`; with libvirt unreachable, `stop.sh` printed "is already off" and `start.sh` aborted unexplained.
- **Cause:** any `domstate` error counted as "not running".
- **Fix:** "failed to get domain" (undefined domain) is still off, so `make stop` after a partial teardown works; any other error is `✗ <node>: virsh domstate failed` with exit 1. PR #72.
- **Lodestar:** applies as a review rule for every repo: an error from a state probe is not an answer. No code change.

### Three small bugs: a node name in a yq expression, two copies of the command printer, and no authentication check
- **Happened:** `etcd.sh` built a yq expression by pasting the node name into it, so a name with a quote broke the expression. `run` (common.sh) and `show` (certs.sh) each carried their own copy of the masked `▶` printer. `ovh-preflight.sh` with bad credentials printed one `✗` per check, each with a different symptom.
- **Cause:** string interpolation into a query language; a copied block instead of a shared function; no cheap probe of the credentials before the checks that depend on them.
- **Fix:** `etcd.sh` hands the name to yq through `strenv`. `_print_cmd` in `scripts/lib/common.sh` is the one printer; `run` and `show` both call it (`show` still runs its own command, because it carries a redirection; its output is unchanged). `ovh-preflight.sh` runs `openstack token issue -f value -c id` first: a failure is one `✗ OpenStack authentication failed (check the credentials file)` with exit 1, no openstack stderr and no further checks; the token is never printed. PR #74.
- **Lodestar:** applies as review rules for every repo: pass values to a query through the tool's own variable mechanism, not by string; one function for one output format; probe authentication once before the checks that need it. No code change.

### A failed `tofu output` left an empty client file
- **Happened:** `cluster.sh up` and `machines.sh up` (ovh) wrote `talosconfig`, `kubeconfig` and `endpoints.json` straight to their final paths; a failing `tofu output` (or `jq`) truncated the file to an empty mode-600 file, and the old one was gone.
- **Cause:** the shell redirection opens (and empties) the target before the command runs, and a pipeline's status was the last command's.
- **Fix:** `write_private FILE CMD...` in `scripts/lib/common.sh` writes a mode-600 temp file in the same directory and renames it only when every stage succeeded; on failure the temp file is removed, the old file stays (or none), and the script dies naming the file. PR #73.
- **Lodestar:** applies as a rule for every script: write generated files to a temp file in the same directory and rename on success. No code change.

### Evidence that cannot fail proves nothing
- **Happened:**
  - A test file "survived" a restart because the Pod rewrote it at every start.
  - A file on `/var/mnt/longhorn` was on the system partition, not the data disk.
  - A row count matched because the table was empty.
- **Lesson:** design every check so that it could fail. Write from outside, read from the host, and seed data before the drill.
- **Record:** [addons-longhorn](addons-longhorn.md), [data-disk](data-disk.md), [05](0005-etcd-recovery.md).
- **Lodestar:** applies to every repo's tests as a review rule. Status: a review rule for every repo; no code change.

### A chart's example limit is not a size
- **Happened:** Grafana was OOM-killed under the chart's 256Mi example. It peaked at 391 MiB while installing its default plugins at start.
- **Record:** [troubleshooting](../docs/operations/troubleshooting.md).
- **Lodestar:** open (monitoring in P3).

### A locale-dependent `sort` in a test passed locally and failed in CI
- **Happened:** a test compared the sorted list of CoreDNS object names with a fixed string in the laptop's `en_US` order. CI's locale is `C`, which orders differently, and the test failed there only.
- **Fix:** `LC_ALL=C sort`, which passes in both. A fresh clone with `env -i`, `LC_ALL=C.UTF-8` and only CI's tools (`make tools scripts`) is now run before a push.
- **Lesson:** run every CI step in a runner-like sandbox before calling anything green.
- **Record:** none beyond this entry (found in the task's own PR checks).
- **Lodestar:** **applied**, infra PR #51 and template PR #67: their tests no longer compare a bare `sort` (or `ls`, `uniq`) to a fixed string. Run the CI-parity check before each push.

### One sample is not a bound
- **Happened:** the survivors' heartbeat gap was 10.4 s in one drill, so `node-monitor-grace-period` was set to 30 s. Two later drills had gaps of 37.5 s and 40.7 s. The setting was reverted to the default before it could mark a healthy node NotReady.
- **Lesson:** before a timeout protects something, take the distribution (every renewal of every survivor over several drills), not the one run that fits. A passing drill says nothing about its tail.
- **Record:** [07](0007-dead-nodes.md).
- **Lodestar:** applies as a review rule for every repo (any threshold set from one measurement). No code change.

### Working set counts page cache charged to the first reader
- **Happened:**
  - Per container the working set over-reads up to 9 times (hubble-ui backend 76 MiB against RSS 8), and it drops when the kernel reclaims the cache; a replacement Pod reads a third.
  - 13 of 27 containers failed the 24 h request check on it.
  - This reverses the earlier choice (sizing PR #31), which judged the working set because the kubelet ranks Pods for eviction by working set against request. The cost now is a warning: under node pressure a cache-heavy Pod is evicted first. Prometheus keeps a request over its working set for that reason.
- **Lesson:** size requests from RSS, and use the working set for the over-request (lowering) side only.
- **Record:** [04](0004-sizing.md).
- **Lodestar:** P3 capacity guidance for GKE. The VerticalPodAutoscaler recommends from the working set, so its memory recommendations over-read the same way; review them against RSS.

### A drill inside the measurement window sets the p95
- **Happened:** the lost-node drill ran 3 h inside a 24 h window. That is 12 % of the samples, more than the 5 % tail the p95 ignores, so the drill set the p95 of the cilium-agent and the app backend.
- **Lesson:** measure outside drills, or read the hours.
- **Record:** [04](0004-sizing.md).
- **Lodestar:** capacity reviews exclude incident and load-test windows.

### The lowering warning looks at current replicas only
- **Happened:** otel-cluster reads 31 MiB now, but a replaced Pod ran at 206 MiB within the window. The warning would have invited a cut to 48 MiB.
- **Lesson:** a lowering judges the highest p95 of every Pod the workload had in the window, not only the ones running now.
- **Status:** not fixed here; an OPEN item.
- **Record:** [04](0004-sizing.md).
- **Lodestar:** any right-sizing tool must judge a workload's replaced Pods too.

### Prometheus holds 178k head series, half from the API server job
- **Happened:** 177,974 head series, 90,075 from the API server job. The four biggest names are API server and etcd histogram buckets. RSS p95 is about 1 GiB.
- **Lesson:** count the series by job before sizing Prometheus; in a small cluster most series can be histogram buckets that nobody reads.
- **Status:** a series cut is an OPEN item.
- **Record:** [04](0004-sizing.md).
- **Lodestar:** a cardinality budget for the platform's Prometheus; drop histogram buckets no rule or dashboard uses.

### A stale CA file after a rebuild failed every probe request
- **Happened:** the 2026-12-11 rebuild made a new lab CA, but `~/.local/state/orrery/orrery-ca.crt` still held the 2026-12-10 one (subject key ID `78:11...` against the served certificate's authority key ID `33:62...`). `make probe-run` failed all requests with curl 60 until `make ca-export`.
- **Fix:** PR #57: `gitops-up` exports the CA at its end, and the probe hints at `make ca-export` on curl 60.
- **Record:** [14](0014-offsite-restore.md).
- **Lodestar:** **applied (PR #57).** Export trust anchors as part of every rebuild, and make probes name the stale-trust case.

### A drill that ignored a step's exit code ran without its probe
- **Happened:** the first drill run called `make probe-run` without `DURATION`, which exits 2 at usage. The drill went on; the probe ran in the second run.
- **Lesson:** a drill script checks each step's exit code, not only its output.
- **Record:** [14](0014-offsite-restore.md).
- **Lodestar:** **applied** in the second drill run (the script checks the probe's exit code). Drill scripts check each step's exit code, not only its output.

### OVHcloud's security-group quota of 0 is enforced on a new project
- **Happened:** a new project in UK1 had the network quota `security_groups` 0 and `security_group_rules` 0 (the default group uses 1 and 20). A probe's `security group create` returned 409 "Quota exceeded for resources: ['security_group']". OVHcloud's paid quota levels do not cover security groups; a support request does.
- **Fix:** decision 10, PR #59: no public node addresses, every inbound connection through the load balancer's owner-only listeners, and `OVH_SECURITY_GROUP=on|off`. The preflight now checks the network quota. The support request is open.
- **Record:** 13 (step 7, the OVHcloud rebuild; to be written).
- **Lodestar:** **applied (PR #59).** The preflight reads every quota the design needs, network quotas included, and the only way in is an allow-listed load balancer.

### OVHcloud refuses a gateway router with an explicit QoS policy
- **Happened:** the first live apply of the allow-list check failed with a 403 PolicyNotAuthorized on the router create. The same create without the policy works, and OVHcloud gives the gateway `small_router` by itself.
- **Fix:** PR #60: the router sets no policy, and a `check` block reads back that it is `small_router`.
- **Record:** 13 (step 7, the OVHcloud rebuild; to be written).
- **Lodestar:** **applied (PR #60).** Use the provider's documented default and verify the outcome with a check, rather than forcing a value that its policy may refuse. Read the provider's public issue tracker when an API refuses something its guide describes.

### libvirt's AppArmor refused a volume-type disk's base image
- **Happened:** the local transport proof's VM, with `<disk type='volume'>`, failed to start: "Could not open '<base image>': Permission denied". `type='file'` with an explicit `backingStore` (as `machines/` writes it) started.
- **Lesson:** on AppArmor hosts, give libvirt file disks with the backing chain spelled out.
- **Record:** 13 (step 7, the OVHcloud rebuild; to be written).
- **Lodestar:** not applicable: libvirt is the lab only.

### Talos v1.14 refuses .machine.install next to the UnattendedInstallConfig document
- **Happened:** the proof's config patch set `machine.install.disk`, and the apply returned InvalidArgument "UnattendedInstallConfig config is incompatible with v1alpha1 config (.machine.install)".
- **Lesson:** write each setting in the document the Talos version generates, and run `talosctl validate --mode cloud` before an apply. The repo's configs already do.
- **Record:** 13 (step 7, the OVHcloud rebuild; to be written).
- **Lodestar:** **applied.** Generated configs are validated in CI (`tests/talos-validate.bats`).

### Talos through a port-shifted listener: the endpoint is address:port, the node is its private IP, and the address is in the certificate
- **Happened:** on the local proof, maintenance mode answered through a proxy port, in every form. Once the node was configured, `-n <address>:<port>` was refused ("invalid target"), and an endpoint address missing from `machine.certSANs` failed with "x509: certificate is valid for ...".
- **Fix:** PR #59: the endpoint is `<api_address>:<talos_port>`, the node is the private IP, and `machine.certSANs` carries the API address.
- **Record:** 13 (step 7, the OVHcloud rebuild; to be written).
- **Lodestar:** **applied (PR #59).** A Talos API behind a load balancer or NAT needs the outside address in the machine certificate.

### A just-attached floating IP is not routed for a few seconds
- **Happened:** `make ovh-allowlist-check` phase 1 attached a new floating IP to the load balancer, and phase 2 started at once. Port 6443, tested first, stayed silent for 5 s, so the check printed "phase 2: port 6443 stayed silent for 5 s"; the other five ports, tested right after, all answered. A minute later, three rounds of connects to all six ports connected in about 100 ms each.
- **Fix:** PR #61: the answer phases retry a port that does not answer until one shared deadline (`ORRERY_ALLOWLIST_SETTLE`, default 120 s), and the silent phase stays single-shot.
- **Record:** 13 (step 7, the OVHcloud rebuild; to be written).
- **Lodestar:** **applied (PR #61).** A reachability check that follows a network change waits to a deadline before judging, and a negative check runs only after a positive one proved the path.

### A saved plan's apply refuses an input that differs from the plan's
- **Happened:** the third live run of the allow-list check planned phase 3 with `-var owner_cidrs=["192.0.2.1/32"]`, but `scripts/tofu.sh` always exports `TF_VAR_owner_cidrs` from the owner file. The apply of the saved plan failed with "Mismatch between input and plan variable value" (OpenTofu 1.13).
- **Symptom:** `make ovh-allowlist-check` fails with `Mismatch between input and plan variable value`.
- **Fix:** PR #62, 2026-12-12: the TEST-NET value is written to a temporary owner file that both the plan and the apply read.
- **Record:** 13 (step 7, the OVHcloud rebuild; to be written).
- **Lodestar:** **applied (PR #62).** Pass a changed variable through the same channel for plan and apply.

### A failed step was judged as a verdict
- **Happened:** the check's phase 3 apply failed, yet the script went on (`|| summary` exits only when a failure was counted) and tested ports whose allow-list had never changed. It printed a false "OVHcloud does not enforce the load balancer's allow-list".
- **Fix:** PR #62: a failed apply counts a failure ("phase 3 is not proven"), and the listeners are read back from the state before any port is judged.
- **Record:** 13 (step 7, the OVHcloud rebuild; to be written).
- **Lodestar:** **applied (PR #62).** A negative test reads back that its precondition took effect before it judges, and a failed step never falls through to a verdict.

### The OVHcloud boot disk is /dev/vda, not the planned /dev/sda
- **Happened:** the plan assumed `/dev/sda` and set it as the ovh default, with a note to confirm it on the first boot. After `machines-up`, the read-only `talosctl get disks --insecure` through each node's Talos listener showed `/dev/vda` (100 GiB, the system disk) and `/dev/vdb` (exactly 20 GiB, the Cinder volume) on all three nodes. With `/dev/sda`, the install disk selector would have matched no disk.
- **Fix:** PR #63: the install disk is `/dev/vda` for both environments. The data disk selector (`disk.size == 20u * GiB && !system_disk`) matched exactly one disk per node and stays as it is.
- **Record:** 13 (step 7, the OVHcloud rebuild; to be written).
- **Lodestar:** **applied (PR #63).** Read the platform's device names from a live node before a config depends on them, and select data disks by size or another stable property, not by a volume ID: virtio shortens a volume's serial to 20 characters.

### A transient DNS failure broke the allow-list restore
- **Happened:** run 4 of `make ovh-allowlist-check` passed phases 1 to 3: phase 3 proved OVHcloud enforces `allowed_cidrs` (all six listeners read back as TEST-NET, and all six ports were silent). Phase 4's `restore` then failed: the apply of the real owner addresses failed on one of the six listeners with "OpenStack connection error, retries exhausted ... dial tcp: lookup load-balancer...", a transient DNS failure on this computer. The script printed "phase 4 is not proven: your real addresses could not be restored" and exited 1, then its EXIT trap ran `restore` again, which applied the remaining listener and succeeded. The restore is the step that reopens the owner's access, and one transient error failed a run whose state was in fact fine.
- **Fix:** PR #64: the restore retries (`ORRERY_ALLOWLIST_RESTORE_TRIES`, default 3, `ORRERY_ALLOWLIST_RESTORE_PAUSE`, default 15 s), each try with a fresh listeners-only plan.
- **Record:** 13 (step 7, the OVHcloud rebuild; to be written).
- **Lodestar:** **applied (PR #64).** The step that undoes a safety test (re-opening access) retries transient failures. The test step itself fails closed.

### The scripts' talosctl calls assumed reachable node IPs
- **Happened:** before the first `make up` on OVHcloud, a read of `cluster.sh` showed `--endpoints <private IP>` in `check_talos_versions`, and the same in `certs.sh`, `etcd.sh`, `upgrade.sh`, `nodes.sh` (and `lib/rolling.sh`). Decision 10 made those addresses unreachable from the owner's computer, and Task 4b changed only the Terraform/Talos side.
- **Fix:** PR #65 (`talos_endpoint`).
- **Record:** 13 (step 7, the OVHcloud rebuild; to be written).
- **Lodestar:** **applied (PR #65).** When reachability changes (private nodes, a bastion, a load balancer), grep every client call site, not only the IaC. Route the endpoint choice through one helper per environment.

### One OpenTofu data directory cannot serve two environments
- **Happened:** the first `make cluster-up` on OVHcloud stopped at once with "Backend configuration changed". The `talos` root is shared by the laptop and ovh environments, its `.terraform/` held the laptop's backend path, and `tofu.sh` initialized it for the ovh state path. Nothing was applied.
- **Fix:** PR #66, 2026-12-12: under `ORRERY_ENV=ovh`, `tofu.sh` sets `TF_DATA_DIR` to `~/.local/state/orrery/ovh/tf-data/<root>`; the laptop keeps the root's own `.terraform/`. `init -reconfigure` was rejected, because it would follow a wrong path into an empty state, and for `talos` that means new cluster secrets.
- **Record:** 13 (step 7, the OVHcloud rebuild; to be written).
- **Lodestar:** **applied (PR #66).** An IaC root shared by several environments gets one data directory per environment (`TF_DATA_DIR`, or one workspace per environment). Never reconfigure the backend in place.

### A shared root's default named one environment's file
- **Happened:** the second `make cluster-up` on OVHcloud stopped in 2 s with `Invalid index`. The talos root's `nodes_file` defaults to the laptop's `nodes.json`, and `tofu.sh` passed only the hosts file per environment, so the laptop's node names met the ovh address plan. The ovh tftest set `nodes_file` itself, so the tests stayed green. Nothing was applied.
- **Symptom:** `ORRERY_ENV=ovh make cluster-up` stops with `Error: Invalid index` on `local.host_ip`, one per node.
- **Fix:** PR #67, 2026-12-12: `tofu.sh` exports `TF_VAR_nodes_file` for the environment, for every root, and `tests/env.bats` checks it for both environments.
- **Record:** 13 (step 7, the OVHcloud rebuild; to be written).
- **Lodestar:** **applied (PR #67).** A shared IaC root's per-environment inputs come from the one place that knows the environment (here `tofu.sh`). A root default may only name a file that every environment shares, and tests drive the root through that wrapper, not with variables the wrapper does not set.

### The preflight asked room for servers that already existed
- **Happened:** the first `machines-up` passed `scripts/ovh-preflight.sh`, and the three servers `orrery-ovh-cp1..3` (flavor b3-16) now exist. Then `make up` (machines-up, then cluster-up) stopped at that preflight with `free RAM (MB) is short: 44160, need 49152`. The capacity checks (free instances, cores, RAM) asked for room for every node of `nodes-ovh.json`, although those servers were already in the project's quota "in use". Every rerun of `make up` with the machines up failed, though the apply would have created nothing.
- **Symptom:** `ORRERY_ENV=ovh make up` stops at the preflight with `free RAM (MB) is short` (instances or cores the same way) although the servers exist.
- **Fix:** PR #68, 2026-12-12: the checks count only the nodes with no server of that name (`openstack server list --name '^orrery-ovh-'`); an unreadable list is a `✗`, and an `orrery-ovh-*` server outside the nodes file is a `⚠`.
- **Record:** 13 (step 7, the OVHcloud rebuild; to be written).
- **Lodestar:** **applied (PR #68).** A preflight checks the change the apply will make (what is missing), not the whole desired state, so idempotent reruns pass.

### One secrets bundle path served two clusters
- **Happened:** the first `ORRERY_ENV=ovh make cluster-up` ran `certs.sh bundle`, which wrote the OVHcloud cluster's encrypted Talos secrets bundle to `~/.config/orrery/talos-secrets.yaml.age`, the laptop cluster's path. The laptop's bundle was rotated to `.prev`, so the next write in either environment would have lost it, and on the laptop `make talos-secrets-import` would have imported the OVHcloud cluster's secrets. A copy-only safeguard was made at once; the contents were never read. The same review found that `regain` set the talosconfig endpoints to the nodes' private IPs, which are unreachable on ovh.
- **Fix:** PR #69: `orrery_secrets_bundle` in `lib/common.sh` (ovh: `talos-secrets-ovh.yaml.age`), `certs.sh check-bundle` (`make talos-secrets-check`), `regain` sets `talos_endpoint` endpoints, and a static test that no script outside `common.sh` names the bundle path.
- **Record:** 13 (step 7, the OVHcloud rebuild; to be written).
- **Lodestar:** **applied (PR #69).** Every per-cluster secret or backup path is keyed by the environment in one function, a check proves a backup belongs to its cluster, and a backup is never rotated by another environment's run.

### A guest-agent extension without its channel reboots Talos every boot timeout
- **Happened:** on OVHcloud, all three nodes rebooted together in the middle of `make gitops-up`, about 70 minutes after the config was applied, and kept rebooting. Both environments use one image schematic with the `qemu-guest-agent` extension. The laptop's libvirt VMs get the `org.qemu.guest_agent.0` channel explicitly (`machines/main.tf`), but on OpenStack Nova adds it only when the Glance image has `hw_qemu_guest_agent=yes`, and `scripts/ovh-image.sh` did not set it. The Talos service `ext-qemu-guest-agent` stayed `Waiting` for `/dev/virtio-ports/org.qemu.guest_agent.0`, the last boot phase never completed, failed with `context deadline exceeded` ("error running phase 9 in boot sequence") and Talos rebooted, each cycle. `make cluster-up` had passed: it checked Ready nodes and Talos versions, never Talos service states. Nova copies image properties at server creation, so the servers must be recreated (a separate live step).
- **Fix:** PR #70: `ovh-image.sh` sets the property on create and on a reused image and reads it back; a static test ties the schematic's extension to the property and the libvirt channel; `cluster.sh up` ends with `check_talos_services`.
- **Record:** 13 (step 7, the OVHcloud rebuild; to be written).
- **Lodestar:** **applied (PR #70).** A cloud image declares the hypervisor features its OS extensions need (`hw_qemu_guest_agent`), and a static test ties the extension list to those properties. A bring-up passes only when every OS service runs, not when Kubernetes reports Ready: an OS that is booting can look Ready for an hour.

### A laptop-only script ran under ORRERY_ENV=ovh, and one wrapper after another lacked an environment input
- **Happened:** four live stops (#66, #67, #69 twice) were each a per-environment input (a nodes file, an address plan, a bundle path) missing from one wrapper, fixed with its own test. `require_lab` also accepted `ORRERY_ENV=ovh`, so `ORRERY_ENV=ovh make stop` would have run virsh against the nodes of `nodes.json`, and `down.sh` said "libvirt machines" on ovh.
- **Fix:** PR #76: `orrery_endpoints_file`, `orrery_machines_desc` and `orrery_env_label` join the other `lib/common.sh` functions; `require_laptop` makes `virt.sh`, `stop.sh`, `start.sh` and `status.sh` exit 2 under ovh; `tests/env-contract.bats` fails when a script outside `common.sh` names an environment's file, when ovh can print libvirt wording, or when a dry run names the other environment's files.
- **Record:** 13 (step 7, the OVHcloud rebuild; to be written).
- **Lodestar:** **applied (PR #76.)** The orrery repo's rule: one function per per-environment value and a static test that no other script names it; a script of one environment refuses the other before it runs a command.

### Only the API address was masked; the plans and errors carried the owner's addresses
- **Happened:** on 2026-12-12 a hand-run probe printed raw addresses. Only the load balancer's address was masked (`_mask_api`), and every live command since step 7 began had been piped through a hand-written `sed`. The ovh root's plans carry the owner's addresses, and OpenStack and tofu errors carry URLs, project IDs and addresses.
- **Fix:** PR #77. `lib/redaction.sh` (`redact_add`, `redact_stream`, `run_redacted`), registrations in `ovh_env_load`, `ovh_owner_cidrs_load`, `backup_read` and `talos_endpoint`, `tofu.sh` under ovh and `_on_err` run through it, and `scripts/redact.sh` for commands run by hand. The values stay in an unexported array and reach only awk's environment.
- **Record:** 13 (step 7, the OVHcloud rebuild; to be written).
- **Lodestar:** **applied.** Lodestar's `lib-redact.sh` was the model. The orrery additions are the digit rule (`10.0.0.1` leaves `10.0.0.11`), the data-channel rule (`REDACT_STDOUT=0`) and the wait for the filters, so a masked line never prints after the next step.


### A library and a script with one name made shellcheck follow a source cycle until the laptop ran out of memory
- **Happened:** on 2026-12-13 `make scripts-check` grew shellcheck to 17.4 GiB and the kernel OOM-killed processes on the laptop. The new library was a file named `redact.sh` in `scripts/lib/` and the new filter was `scripts/redact.sh`.
- **Cause:** `common.sh` named its library with `# shellcheck source=redact.sh`, and `.shellcheckrc` has `source-path=SCRIPTDIR`, which resolves from the directory of the top-level script. For every `scripts/*.sh` the directive therefore named the filter, which sources `lib/common.sh` again, and `shellcheck -x` followed that cycle without end.
- **Fix:** PR #77. The library is `scripts/lib/redaction.sh`; `tests/redact.bats` fails when a file name in `scripts/lib/` equals one in `scripts/` or `scripts/check/`; lint suites run under a memory cap (`systemd-run --user --scope -p MemoryMax=6G -p MemorySwapMax=0`).
- **Record:** 13 (step 7, the OVHcloud rebuild; to be written).
- **Lodestar:** applied. The shell standard draft 5 adds S92 (no library file shares a name with a script that sources it) and C11 (capped local check runs); the lodestar-infra and template plans apply both.

### A bats file run alone called the real kubectl for 15 minutes
- **Happened:** on 2026-12-13 a single `tests/gitops.bats` run sat 15 minutes in the readiness wait: the real kubectl polled `/readyz` against a fixture kubeconfig. `tofu.bats` and `nodes.bats` failed 17 tests alone and `gitops.bats` 7; all passed under `make scripts-check`.
- **Cause:** `common.sh` prepends `${ORRERY_ROOT}/.tools/bin` to `PATH` unless that exact string is already there. `make scripts-check` exports the absolute form; the tests spelled the directory differently (`${BATS_TEST_DIRNAME}/../.tools/bin`) or not at all, so alone `common.sh` put the real tools ahead of `tests/stubs`.
- **Fix:** PR #78: `tests/lib/stub-path.bash` (`stub_path DIR...`) puts the stubs first and the tools dir in `common.sh`'s own spelling; every bats file uses it and `tests/stub-path.bats` forbids a hand-written stubs `PATH`; the 1200 s default test also asserts the stub kubectl answered; `BATS_TEST_TIMEOUT=60` caps every test.
- **Record:** scripts hardening, task 0f.
- **Lodestar:** applied — the shell standard adds S94 (tests reach only stubs however they are run; a per-test timeout), and the lodestar-infra and template plans apply it in their gap analysis.

### A run said nothing about which environment and which command it was about to change
- **Happened:** on 2026-12-13 a run's output began with a heading of the script's own choosing. Nothing named the environment (laptop or ovh), the git state, the time or the exact command, and a run in one terminal tab could not be told from another.
- **Fix:** PR #79 (scripts hardening, task 3a). `run_banner` (`scripts/lib/common.sh`) prints a framed header on stderr in every script a make target runs, except a `data_script`: title, environment, region once loaded, `branch@sha (clean|dirty)`, UTC time, a run id and `command: make <goal> → scripts/<name>.sh <args>` (masked). `make` exports `ORRERY_RUN_ID` and `ORRERY_MAKE_TARGET`. `tests/banner.bats` includes a static test that maps each make target to its script.
- **Record:** scripts hardening, task 3a.
- **Lodestar:** applied in plans — standard S24 (amended 2026-12-13: the banner shows the running command) binds lodestar-infra and the template; the template plan's T5 adds the command to its `lib_banner` and silences the duplicate make echo.

### A run left no record except what was teed by hand
- **Happened:** on 2026-12-13 a failed `make up` or `certs-rotate` left only the terminal's scrollback. The hand-teed logs of step 7 held raw addresses and had to be scrubbed.
- **Fix:** PR #80 (scripts hardening, task 3b). `run_log_start` (`scripts/lib/common.sh`), called right after the arguments are checked in every mutating target, copies stdout and stderr to a private log (`<state dir>/logs/`, mode 600 in 700, UTC time per line, newest 30 kept) and ends the terminal output with `log: ~/...`. The logger masks with the redaction library's masking, but takes its values from a registrations file in the run's private mode-700 directory, re-read for every line, so a value registered after the log started (the loaders run after it) or by a child script is masked too; a logger that copied the list at its start would have written them in clear. `tests/runlog.bats` covers before, after and child registrations, the private directory after exit 0, 1 and 130, and a static check that no `data_script` starts a log.
- **Record:** scripts hardening, task 3b.
- **Lodestar:** applied — standard S70 (amended 2026-12-13) requires that the run log masks values registered at any point and that its private directory survives no killed run; lodestar-infra and the template plans apply S70.

### A script could start as root, on a loose secret file, or against an API that was not there
- **Happened:** until 2026-12-13 a lab script ran as root without a word, `need_file` checked only a file's mode (a symlink or another owner passed), a missing variable showed up deep inside a run, and `nodes.sh`, `upgrade.sh` and `gitops.sh down` found a dead API only at their first read, after the banner and sometimes after a confirmation.
- **Fix:** PR #81 (scripts hardening, task 4a). Guards in `scripts/lib/common.sh`: the double-source guard, `refuse_root` (in `require_lab`, never in `scripts/check/*`), `need_secret_file` (regular file, no symlink, yours, mode 600 or stricter; replaces `need_file ... 600` in the credential loaders and callers) and `need_cluster` (`/readyz`, 10 s). Each prints one `✗` line and exits 2 before anything runs; `tests/guards.bats` and the guard table in `scripts.md`.
- **Record:** PR #81 (scripts hardening, task 4a).
- **Lodestar:** applied in plans: the template's `assert_non_root`, `require_env_keys` and `require_kube` were the model; the standard's guard rules bind lodestar-infra and the template.

### Ctrl-C and a closed terminal skipped the cleanup, and two scripts closed a failed run in silence
- **Happened:** until 2026-12-13 each script set its own EXIT, INT and TERM traps (and HUP had none): a closed terminal left the plaintext of `etcd.sh` and `certs.sh` and the writer's Pod behind. In `etcd.sh` and `certs.sh` the trap `scrub; _on_exit` handed `_on_exit` the scrub's status, so a failed run kept its exit status but printed no closing line. The ERR line named `lib/common.sh` and the source text `"$@"` for anything that failed inside `run`.
- **Fix:** PR #83 (scripts hardening, task 4b). The library installs the INT, TERM and HUP traps (one line naming the signal, exit 130, 143, 129) and the only EXIT trap; scripts register `exit_hook_add` and `cleanup_keep` instead of their own traps. The order is the hooks, the run log's closing and flush, then the cleanup, and `_on_exit` takes the run's own status on entry. The ERR line names the first frame outside `scripts/lib/` and the expanded, masked argv of a `run`. `tests/signals.bats` has a static test that allows no other trap.
- **Record:** PR #83 (scripts hardening, task 4b).
- **Lodestar:** applied in plans: standard S50 (the ERR line names the caller's frame and the expanded argv) and the signal rules bind lodestar-infra and the template; Lodestar's own HUP/INT/TERM traps were the model.

### Two runs could change the same environment at once
- **Happened:** until 2026-12-13 nothing stopped a second terminal from running `make up`, `gitops-up` or `certs-rotate` while another run was applying: two `tofu apply` on one state, or a rotation under an upgrade.
- **Fix:** PR #84 (scripts hardening, task 4c). `env_lock` (`scripts/lib/common.sh`) takes a non-blocking `flock` on `<state dir>/.lock` (mode 600, holding the pid, target, run id and UTC start time) after the run log and banner in the mutating targets; a second run exits 2 naming the holder. The descriptor is inherited, so an orphaned child of a killed run keeps the lock; a child script of the holder skips it through `ORRERY_LOCK_HELD`. `tests/lock.bats`, the lock section of `scripts.md` and a troubleshooting entry.
- **Record:** PR #84 (scripts hardening, task 4c).
- **Lodestar:** applied in plans: the lock rules (non-blocking, holder named, released by the kernel with the process) bind lodestar-infra and the template.

### Names drifted because nothing checked them
- **Happened:** the 2026-12-13 naming inventory found one concept under two or three names (`mask`, `redact` and `scrub`; `-ovh` suffixes and `ovh/` folders; `do_*` handlers; `KC` and `TC` globals; fixture cases `ok` and `bad`). `NAMING.md` states the convention, but an agent or a person copies whatever pattern it sees first, so the old names kept spreading.
- **Fix:** PR #85 (scripts hardening, task 10a), against convention 2.0.1 (the shared Lodestar `NAMING.md`, copied by `scripts/naming-sync.sh` and checked against its line-1 sha256). `scripts/check/names.sh` reads the tracked files and prints one `names: <RULE> <subject>: <why>` line per name that breaks `NAMING.md` (file-name case, environment variants, make targets, workflows, environment variables, shell functions and globals, the glossary's "Not" words, OpenTofu identifiers, our label prefix, fixture cases). `make scripts-check` runs it report-only; tasks 10b to 10d rename and task 10e makes it blocking. `tools/naming-exceptions.txt` holds the accepted names with a reason, and the gate fails on an exception that matches nothing. `tests/names.bats`, the names-gate and naming-sync sections of `scripts.md` and a troubleshooting entry.
- **Record:** PR #85 (scripts hardening, task 10a).
- **Lodestar:** applied in plans: the same gate is in each repository's plan (infra adds tflint's `terraform_naming_convention`, the template a pytest); the exceptions file with a reason per line and the stale check bind all three.

### The shell names moved to the convention
- **Happened:** after the names gate landed, 103 of its lines were shell names: `do_<verb>` handlers, `require_lab` and `require_laptop`, library functions without `<library>::`, the globals `KC`, `KCFG`, `TC`, `PLAIN`, `KEY`, `BACKUP_S3`, `ROOT` and `ORRERY_ROOT`, upper-case globals that change, `scrub`, `mask` and `show`, and `ADDONS_ROOT`, an environment value one script handed to another.
- **Fix:** PR #86 (scripts hardening, task 10b1). Handlers are `cmd_<verb>`, guards `need_lab` and `need_local`; `redaction::`, `ovh_env::` and `rolling::` name their library functions; `KUBECTL`, `TALOSCTL`, `KUBECONFIG_FILE`, `TALOSCONFIG_FILE`, `BACKUP_KEY_FILE`, `DEPLOY_KEY_FILE` and `BACKUP_S3_FILE` are `readonly`; `REPO_ROOT` is `readonly` in `common.sh`; the changing globals are lower_snake; `remove_plaintext`, `redact_cert_output` and `redact_output` replace `scrub` and `mask`; `addons.sh` takes `--repo-root DIR`. A library run directly goes through `library_direct_run`, because `parse_args` cannot call `<library>::usage` by name. Two messages read `NAME=value` where they read `KEY=value`. No behaviour changed.
- **Record:** PR #86 (scripts hardening, task 10b1).
- **Lodestar:** applied in plans: the shell rules (N5.3 to N5.5) bind infra's scripts and the template's.

### The file names moved to the convention
- **Happened:** after the shell names moved, the names gate still listed file names: `-ovh` before the extension (`nodes-ovh.json`, `hosts-ovh.json`, `values-ovh.yaml`, `cilium-ovh.yaml`), `preflight-ovh.sh`, records numbered with two digits, `TEMPLATE.md`, `compare-configs.py`, `versions.tf`, the variable `image_path`, and fixture cases named `ok`, `bad`, `fits` and `nofit`. A path built from parts (`cilium${env}`, a two-digit record link) hid some references.
- **Fix:** PR #87 (scripts hardening, task 10b2). Variants are `<name>.ovh.<ext>`, the script is `ovh-preflight.sh`, records are `00NN-<slug>.md`, `terraform.tf` replaces `versions.tf`, the variable is `image_file`, and cases are `pass-<case>` / `fail-<case>`. `git grep -E 'records/[0-9]{2}-'` prints nothing.
- **Record:** PR #87 (scripts hardening, task 10b2).
- **Lodestar:** applied in plans: the same file rules (N2.4 to N2.8, N6.6, N11.4) bind infra and the template.

### The names a person types moved to the convention: local, the per-environment layout, the nodes file
- **Happened:** the names gate still listed what a person types: the environment `laptop` (convention: `local`), local's state at the root of `~/.local/state/orrery` while ovh had a folder, the Talos secrets bundle as `talos-secrets.yaml.age` and `talos-secrets-ovh.yaml.age`, and `ORRERY_NODES` and `NODES=` (a path without `_FILE`).
- **Fix:** PR #88 (scripts hardening, task 10c1). `ORRERY_ENV` is `local` (default) or `ovh`; `laptop` works with a `⚠` until 2027-01-15, any other value exits 2. State is `~/.local/state/orrery/<env>` and the bundle `~/.config/orrery/<env>/talos-secrets.yaml.age`; until `make state-move` the old places are used with one `⚠` per run. `scripts/state.sh move` (`make state-move`, `DRY_RUN=1` first) moves local's files and the bundles without reading them. `ORRERY_NODES_FILE` and `NODES_FILE=` replace the old names, with `env_rename` and a Makefile pattern that also serve 10c2 and 10c3. In the new layout local gets its own OpenTofu data directory (the root's `.terraform/` holds the old state path, and a changed path stops `tofu init`). A move that stopped half way is detected (`⚠ the local state is split ...`, state-changing runs refuse) and a second `make state-move` finishes it; it also takes the ovh lock, because the ovh bundles move too.
- **Record:** PR #88 (scripts hardening, task 10c1).
- **Lodestar:** applied in plans: the per-environment layout (N12.2) and the deprecation-alias pattern (one date, one `⚠` per run, exit 2 on a conflict) bind infra and the template.


### The environment variables moved to the convention
- **Happened:** after the names a person types for the environment moved, the names gate still listed the environment variables: timing values without a unit (`GITOPS_TIMEOUT`, `ORRERY_STOP_TIMEOUT`, `ORRERY_NODE_POLL`), paths without `_FILE` or `_DIR` (`ORRERY_IMAGE`, `ORRERY_OVH_ENV`), unprefixed names (`CERT_TIMEOUT`, `WRITER_GRACE`, `PINS`, `TOOLS_DIR`), `OVH_SECURITY_GROUP=on|off`, `ORRERY_LOG`, `REDACT_STDOUT`, and the R2 file under two names (`BACKUP_S3_FILE`, `ORRERY_BACKUP_S3_FILE`). The gate itself saw only the names we assign, so a default such as `${GITOPS_TIMEOUT:-1200}` was invisible to it, and each boolean was read its own way: `DRY_RUN=true` meant off (the command ran for real) and `ORRERY_LOG=false` meant on.
- **Fix:** PR #89 (scripts hardening, task 10c2). The gate also reads `${NAME:-x}`, `${NAME-x}`, `${NAME:?x}`, `${NAME:+x}`, `${NAME:=x}` and `[[ -n|-z "${NAME}" ]]` (N3.4) and checks that a whole-number default ends in a unit (N3.8). `is_on NAME [DEFAULT]` (`scripts/lib/common.sh`) reads every boolean setting: `1`, `true`, `yes`, `on` are on; `0`, `false`, `no`, `off`, empty or unset are off; anything else is `✗ NAME=<value>: use 1 or 0` and exit 2. Timing values end in `_SECONDS` (the unprefixed ones gain `ORRERY_`), paths end in `_FILE` or `_DIR`, `ORRERY_LOG` is `ORRERY_LOG_ENABLED` and `OVH_SECURITY_GROUP=on|off` is `ORRERY_OVH_SECURITY_GROUP_ENABLED=1|0`. The names the docs mention keep working with a `⚠` until 2027-01-15 (`env_rename`); the others (test seams, `tools.sh`'s `PINS`, `REQS`, `TOOLS_DIR`) were renamed with no alias. `redaction::run --stderr-only` replaces `REDACT_STDOUT=0`. `orrery_backup_s3_file` is the one reader of the R2 file. `env_rename` now unsets the old name, so a child script that gets another value under the new name sees no conflict.
- **Record:** PR #89 (scripts hardening, task 10c2).
- **Lodestar:** applied in plans: `is_on` and the N3.5 values bind infra's scripts and the template's, and the gate's read forms and unit check bind all three gates.

### The make targets and the values a person gives them moved to the convention
- **Happened:** after the environment variables moved, the names gate still listed 20 names a person types: bare gate targets (`scripts`, `tofu`, ...), targets with a bare area (`certs`, `capacity`, `image`, `probe`, `writer`, `reboot`), `upgrade-talos` and `upgrade-k8s` with no area word, `admission-check`, and per-target values passed as variables with no option behind them (`DURATION`, `AVOID` with spaces, one `FILE` for three meanings, `ARGS=--keep`) or as environment variables (`CERT_MIN_DAYS`, `PROBE_HOST`, `PROBE_CACERT`, `PROBE_ADDR`, `GITOPS_REVISION`).
- **Fix:** PR #90 (scripts hardening, task 10c3). Targets are `<area>-<verb>` (`scripts-check`, `capacity-check`, `image-fetch`, `probe-run`, `writer-run`, `writer-check`, `nodes-reboot`, `talos-upgrade`, `k8s-upgrade`, `ca-export`, `cilium-render`, `cilium-check`, `drill-check-images`, `etcd-offsite-backup`, `talos-secrets-export`). A make variable is the script's long option in UPPER_SNAKE and the Makefile passes it as that option (`DURATION_SECONDS`, `AVOID_NODES`, `SNAPSHOT_FILE`, `ACKS_FILE`, `WATCH_FILE`, `TO_VERSION`, `MIN_DAYS`, `HOST`, `CA_CERT_FILE`, `ADDRESS`, `REVISION`, ...). Every old target, variable, option and sub-command works until 2027-01-15 with one `⚠` line; `make help` lists the old targets under "Renamed". `UPGRADE_START` and `KEEP` read `0`, `false`, `no`, `off` as off. `scripts/redact.sh` no longer prints the `⚠` lines a second time. The table is in docs/operations/scripts.md, "Renamed names".
- **Record:** PR #90 (scripts hardening, task 10c3).
- **Lodestar:** applied in plans: N4.1 to N4.4 and the alias pattern bind infra's Makefile and the template's.

### The OpenTofu names moved to the convention
- **Happened:** the three roots still held names that break NAMING.md section 6: resources and data sources with a role noun where the root has one of the type (`libvirt_network.net`, `openstack_networking_router_v2.gw`, `terraform_data.node_checks`, ...), and the variables `private_security_group`, `with_servers` and `cilium_inline` (booleans not `<feature>_enabled`). The test files of the talos root were `env.tftest.hcl` and `ovh.tftest.hcl`.
- **Fix:** PR #91 (scripts hardening, task 10d). 24 resources are now `this` (4 in machines, 18 in ovh, 2 in talos), each with a `moved` block in the root's `moved.tf`; the 3 ovh data sources are `this` (no block needed); the variables are `security_group_enabled`, `servers_enabled` and `cilium_inline_enabled`, with the same defaults, and `TF_VAR_*` and `-var` follow; the talos tests are `talos-env.tftest.hcl` and `talos-ovh-render.tftest.hcl`. `tests/tofu-moved.bats` checks that every `from` is no longer declared and every `to` is. The first plan of each environment after this must show only "has moved to" for these resources (build.md, "Before the next `make up`"). Outputs and cloud names are unchanged.
- **Record:** PR #91 (scripts hardening, task 10d).
- **Lodestar:** applied in plans: the `moved`-block check and the `<feature>_enabled` boolean bind infra's roots and the template's.

### The names gate blocks
- **Happened:** the names gate ran in report-only mode through the whole of task 10, so a new name that broke `NAMING.md` was listed and merged anyway.
- **Fix:** PR #92 (scripts hardening, task 10e). With every rename merged (0 violations, 12 excepted), `make scripts-check` runs `scripts/check/names.sh` without `--report`: a violation fails it and CI's Scripts job. An exception is a line with its kind and reason in `tools/naming-exceptions.txt`; a stale or malformed line fails in both modes. AGENTS.md says so.
- **Record:** PR #92 (scripts hardening, task 10e).
- **Lodestar:** applied in plans: a names gate that blocks, with exceptions only by reasoned line, binds infra and the template once their renames are done.

### A `yes` pipe answered any prompt
- **Happened:** unattended runs were `ORRERY_YES=1 bash -c 'yes yes | make up'`: `tofu.sh` had no `-auto-approve`, so `apply` and `destroy` asked tofu's own question and the pipe fed it. A pipe answers any prompt, an unexpected one included. On ovh the filter that masks tofu's output also hid tofu's `Enter a value:` prompt (it has no newline) until after the answer.
- **Fix:** PR #93 (scripts hardening, task 5). `tofu.sh ROOT apply|destroy` plans to a private file, prints one line per change (sign, address, never a value) and a count, asks orrery's own `confirm` (`ORRERY_YES=1` answers), and applies exactly that saved plan; tofu never asks, and `Saved plan is stale` is its own message (exit 1). Three operations that a rebuild cannot undo (`etcd-recover`, `certs-rotate`, `talos-secrets-import`) became break-glass: `ORRERY_YES=1` does not answer them, only `ORRERY_BREAK_GLASS=<operation>` or typing the name. A policy refusal is exit 3 (`refuse_policy`; `ovh-firewall.sh` uses it), and a wrong environment is exit 2. `tests/saved-plan.bats` fails on a `yes |` in a script, doc or the Makefile.
- **Record:** PR #93 (scripts hardening, task 5).
- **Lodestar:** applied in plans: `confirm_break_glass` and the exit-3 policy refusal are the standard's; infra's `github-apply.sh` already applies from a saved plan with an exact-word confirm.

### One dropped connection stopped a whole run
- **Happened:** on 2026-12-12 three OpenStack calls failed on transient errors and each stopped a run: a DNS lookup in the allow-list restore, and connection resets during the refresh of `machines down`. Every read was a single try with no timeout, so a blip was a failure and a hang was forever.
- **Fix:** PR #94 (scripts hardening, task 6a). `retry` in `lib/common.sh` runs an idempotent read up to 3 times (10 s, then 20 s apart), each try under `timeout --kill-after=10`, and returns the last status (124 for a timeout). `tofu.sh` retries `init`, `plan` (also `-destroy`), `show` and `output`, and the saved-plan flow retries its plan and `show -json` steps, never the apply; the OpenStack reads of the preflight, `ovh-check.sh` and `ovh-image.sh` get 60 s; the `talosctl` reads inside the waits get 30 s, one try. `tests/retry.bats` also fails any `retry` line that wraps an apply, create, set, delete, destroy, upgrade, reboot, apply-config or patch.
- **Record:** PR #94 (scripts hardening, task 6a).
- **Lodestar:** the template's retry helper (`ci/retry.sh` there) was the model; infra and the template keep their own.

### A hung API server hung a kubectl call
- **Happened:** a kubectl call had no timeout of its own: with the API server unreachable, `kubectl get` waited for the operating system (minutes), and a poll inside a wait could outlast the wait's own deadline.
- **Fix:** PR #95 (scripts hardening, task 6b). `use_kubeconfig` in `lib/common.sh` makes two arrays: `KC` with `--request-timeout=30s` for short calls, `KCW` without one for the verbs that wait (a request timeout would cut a watch off). The reads inside waits are `retry --attempts 1 --timeout 30 -- "${KC[@]}" ...`. `tests/kubectl.bats` fails a bare `kubectl`, a `KCW` without a waiting verb and a `KC` with one.
- **Record:** PR #95 (scripts hardening, task 6b).
- **Lodestar:** applied in plans: every client call to a remote API carries a timeout, and the verbs that wait carry their own.

### kubectl-cnpg has no request timeout
- **Happened:** found while adding the kubectl timeouts: the `kubectl-cnpg` plugin (promote, destroy, restart) starts its own plain `kubectl`, which ignores orrery's `KC` and `KCW`, so its calls carry no request timeout.
- **Fix:** none yet (PR #95, scripts hardening, task 6b, records it). The calls pass `--kubeconfig` and run as `run` steps, so a hung API server shows as a stalled step; a timeout needs the plugin to accept one, or a `timeout` around it.
- **Record:** PR #95 (scripts hardening, task 6b).
- **Lodestar:** applied in plans: a wrapper that adds a timeout covers only the calls it starts; a plugin that shells out to the tool needs its own.

### A stalled download waited for the operating system
- **Happened:** the Talos image downloads (`image.sh`, `ovh-image.sh`), the schematic POST, the Gateway API CRD download and the pinned tool downloads had no curl time limit, so a dead or very slow link to the image factory could hang `make image-fetch` for hours with no message.
- **Fix:** PR #96 (scripts hardening, task 6c). The downloads get `--connect-timeout 10 --max-time 1800 --speed-limit 10240 --speed-time 60`, the schematic POST `--connect-timeout 10 --max-time 60`; curl exit 28 ends the call. Not retried: a failed download starts again from the target. `tests/image.bats` and `tests/ovh-image.bats` check the exact flags. The two other unbounded calls got limits too: `addons.sh` `fetch_sha` `--connect-timeout 10 --max-time 120` (beside its `--retry 5`), `check/tools.sh` `--connect-timeout 10 --max-time 300`.
- **Record:** PR #96 (scripts hardening, task 6c).
- **Lodestar:** applied in plans: every download carries a connect timeout, a total time limit and a minimum speed, so a stall fails loudly.

### The mask ran after the quoting, so a secret with a space or `$` escaped it
- **Happened:** found in review of the Lodestar infra library, which had the same order. `run`'s `▶` line, the ERR line and the banner quoted the command with `printf '%q'` and only then masked it. A value such as `FAKE$SENT inel` came out as `FAKE\$SENT\ inel`, and the mask, which matches the raw value, missed it. Secrets do not travel in argv, so no real run printed one; the mask is the second line of defence, and it had this hole.
- **Fix:** PR #97. `_quote_argv` masks each argument raw (`redaction::stream`), then quotes it: a changed argument is single-quoted (`'` as `'\''`), any other keeps `%q`. `tests/redact-before-quote.bats` checks the `▶` line (with and without `redaction::run`), the ERR line and the banner for values with a space, `$`, `!`, `'`, `"` and `\`.
- **Record:** PR #97.
- **Lodestar:** applied in infra (its `_lib_quote`): mask the raw text first, quote after.

### A refused confirmation repeated the answer, so a pasted secret would print
- **Happened:** found while porting the library to Lodestar infra. `confirm` and `confirm_break_glass` refused a wrong answer with `not confirmed (you typed '<answer>', not yes)`, so a secret pasted at the prompt by mistake (easy right after exporting a token) would be printed and written to the run log.
- **Fix:** PR #99. The two refusal lines no longer contain the answer: `not confirmed (the answer was not yes); nothing was changed`, and `… was not <operation>` for break-glass. `tests/common.bats` has two tests (one per function) that type a sentinel at the prompt on a terminal and check that the refusal line does not contain it.
- **Record:** PR #99.
- **Lodestar:** infra's `confirm_word` was fixed the same way (#74).

### A wait that ran out of time exited 1, like any other failure
- **Happened:** the waits in `etcd.sh`, `nodes.sh`, `upgrade.sh` (and its L2 handoff) and `cluster.sh up` (the API, the nodes, the Talos services) ended with exit 1 on a timeout, the same as a node reporting an error. A caller or a person could not tell "waited too long" from "something failed", and `retry` and `timeout` already use 124 for a time limit.
- **Fix:** PR #101 (scripts hardening, task 6d). A wait that runs out of time exits 124 (`die "..." 124`, or `exit 124` in `cluster.sh`); a wait that stops for another reason keeps its code. `docs/operations/scripts.md` lists 124.
- **Record:** PR #101.
- **Lodestar:** none yet: infra has no waits.

### `make status` called a stopped lab's own network, pool and disks "leftovers"
- **Happened:** on a lab that was only stopped, `make status` printed `status.sh: warning: leftover volume: …` for the lab's own network, pool and every disk, with padded virsh columns.
- **Cause:** it listed every `orrery-` object as a leftover without asking whether a domain owned it.
- **Fix:** while `orrery-` domains exist (running or shut off), they and the network `orrery-net`, the pool `orrery-pool` and their volumes (name starts with a domain, or the `orrery-talos-` base image) are the lab: `✓ the lab is defined: 3 nodes (3 shut off)`, `✓ its network, pool and 7 volumes are present`. A volume no node owns is still a leftover; a missing lab network or pool is a `⚠` line. With no domain, one `⚠ leftover <kind>: NAME (state)` line each, from the new `alert` printer. `--check` is unchanged. PR #103.
- **Lodestar:** none: orrery-specific.

### Action and provider pins had no update signal
- **Expected:** the pinned workflow actions and providers get the same weekly update pull requests as the Lodestar repositories.
- **Happened:** orrery had no Dependabot config. setup-uv was bumped by hand (#100) only after infra's Dependabot pull request showed the new release, and the three roots' providers (libvirt, OpenStack, Talos) had no signal at all.
- **Lesson:** every repository with pins has a version-update config: weekly, grouped, a 7-day cooldown, Conventional Commit titles. A provider bump is a reviewed pull request, planned on the lab before it merges.
- **Record:** PR #104 (`.github/dependabot.yml`).
- **Lodestar:** applied: infra's `.github/dependabot.yml` is the model.

### An apply counted as done on its exit code alone
- **Happened:** `cluster-up` passed with a Talos service stuck. A mutating target trusted its commands' exit codes, not the state they left.
- **Cause:** after `tofu apply` exited 0, nothing read the result back; a resource OpenTofu still wanted to change went unseen.
- **Fix:** `tofu.sh ROOT verify [ARGS...]` is a second plan with the first plan's arguments. `apply_flow` runs it after every apply it makes, and `machines.sh up`, `certs.sh rotate` (as `verify --strict`, a ✗ on talos too, replacing its own second plan), `ovh-firewall.sh` and `ovh-allowlist-check.sh` run it after their saved-plan applies. Changes on `machines` or `ovh`: `✗`, exit 1; on `talos`: `⚠`, exit 0, until the timed rebuild proves the talos root clean. The stub `tofu` gained `STUB_VERIFY_PLAN_JSON`. `docs/operations/scripts.md` and `troubleshooting.md` describe it.
- **Record:** PR #105.
- **Lodestar:** none yet.

### A target counted as done on its commands' exit codes
- **Happened:** `cluster-up` passed with a Talos service stuck (`ext-qemu-guest-agent` waiting for its virtio channel); the nodes rebooted 70 minutes later. The same trust in exit codes meant a VM that never started, a Talos port that never answered, a node NotReady, an Application OutOfSync or a bundle that did not match the cluster all passed their target.
- **Cause:** each target ended when its own commands exited 0; nothing read the state back.
- **Fix:** `scripts/lib/post.sh` holds a read-only post-check per local target, run last: `post::machines_up`, `post::cluster_up`, `post::gitops_up` (the root Application's synced revision against `git ls-remote`, a `⚠` when the remote cannot be read), `post::talos_bundle` (`certs.sh check-bundle`) and `post::machines_down` (`status.sh --check`). `make status` gains a health section from the same parts. The ovh rows follow in T7d. The stubs gained opt-in variables (`STUB_NODES_STATUS`, `STUB_ROOT_REVISION`, `STUB_LIST_AFTER_APPLY`, `tests/stubs/git`).
- **Record:** PR #107.
- **Lodestar:** none yet.

### The ovh targets counted as done on their commands' exit codes
- **Happened:** T7c gave the laptop targets a read-back; `machines-up` and `machines-down` on ovh still ended on the exit code of `tofu apply` and `tofu destroy`, and `make status` refused ovh. A server in ERROR, a load balancer member that never came ONLINE, a port on Ext-Net or a leftover volume or floating IP (which costs money) went unseen.
- **Cause:** the checks existed only for libvirt: `machines.sh` skipped them under `ORRERY_ENV=ovh` and `status.sh` was local-only.
- **Fix:** `post::machines_up` and `post::machines_down` choose by `ORRERY_ENV`. ovh up: `post::servers_active`, `post::pools_online` (waits while the members come ONLINE), `post::no_ext_net_port`. ovh down: `post::resources_gone` (no `orrery-` server, volume, port, load balancer, router or network, and no floating IP tagged `orrery=lab`; images are not counted). `status.sh` on ovh reports servers, members, Talos services, nodes, Applications and the image's `hw_qemu_guest_agent`; `--check` is the down read-back. A line shows names only, never an ID or an address. The ovh floating IP carries the tag `orrery=lab`, so no untagged-IP warning was needed; the Ext-Net name is read from `ovh/main.tf`.
- **Record:** PR #108.
- **Lodestar:** none yet.

### A test reached github.com
- **Happened:** while T7c was built, a bats run called a real `git ls-remote` over ssh against github.com, in BatchMode with no key. It failed authentication and sent nothing sensitive.
- **Cause:** a script gained a remote read (`post::gitops_up`) before the tests that run it had a `git` stub; the fixtures only set a remote URL, and the real git used it.
- **Fix:** `tests/stubs/git/git` answers `ls-remote` and runs the real git for everything else; the tests that run `gitops.sh up` put it first on `PATH`. The guard: `stub_path` exports `GIT_ALLOW_PROTOCOL=file`, so a git call that misses the stub fails at once with `transport 'ssh' not allowed`, before any connection (`tests/stub-path.bats`).
- **Record:** PR #107.
- **Lodestar:** none yet.


### A new script copied whatever pattern it saw first
- **Before:** the 2026-12-13 inventory found one concept under two or three names (`mask`, `redact` and `scrub`; `-ovh` suffixes and `ovh/` folders), scripts that trusted exit codes, retries with no time limit, and local checks run with no memory cap (one run took 17 GiB).
- **Fix:** the conventions pass (PRs #90, #91, #92 names; #93 saved-plan applies; #94, #95 and #96 retries and time limits; #97 and #99 redaction; #101 exit 124; #105, #107 and #108 post-checks; #106 `NAMING.md`) moved each rule into the library or a gate. This PR adds `scripts/scripts-skeleton.sh`, which shows each convention once; `.editorconfig`, checked against the shfmt flags; and "Writing a script" in `docs/operations/scripts.md`.
- **After:** a new script starts from the skeleton and the checklist; `tests/skeleton.bats` runs the skeleton, so it cannot drift from the library.
- **Record:** PR #109.
- **Lodestar:** none yet.

### The output and the flags were Unicode-only and set by hand
- **Before:** every printer wrote its glyph as a literal, so a terminal without UTF-8 showed garbage, a script's flags were its own (no `-n`, `-y` or `-t`), the timestamps existed only in the run log and `upgrade.sh`, a run ended with no list of what took the time, and an old bash failed with a syntax error far from the cause.
- **Fix:** the library gained glyph variables with an ASCII fallback (`ORRERY_ASCII=1`, or a locale that names no UTF-8), the leading flags `-n`, `-y` and `-t`, `start_output` for `ORRERY_TS=1`, a step table before the closing line, `use_lib NAME` and a bash 5 check as its first statements. By default every message is byte-identical to before; the call sites move in the next PRs (task 9).
- **After:** `tests/glyphs.bats`, `tests/flags.bats` (a pty test shows `confirm`'s prompt before the answer under stamping), `tests/steps.bats` and `tests/use-lib.bats`.
- **Record:** PR #110.
- **Lodestar:** none yet.

### The scripts still had their own source lines, bare glyphs and absolute paths
- **Before:** 14 scripts sourced `post`, `ovh-env` or `rolling` by path, 7 scripts printed a literal `✓`, `✗`, `⚠` or `▶` (so `ORRERY_ASCII=1` left them as they were), `fail` printed both a `✗` line and an `::error::` line under Actions, `-h` did not name `-n`, `-y` and `-t`, and messages named a state or config path with the whole home directory (`/home/<user>/.local/state/orrery/...`).
- **Fix:** the scripts load libraries with `use_lib`, print every glyph from a `G_*` variable, `fail` prints the annotation only under Actions, `help_common` lists the shared flags, and every message that names a state or config path prints it through `display_path` (`~/...`; the `▶` lines keep the real path).
- **After:** `tests/use-lib.bats` (no direct `source` of a library), `tests/glyphs.bats` (no bare glyph outside `common.sh`), `tests/paths-display.bats` (no message names the test `HOME`) and `tests/flags.bats` (`-h` names the flags).
- **Record:** PR #111.
- **Lodestar:** none yet.

### The headers, the data scripts and the temp files followed no rule
- **Before:** only the skeleton had the three header lines, so a script's variables and exit codes lived in its prose and in `-h`, and nothing compared them; six scripts print data on stdout with nothing saying which subcommands; `image.sh` ran on any host; ten scripts made their temporary directory with a bare `mktemp -d`; `certs.sh` copied the old bundle, state and configs to their final names and let `talosctl` write the kubeconfig in place; `rolling.sh` and the other libraries were executable.
- **Fix:** every script has `# Usage:`, `# Environment:` and `# Exit codes:`, and `-h` names the same variables (ten scripts gained the variables they read but did not list); the data scripts carry `# stdout: data`; `image.sh` refuses a host that is not Linux x86_64 (exit 2); `make_private_dir` makes the temporary directories (a directory that can hold a large file stays under `TMPDIR`, because `$XDG_RUNTIME_DIR` is a small tmpfs); `certs.sh` writes its outputs to a temporary name and renames; the deviations carry `# standard SNN:` comments; the libraries are mode 644.
- **After:** `tests/script-headers.bats`, the host check in `tests/image.bats` and the S52 test in `tests/certs.bats`.
- **Record:** PR #112.
- **Lodestar:** none yet.

### Whole-second durations in two test assertions turned main red after PR #112
- **Before:** after PR #112 merged, CI on main failed one test: `tests/glyphs.bats` "UTF-8: the printers print the characters they always printed". It expected the exact line "✗ 1 of 2 checks failed (0s)" and the runner printed (1s); the same test passed on the PR's own CI run. The check runner and the step table measure in whole SECONDS, so a run that starts late in a second reads 1s even with no sleep. The first table test in `tests/steps.bats` asserted 0s three times in the same way; its duration test had already been fixed in PR #111 by setting SECONDS by hand.
- **Fix:** the assertions accept any whole-second duration (`[0-9]+s`), since those tests check glyphs and order.
- **After:** the duration itself stays pinned by the `tests/steps.bats` test that sets SECONDS by hand. No other test asserts a measured duration; the "within 1s" lines in `tests/lab.bats` are configured timeouts.
- **Record:** PR #113.
- **Lodestar:** none yet.

### -t lost or delayed the last lines at exit: its filters were never waited for
- **Before:** after PR #113 merged, CI on main (run 49479407733) failed one test: the pty test in `tests/flags.bats` ("on a terminal, confirm's prompt shows before the answer is typed, under stamping") did not see `confirmed-done`. The test looked flaky (it passed on the PR's CI and after #110 and #111) and was right. `stamp_output` ran `exec > >(_stamp_lines) 2> >(_stamp_lines >&2)`, and bash never waits for a process substitution, so at exit the last lines could still be inside a filter: lost when `script(1)` closed the pty, late in a file, printed after the shell prompt on a terminal.
- **Fix:** `stamp_output` saves the original stdout and stderr and records the filters' PIDs; the EXIT trap (`_stamp_finish`, after the run log's closing) restores the descriptors, so each filter sees EOF, and waits for both (at most 5 s each). The exit status is unchanged.
- **After:** `tests/flags.bats`: the order test (2000 lines on each stream into files, all there and stamped when the script returns), the exit-status test and the `-t` plus run log test.
- **Record:** PR #114.
- **Lodestar:** none yet.

### A wrong ORRERY_ENV exited 1, a failure, in three scripts and 2 in the rest
- **Before:** `need_local`, `ovh-firewall.sh` and an unknown `ORRERY_ENV` refused with exit 2, but `ovh-check.sh`, `ovh-allowlist-check.sh` and `tofu.sh` (a root that does not belong to the environment) ended with the result line's exit 1, so a caller could not tell a wrong environment from a failed check.
- **Fix:** the three refusals print the same lines and exit 2, through one library function `fail_usage MESSAGE` (the ✗ line, the result line, exit 2; `summary` takes the failing code from a variable only `common.sh` sets). `tofu.sh`'s "root must be machines, talos or ovh" is a wrong argument and exits 2 too. No caller in the scripts, the Makefile or the workflows tests those scripts' status.
- **After:** `tests/env-contract.bats` "every wrong-environment refusal exits 2" runs every refusing script under the wrong and an unknown environment; the three scripts' own tests assert 2.
- **Record:** PR #115.
- **Lodestar:** none yet.

### A usage error dumped the whole help, a `~` path read as missing, and a stopped lab said "run make status"
- **Before:** the owner's three reports of 2026-12-15. `make writer-check` without `ACKS_FILE` printed one useful line, then the whole `-h` (about 50 lines); it named `--acks-file`, not the variable used. `ACKS_FILE=~/...` typed in zsh reached the script as a literal `~` (zsh expands `~` only at the start of a word), and "~/... is missing" looked like a real home path. With the lab stopped, the API guard said "run make status", and `make status` then said "run make start".
- **Fix:** `usage_error` prints the message, the `Usage:` block of the script's own `-h` (`usage_synopsis`) and `Run <script> -h for the full help.`; a missing required option names its make variable (writer check and run, probe run, etcd recover, nodes reboot, upgrade, host report), and `writer.sh check` names the newest acks file; `expand_home` reads every file or directory option, and `need_file` says when the `~` is still literal; `need_cluster` on a local lab reads the VM states and says `the lab is stopped (N of N nodes shut off): run make start`.
- **Fourth report:** `make ovh-check` in the default environment ended `✗ 1 of 1 check failed`, with no command to run. A wrong-environment refusal (`fail_usage`, `need_local`) now adds `run it as: ORRERY_ENV=<env> make <target>` (the banner's target; without make, the script call), and the result line says `✗ refused (exit 2, Ns)`.
- **After:** `tests/common.bats` ("a usage error prints the message, the Usage: lines and a pointer to -h, never the whole help", the `expand_home` tests), `tests/guards.bats` (the four stopped-lab cases), and one test per script for the variable name or the `~` path.
- **Record:** PR #116.
- **Lodestar:** none yet.

### A stopped lab still printed 16 seconds of kubectl errors from the scripts that had no guard
- **Before:** the owner's report of 2026-12-15, after #116. With the lab stopped, `make capacity-check` printed five kubectl `memcache.go ... no route to host` lines three seconds apart, `Unable to connect to the server`, the script's own `cannot read the nodes (is the cluster up? make cluster-up)`, then `✗ capacity.sh failed (exit 1, 16s)`: the wrong command (a stopped lab needs `make start`), the wrong exit (an API that does not answer is exit 2) and 16 s of noise.
- **Cause:** `need_cluster` (#116) was called by `nodes.sh`, `upgrade.sh`, `writer.sh` and `gitops.sh` only. `capacity.sh`, `ca.sh`, `drill.sh`, `etcd-offsite.sh` and `certs.sh restart` went straight to kubectl and had their own after-the-fact messages.
- **Fix:** each of them runs `need_cluster` before its first cluster call, and `capacity.sh`'s own `make cluster-up` hint is gone. Other `cluster-up` hints stay: `post::nodes_ready` (a failed node list after cluster-up itself) and the "kubeconfig is missing (make cluster-up writes it)" lines (a missing file, not a stopped lab).
- **After:** `tests/capacity.bats` ("capacity on a stopped lab says run make start, exits 2 and never calls kubectl's API") and `tests/guards.bats` ("every script that calls the cluster checks it first"), a static scan with a list of reasoned exceptions.
- **Record:** PR #117.
- **Lodestar:** none yet.

### `make image-fetch -n` downloaded the image: a curl that bypassed run, and reads that nobody could see
- **Before:** the owner asked (2026-12-15) what a `-n` run of `make image-fetch` runs. `image.sh` called `curl` directly for the factory's schematic POST and for the 1800 s image download: neither printed a line, and `-n` still downloaded the image into the cache, checked it against the pin, wrote `image.sha256` and `schematic.id`, and moved it into place. Reads in every script ran silently; the only way to see them was `bash -x`, which prints secrets.
- **Fix:** `-v` / `ORRERY_VERBOSE=1` / `make <target> V=1` print each read as a masked `▷` line (`run_read`); the download goes through `run` (`▶`), and under `-n` `image.sh` prints it and ends with `dry run: <name> was not downloaded` (no download, no pin, no move); the cache directory's `mkdir` and `chmod` go through `run` too, so `-n` creates nothing. The POST is a read and still runs under `-n`.
- **After:** `tests/verbose.bats` and `tests/guards.bats` ("every call to an external tool is shown"), a static scan with a list of reasoned exceptions; the scripts not yet converted were listed there as S95b (done in the next entry).
- **Record:** PR #118.
- **Lodestar:** none yet.

### Tests wrote into the real state directory: a test run on 2026-12-14 left 30 run logs there, and the newest-30 pruning deleted the owner's real run logs
- **Before:** a test run with the owner's real HOME wrote 30 `*-down.log` run logs into `~/.local/state/orrery/local/logs` within 17 seconds and touched the lock there. The run log keeps the newest 30, so these test logs pruned every real run log older than them. Each test file set its own HOME in `setup`, so one file did not, or a run used a HOME the file did not replace. Rerunning every test file of the 2026-12-14 tree with an empty scratch HOME left nothing in it, so the writing file was not found; the class of fault, not one file, is what is fixed.
- **Fix:** `tests/setup_suite.bash` now exports `HOME` to a directory under `BATS_RUN_TMPDIR` and unsets `XDG_CONFIG_HOME`, `XDG_STATE_HOME`, `XDG_CACHE_HOME` and `XDG_DATA_HOME` (`XDG_RUNTIME_DIR` stays), for every test file; a file that sets its own HOME still does.
- **After:** `tests/glyphs.bats` "every test file runs with a suite HOME, never the caller's" runs a nested suite under a fake caller HOME and asserts the HOME it sees is the suite's and the caller's stays empty; the whole suite ran with an empty scratch HOME that stayed empty.
- **Record:** PR #116.
- **Lodestar:** none yet.

### `-n` ran or hid more tool calls: `ovh-image.sh` and `tofu.sh` wrote with no `▶` line, and most reads were invisible with `-v`
- **Before:** after #118 (`image.sh`, `status` and the library), 22 scripts still called `kubectl`, `talosctl`, `openstack`, `helm`, `curl` and `tofu` directly, so `-v` showed none of their reads. Three of those calls were writes that bypassed `run`, so `-n` ran them: `ovh-image.sh` (`openstack image set`, the 1800 s image download with a pin and a move, `openstack image create`, with a decompress before it) and `tofu.sh` (the apply of a plan, and every command that is neither a retried read nor an apply: `validate`, `fmt`, `state`, `import`). `-n machines apply` with `ORRERY_YES=1` applied.
- **Cause:** the guard's list of unconverted scripts (S95a) was a stop-gap. Two S95a gaps came out on the way: `retry -- run_read tool` did not work at all (`timeout` cannot execute a shell function: exit 127), and `-v` was a usage error in a `data_script` (`tofu.sh`, `virt.sh`), which sets `quiet` itself, and `make V=1` was silently dropped there.
- **Fix:** every call goes through `run` (`▶`, written) or `run_read` (`▷`, a read); `retry` takes `run_read` as the first word of its command (`run` is refused, exit 2: a write is never retried), prints the line once per try and gives `timeout` the bare command. `ovh-image.sh` under `-n` prints the set, the download and the upload and ends with `dry run: <name> was not ...` (no pin, no move, no readback of a property that was not set); `tofu.sh -n` prints the apply and any other command and runs neither. `parse_args` counts only a `-q` on the command line, so `-v` and `V=1` work in a data script. The guard's list now holds `virt.sh` only; a call run cannot wrap carries `# not wrapped: REASON` (the two `talosctl` calls of `certs.sh` that write a private file). The scan also sees calls after `timeout`, `sudo` and `env`.
- **After:** `tests/verbose.bats` (retry with `run_read`, and its refusal of `run`), `tests/nodes.bats`, `tests/ovh-check.bats`, `tests/tofu.bats` (the `▷` families and the `-n` apply and command), `tests/post.bats`, `tests/ovh-image.bats` (`-n`), and `tests/guards.bats`.
- **Record:** PR #119.
- **Lodestar:** none yet.

### The shell standard was checked in pieces, so nobody could say which rule was held by what
- **Before:** the standard has 60 S-rules; the tests held some of them in ten files, under names that did not carry the rule, and the library table of `scripts.md` lacked a row for about fifty public functions. Four libraries started with a shebang the standard forbids, and no test said so.
- **Cause:** each task of the hardening plan tested its own rules and documented its own functions; nothing compared the whole.
- **Fix:** `scripts.md` has a Conformance table (every rule mapped to its test, or to who reviews it) and a Deviations list; `tests/shell-standard.bats` holds the rules no other file tested (S01, S03, S05, S12, S40, S54, S80, S82, S85, S94), checks that the table names tests that exist and covers the standard's rules (S90), and that every `# standard SNN:` comment has its row (S91); `tests/docs.bats` compares the library's public functions with the table, both ways (S88). The three libraries other than `common.sh` lost their shebang; `common.sh` keeps it, with a `# standard S01:` comment. The skeleton shows `make_private_dir`, a `step` and `fail_usage` now, and `tests/skeleton.bats` checks it. `tests/gitops.bats` checks that the generated database password never reaches a command line.
- **After:** the tests above. Not checked statically, and held by review: S06, S28, S31 (the library has no `need_env`; a required variable is checked by hand), S60. `make <target> -v` is make's own `--version`: `troubleshooting.md` and `scripts.md` say so (verbose with make is `V=1`).
- **Record:** PR #120.
- **Lodestar:** none yet.

### `V=1 make <target>` printed no `▷` lines, and the `▷` and `▶` lines showed full absolute paths
- **Before:** `V=1 make status` ran silent; only `make status V=1` and `ORRERY_VERBOSE=1` worked. A `▷ /home/<user>/.../orrery/scripts/virt.sh list --all` line was long and carried the user's home path.
- **Cause:** `V` was in the Makefile's `PER_TARGET_VARS`, so an environment `V` was blanked like `NODE` or `HOST`. That guard is for variables that choose a target; verbose only adds read-only stderr output. The printer quoted each argument as it was.
- **Fix:** `V` is run-wide (environment or command line), out of `PER_TARGET_VARS`. `_quote_argv` shows an argument that starts with the repository root as `scripts/...` (`display_path`), after the masking, for display only.
- **After:** `tests/verbose.bats` (environment `V=1`, `NODE` still blanked, `▷` and `▶` short paths, outside paths unchanged, a secret in a shortened path masked).
- **Record:** PR #121.
- **Lodestar:** none yet.

### One dropped chart download made `make gitops-lint` print 40 lines
- **Before:** one `helm pull` of the Argo CD chart got a reset connection and `make gitops-lint` failed with about 40 lines; the repository answered seconds later and the ovh half of the same run pulled fine.
- **Cause:** the pull had no retry (only the Gateway API curl did). `fetch_sha` runs inside `$(...)`, where the ERR trap is inherited but errexit is not, so it went on to `sha256sum` and `cut` on a missing archive. Every check that reads the render then reported `found nothing`, one line per item, and buried the one real cause.
- **Fix:** `fetch_sha` pulls through `retry` (3 tries, 120 s each) and returns at once with one `download failed from <url> after 3 tries` line; its callers stop on it. `gitops-lint.sh` skips the checks that read the render when it failed, with one `not checked, the chart render failed (see above)` line per group. No global `inherit_errexit`.
- **After:** `tests/addons.bats` (a pull that fails once passes with one retry warning; one that always fails gives one line and no `sha256sum` error or `command failed`) and `tests/gitops-lint.bats` (one line per group, none when the render worked).
- **Record:** PR #122.
- **Lodestar:** none yet.

### The bats suite took 12 minutes, one thing at a time
- **Before:** `make scripts-check` ran 1,579 tests serially: 740 s on a fresh clone (694 s summed). The 30 slowest tests were only 22% of it. By file: `gitops.bats` 126 s (203 tests), `certs.bats` 71 s, `lab.bats` 59 s, `upgrade.bats` 48 s, `ovh-allowlist.bats` 36 s, `verify.bats` 32 s, `writer.bats` 31 s, `probe.bats` 31 s. One test ("a verify plan that fails") took 30.1 s.
- **Cause:** nothing ran at once. The 30 s test sent a failing `tofu plan` through `retry` (3 tries, 10 s and 20 s of real `sleep`); every other test that fails a retried command used `tests/stubs/nosleep`, this one did not.
- **Fix:** `BATS_JOBS` (default: the cores) runs files in parallel with `bats --jobs N --parallel-binary-name rush --no-parallelize-within-files`; `rush` 0.11.1 is pinned (bats' default runner is GNU parallel). `gitops.bats` is split by subject into four files (`gitops.bats` 46 tests, `gitops-addons.bats` 72, `gitops-kyverno-cnpg.bats` 49, `gitops-backup.bats` 36; 203 moved verbatim, the shared setup is `tests/lib/gitops-fixture.bash`), 21 to 47 s each. The 30 s test stubs `sleep` (0.24 s). Parallel-only failures: `tests/state.bats` "it refuses while an ovh run holds ovh/.lock" left `flock`'s child reading a fifo for 30 s after its teardown killed only `flock`, and rush failed the file (`WaitDelay expired before I/O complete`); the teardown now kills the child too. BW01 (`retry.bats`, a `run` of a missing command) and BW02 (five files that use `run` flags) are gone. The bats step also runs without the caller's run-wide settings (`V=1`, `ORRERY_ENV`, `DRY_RUN`, ...). No test was tagged serial.
- **After:** 24 jobs: 102 to 103 s (serial 740 s); 2 jobs (CI's cores): 361 s, measured on a laptop with a load of 15 from other work. 1,589 tests (1,579 and ten for `BATS_JOBS`, the rush pin and the environment), no `not ok`, no `BW0` line, twice.
- **rush and the network:** `rush -V` (`--version`) checks for an update; `rush -h` shows no flag to turn that off, and a normal run does not need it. `strace -f -e trace=connect rush -j 2 'echo {}'` showed 0 `connect(` calls (none, not even a Unix socket).
- **Record:** PR #123.
- **Lodestar:** none yet.

### The Actions budget ran out halfway through December
- **Before:** on 2026-12-16 GitHub refused to start PR #123's `CI OK` job: "recent account payments have failed or your spending limit needs to be increased". orrery was private, so its CI used the owner's personal Actions minutes (about 2,000 free a month). From December 1 to 16 it ran 294 CI runs: 172 on PRs and 122 on `main` after each merge. Each run was about 21 billable minutes after #123, and 29 before.
- **Cause:** a private repository pays for every CI minute beyond the free allowance, and this lab's rate of PRs needs several times that allowance. The biggest spike (Dec 3–5) was another repository's CI, run under the personal account before it moved into the organization.
- **Fix:** the owner raised the budget for December. orrery is published:
  - a read-only audit of every commit on every ref (864, including GitHub's 123 PR refs), every PR title and body, and the repository's other surfaces found no identity, address or ID worth hiding;
  - the 476 old workflow runs were deleted, because their logs would have become public;
  - this PR adds the Apache-2.0 license.
- **After:** CI on standard runners is free for public repositories. Secret scanning push protection, a ruleset on `main` requiring `CI OK`, and approval for outside contributors' workflows follow the switch.
- **Record:** PR #124.
- **Lodestar:** none yet.

### The Scripts job was cancelled at its time limit
- **Symptom:** CI's `Scripts (shellcheck, shfmt, bats)` job is cancelled (not failed), with no `not ok` line, and `CI OK` fails.
- **Cause:** the job hit `timeout-minutes` while the tests still ran: 1313 tests took 8 to 10 minutes on the runner, under a 10-minute limit (run on `main`, 2026-12-14, PR #97).
- **Fix:** the limit is 20 minutes since 2026-12-14.
- **Record:** PR #98.
- **Lodestar:** n/a: a rule of this repository.

### A stop test failed on main: a 1 s deadline on a busy runner
- **Before:** after #124 merged, CI on main failed one test, `stop: workers are shut down, and off, before the control plane is asked` (status not 0). The same tree had passed in the PR's run.
- **Cause:** `tests/stop-start.bats`' `setup()` gives every test `ORRERY_STOP_TIMEOUT_SECONDS=1`, which keeps the forced-power-off tests fast. Four tests expect a graceful stop under that same 1 s. When the stubbed shutdown and the polling took over 1 s (bats now runs files in parallel on a 2-core runner, since #123), `stop.sh` took the forced-power-off path. Without a terminal or `ORRERY_YES` it refuses, so it exits 2. With `STUB_SHUTDOWN_SLEEP=1.5`, all four failed locally the same way.
- **Fix:** the four graceful tests set `ORRERY_STOP_TIMEOUT_SECONDS=30` themselves. The graceful path returns as soon as the nodes are off, so this costs no time. The forced tests keep 1 s.
- **After:** with `STUB_SHUTDOWN_SLEEP=1.5` the four pass, and the file is 19/19 with and without `GITHUB_ACTIONS=true CI=true`.
- **Record:** PR #125.
- **Lodestar:** a timeout that a test needs to expire belongs only to the tests that expect it to expire. Tests of the success path get a generous one.

### A leak test matched another test's process while bats ran files in parallel
- **Before:** after #125 merged, CI on main failed `values reach the logger through a file of mode 600 in a mode-700 directory, not through argv or the environment` (`tests/runlog.bats`). Its output had an extra `ENV-LEAK` line.
- **Cause:** to prove a registered value never reaches another process, the test scans every process on the machine: `ps -eww` for argv, and `/proc/[0-9]*/environ` for the bare word `SENTINEL`. Since #123, bats runs test files at the same time. `tests/redact.bats` runs a child with `SENTINEL-HIDDEN-VALUE` in its environment, and whenever the two overlapped, the scan found that word in a process that had nothing to do with the logger. With an unrelated `env OTHER_TEST_SENTINEL=1 sleep 60` running, main's version failed every time.
- **Fix:** the test writes a probe unique to its run (`LeakProbe<random><random>x<test number>`) into the script's text, never into an environment variable, which would itself be the leak it looks for. It scans for exactly that probe.
- **After:** the same check passes next to the unrelated process. `tests/runlog.bats` is 19/19 with and without `GITHUB_ACTIONS=true CI=true`. Two full suite runs as a loaded 2-core runner (`taskset -c 0,1`, 2 jobs, two busy loops on the same CPUs) passed 1,591/1,591 each.
- **The other suspects** a scan turned up (short deadlines, wall-clock bounds, background processes) passed under that load, and each was checked against the code: they expect their deadline to expire, or kill only their own PIDs.
- **Record:** PR #126.
- **Lodestar:** a test that scans the whole machine must look for a value no other test can hold; a fixed word is shared by every test running at the same time.

### A step-duration test read one second more on a busy runner
- **Before:** after #126 merged, CI on main failed `a step's duration runs to the next step; the last one to the result line` (`tests/steps.bats`): `[[ "${stderr}" =~ two\ +1s ]]` did not match.
- **Cause:** the test set `SECONDS` by hand (100, 102, 103) and asserted exact durations of 2 s and 1 s. Bash keeps counting wall-clock seconds after an assignment, in whole seconds, so when a second boundary passes between `SECONDS=103` and the library reading it, the step reads 2 s. Since #123 ran test files in parallel, a busy 2-core runner leaves more time between the two. With `sleep 1.1` after the middle assignment, main's version fails every time.
- **Fix:** steps 10 s and 20 s apart, each duration accepted within 2 s, because a read can only land late, and on a busy machine by a second or two. The other possible ways of measuring stay outside the ranges: the last step timed from the start of the run would be 30 s.
- **After:** the same `sleep 1.1` passes. `tests/steps.bats` is 9/9 with and without `GITHUB_ACTIONS=true CI=true`. A scan of every test for a hand-set `SECONDS` or an exact duration found no other: the rest accept a range or compare configured values, not measured time.
- **Record:** PR #127. This is the third timing failure on main since #123, after #125 (a 1 s stop deadline) and #126 (a machine-wide process scan).
- **Lodestar:** a test that sets the clock by hand must allow for the clock to keep moving; an exact duration is exact only if nothing reads wall time.

### One GitHub 504 failed a tool download, and CI with it
- **Before:** on 2026-12-16 a GitHub 504 on the tofu download failed CI twice in an hour (infra #92 and orrery #129, both first CI runs). `scripts/check/tools.sh` called `curl` once.
- **Fix:** the download passes `--retry 3 --retry-delay 5 --retry-connrefused`. curl's own retry repeats only transient answers (a timeout, 408, 429, 500, 502, 503, 504) and honours `Retry-After`; a 404 fails at once, which the library's `retry` would not do. No `--retry-all-errors`. The sha256 check after the download stays the only trust: a retried transfer starts over.
- **After:** `tests/tools.bats` checks the three flags and the absence of `--retry-all-errors`.
- **Record:** PR #130.
- **Lodestar:** the same flags belong in infra's and Pages' tools scripts (own PRs).

### The OpenTofu had no security scan
- **Before:** `make tofu-check` ran `tofu fmt`, `validate` and `test`. Nothing read the `.tf` files for security problems, though infra and the template run checkov over theirs.
- **Fix:** checkov 3.4.5 (infra's version, `uv:checkov` with a hashed `tools/requirements/checkov.txt`) is the last step of `scripts/check/tofu.sh`: `--framework terraform --compact --skip-download`, `.tools/` and `tests/` skipped. It fails on a failed check, a parse error (checkov only warns), a non-zero exit with clean counts, no JSON, and a scan that saw no check, as infra's `policy.sh` does.
- **After:** on the three roots it reports 4 passed, 0 failed: checkov has few checks for the libvirt, Talos and OpenStack providers, so no skip and no `.tf` change was needed. `tests/check-tofu.bats` covers the clean, failed, parse error, crash, no JSON and nothing-scanned cases with a stub.
- **Record:** PR #131.
- **Lodestar:** a scanner that exits 0 on an empty scan needs a count floor; "0 failed" alone passes a run that looked at nothing.

### The rendered manifests had no security scan
- **Before:** `make gitops-lint` checked schemas, replicas and requests. Nothing scored the rendered Applications and the plain manifests against the NSA and MITRE controls, though the owner asked for kubescape.
- **Fix:** `make gitops-scan` (`scripts/check/gitops-scan.sh`) runs kubescape v4.0.21 offline over the local and ovh renders and the manifests under `gitops/`. The control artifacts are pinned: regolibrary v2.0.39 `nsa`, `mitre` and `default_config_inputs` rows in `tools/pins.tsv`, installed by `make tools` (a data row links nothing into bin), re-verified by sha256 at each scan; `controls-inputs.json` is derived from the inputs file with `jq`. Findings are `⚠`, exit 0 (advisory); a failed render, an altered artifact, a crash, no JSON, a missing framework or fewer than 150 resources fail. Exceptions: `gitops/kubescape-exceptions.json`, each with a `reason`.
- **After:** first run, 209 resources per environment: NSA 81.4% (0 critical, 6 high, 8 medium, 1 low), MITRE 82.3% (0 critical, 5 high, 7 medium, 0 low), the same for local and ovh. `tests/check-gitops-scan.bats` covers the cases with stubs. Which controls become blocking is a later triage with the owner. Offline proof: `unshare -rn` is refused here (`write failed /proc/self/uid_map: Operation not permitted`), so the scan's own kubescape command line ran after the render under `strace -f -qq -e trace=network`: exit 0, the same scores (NSA 81.4, MITRE 82.3) and no network syscall at all (0 `socket`, `connect`, `sendto`, `sendmsg`, `recvfrom`, AF_UNIX and netlink included; the trace held only signals). The control, a `curl` to a closed port under the same filter, showed 3 `socket`, 3 `connect`, 5 `setsockopt`, 2 `getsockname` and 1 `getsockopt`. kubescape v4 has no update-check or analytics switch in `--help` or its strings; the script also unsets `OTEL_EXPORTER_OTLP_ENDPOINT` for the call as belt and braces (it exports telemetry only when that is set); the trace is the proof.
- **Record:** PR #132.
- **Lodestar:** `kubescape download artifacts` writes re-serialised files, not the release assets; the release's framework files carry no rules (the binary has them), so pin the release assets and derive only `controls-inputs.json`.


### The kubescape scan could not fail
- **Before:** `make gitops-scan` printed `⚠` lines and always exited 0, so a new high finding (a privileged container, host paths, no limits) passed CI unseen.
- **Fix:** `scripts/check/gitops-scan.sh` fails (`✗`, exit 1) on every failed control of high or critical severity, by the report's own `severity` field, on a resource with no exception; medium and low stay `⚠`. `gitops/kubescape-exceptions.json` holds 15 entries in kubescape's own format (the report marks the covered resources `w/exceptions`), each with a `reason` and a `reviewBy` (2027-06-16, or 2027-01-31 for memory limits and secret-reading roles, which wait for their own PRs); a `reviewBy` within 30 days is `⚠`, a past one `✗`. No Helm value and no manifest changed. `ORRERY_TODAY` is a test seam, refused outside bats. The gate fails closed (no `results`, or an unknown severity, is `✗`), and an exception must be one control and literal resources (`.*` only for C-0270); a stale one is `⚠`.
- **After:** both environments: 0 unexcepted high or critical findings, `make gitops-scan` exits 0. `tests/check-gitops-scan.bats` has the high, critical, excepted, medium, past, due-soon and seam cases.
- **Record:** PR #134.
- **Lodestar:** kubescape marks an excepted resource in its report (`subStatus: w/exceptions`), so the gate reads its verdict instead of matching resources itself; a jq read inside a process substitution swallowed its own crash, so read into a variable and fail on the exit code.

### The roles that read Secrets were excepted as one block
- **Before:** C3b recorded C-0015 ("list Kubernetes secrets") as one exception for 20 ServiceAccounts, with "waits for its follow-up PR" and `reviewBy` 2027-01-31.
- **Review:** 27 roles grant Secret access, all from upstream charts:
  - 15 ClusterRoles bound cluster-wide: 13 with rules naming `secrets`, plus Argo CD's two wildcard ClusterRoles;
  - 12 Roles in one namespace: 11 naming `secrets`, plus Velero's wildcard Role.

  Each grant was read for what its component does with Secrets, and each entry's reason now states the grant's real scope and verbs:
  - **By design** (`reviewBy` 2027-06-16):
    - Argo CD: the controller is cluster admin, and the server can get, patch and delete any resource;
    - cert-manager: it reads and writes certificate, issuer and ACME Secrets cluster-wide;
    - Kyverno: Roles in its own namespace only;
    - Longhorn: it reads cluster-wide and has every verb in its namespace;
    - the Prometheus operator: it reads referenced Secrets and writes the generated config, cluster-wide;
    - Velero: it is bound to `cluster-admin`.
  - **Reducible** (`reviewBy` 2027-01-31; values changes that Argo CD applies to the lab, so they go to the owner):
    - Grafana's dashboard and datasource sidecars read Secrets cluster-wide;
    - kube-state-metrics lists Secrets for its `kube_secret_*` metadata metrics;
    - the CloudNativePG operator and its Barman Cloud plugin have cluster-wide CRUD on Secrets, where a namespace-scoped operator may do.

    `gitops/values/loki.yaml` already turned off Loki's rules sidecar for the same reason.
  - **An offline blind spot:** bindings to the built-in `cluster-admin` (Velero's server, and Longhorn's support-bundle ServiceAccount) carry no rendered rules, so an offline scan sees no Secret grant there. A check that names every binding to `cluster-admin` would close it.
- **After:** nine C-0015 entries in place of one, three with the early date; `make gitops-scan` exits 0 with 23 exceptions, 0 unexcepted high or critical, 0 stale, in both environments.
- **Record:** PR #136.
- **Lodestar:** an exception without its own reason is a to-do; the review is what turns it into an acceptance, or into a change.

### Grafana and kube-state-metrics no longer read Secrets cluster-wide
- **Before:** the two reducible C-0015 entries of PR #136 ("C-0015 Grafana", "C-0015 kube-state-metrics", `reviewBy` 2027-01-31). Grafana's dashboard and datasource sidecars ran with `resource: both` and its ClusterRole named `configmaps` and `secrets`; kube-state-metrics listed and watched Secrets for its `kube_secret_*` metadata metrics.
- **Fix:** in `gitops/values/monitoring.yaml`:
  - the dashboard and datasource sidecars have `resource: configmap`. No dashboard or datasource here comes from a Secret (28 labelled objects in the render, all ConfigMaps);
  - `grafana.rbac.useExistingClusterRole: monitoring-grafana-clusterrole`, and that ClusterRole (core `configmaps`, get, watch, list) is in `extraManifests`;
  - kube-state-metrics has an explicit `collectors` list, the chart's default of 94.3.0 without `secrets`. Nothing in the rules or dashboards uses `kube_secret_*`.

  The two exceptions are removed. Argo CD rolls the Grafana and kube-state-metrics Pods when it applies the change.
- **After:** in the render of both environments no ClusterRole or Role bound to Grafana's ServiceAccount names `secrets` (the binding's `roleRef` is `monitoring-grafana-clusterrole`), and kube-state-metrics' ClusterRole and `--resources` lack it. `make gitops-scan` exits 0 with 21 exceptions, 0 unexcepted high or critical, 0 stale, in both environments.
- **Record:** PR #137.
- **Lodestar:** `resource: configmap` alone left `secrets` in Grafana's ClusterRole: the chart (grafana 14.7.0, `templates/clusterrole.yaml:14-17`) hardcodes it whenever a sidecar is enabled, and no value drops it. Read the rendered rules, not the value's name. On a Grafana chart bump compare the chart's ClusterRole with ours: a new sidecar may need more than ConfigMaps. The name is the chart's own, because a binding's `roleRef` can't change.

### A binding to a built-in role was invisible to the scan
- **Before:** kubescape reads the rules of rendered roles. A binding to a built-in ClusterRole (`cluster-admin`, `view`, `admin`, `edit`, `system:*`) has none, so the scan saw nothing there, and a chart bump could add one unnoticed. The lab had five, all ClusterRoleBindings: Velero's server and Longhorn's support bundle to `cluster-admin`, and Kyverno's admission, background and reports controllers to `view`.
- **Fix:** `make gitops-scan` lists, per environment, every ClusterRoleBinding and RoleBinding in the render and the plain manifests under `gitops/` (the same objects as the kubescape scan) whose `roleRef` is a ClusterRole none of them defines, and matches each subject by (role, kind, namespace, name) against `gitops/builtin-role-bindings.json` (literal entries with a `reason` and a `reviewBy`). A missing pair is `✗`, a stale entry `⚠`, a malformed entry or a past `reviewBy` `✗`. It reads the render with the pinned `yq` (the render holds a `!!value` tag that PyYAML's `safe_load` refuses). The date checks share one helper with the exceptions. It fails closed: no ClusterRole or binding in the scanned objects, or in the chart render alone, a failed `yq` or `find`, and a duplicate entry are `✗`, so it never passes on nothing, and the `✓` line prints the count found, not the file's length. `tests/check-gitops-scan.bats` covers the cases with a small render and file.
- **After:** the five bindings are in the file with their reasons (`reviewBy` 2027-06-16); both environments' renders bind the same five, so none is stale.
- **Record:** PR #138.
- **Lodestar:** a scanner that reads rules cannot see a grant given by name; list the named roles the render does not define, and require each to be accepted with a reason.

### The images the lab runs had no vulnerability scan
- **Before:** `make gitops-lint` and `make gitops-scan` checked the manifests. Nothing looked at the images they name, though the lab runs about 50 third-party ones.
- **Fix:** `make addons-scan` (`scripts/check/addons-scan.sh`) runs grype v0.122.1 (a pin with its sha256) over every image the manifests and Talos name: `image:` and `imageName:` of the local and ovh renders and the Cilium manifests, the images named in container args, env values and ConfigMaps, the plain manifests under `gitops/`, and the Talos images (installer, talos, `talosctl image default`), each straight from its registry (`registry:`, no docker). The template's images are skipped by their repository from `gitops/values/app.yaml` (its own CI scans them). The vulnerability DB is not pinned: it is current facts, fetched with `retry` into `.tools/cache/grype/db`; layers unpack under `.tools/cache/grype/tmp` through `TMPDIR` (the machine's `/tmp` is a RAM disk) and are deleted after each image. Findings are `⚠`, exit 0; an empty or short image list, a DB that cannot be fetched, an unpullable image, a missing report and a crash fail. `images.yml` runs it weekly and on a PR that changes `addons/charts.lock`, `gitops/`, `.github/workflows/images.yml` or `scripts/check/addons-scan.sh`, and uploads the JSON reports; it is not in `CI OK`.
- **After:** first run, 65 images scanned and 3 skipped (2 of the template, 1 Helm test hook: Grafana's `bats/bats` test pod, which Argo CD never runs), in about 12 minutes with the DB already present. Sources: the renders 37 (`image:`, `imageName:`), args, env and ConfigMaps 17, plain manifests under `gitops/` 2, Talos system 12. 46 critical and 1322 high findings (the Longhorn images, redis, the Talos kubelet and flannel, the barman-cloud sidecar carry most). `tests/check-addons-scan.bats` covers the cases with stubs. Which findings matter is a later triage with the owner. Two earlier versions of the list were partial: the first missed `imageName:`, so the Postgres image the database runs was never scanned; the second read only `image:`, `imageName:` and `SIDECAR_IMAGE`, and so missed 17 images named in args, env and ConfigMaps (prometheus-config-reloader, longhorn-engine, instance-manager, the CSI sidecars, cert-manager's acmesolver). What remains unseen: an operator that starts pods from an image compiled into it; `scripts.md` has the read-only `kubectl | diff` that finds one. A failed render now stops the run before the scan, and the floors are per source (renders 30, Talos 8).
- **Record:** PR #133.
- **Lodestar:** a list built from `image:` alone is partial: operators pass images in args, env and ConfigMaps, so read those generically (any flag, env or key with `image` in its name that holds a reference), and compare the list with the running cluster once. A floor catches a collapsed list, never a partial one.
- **Lodestar:** grype has no temp-dir setting: its layers follow `TMPDIR`, so a machine with a RAM `/tmp` must point it at disk or the scan fills memory.

### The first minutes after `make start` said the wrong things
- **Before:** the owner tried `make ui-open` right after `make start` (2026-12-16) and three tools misled:
  - `make status` said "is the cluster up? make cluster-up" while the API server was still starting;
  - it called every Argo CD Application Healthy while Prometheus, Loki and Tempo were Pending, their Longhorn volumes attaching (up about 8 minutes after the start);
  - `make ui-open` gave up on a Pending Pod after 3 restarts in 60 s.
- **Fix:** each one now tells the state it is in.
  - `make status` says the API server is not answering yet (no age: the VM start time is in neither `virsh list` nor an OpenStack call it already makes) and adds a Pods check. A Pod not Running and Ready (or Succeeded) is `⚠` while the newest node's Ready transition is under 15 minutes old, `✗` after. The age is that transition, not `creationTimestamp`, which a stop and start keeps.
  - `make ui-open` prints `⏳`, waits up to 10 minutes with `kubectl wait`, then forwards; that wait is not a restart.
  - `make start` waits up to 15 minutes for the nodes and every Pod, then prints `✓`, or `⚠` naming the late Pods with exit 0.
  - `gitops-scan.sh` gained five cluster-scoped kinds, and its two silent paths now speak: a `✗` hint naming `cluster_kinds`, and a `✗` when `jq` fails in the stale-exception check. `addons-scan` prints `images.txt` repo-relative. `tests/tools.bats` has its `bats_require_minimum_version`.
- **Review round 1:** `kubectl wait` skips Failed and Succeeded pods (`--field-selector`), a wait followed by the same forward failure counts as a restart (so the wait-forward cycle ends), and Failed pods (a CronJob's kept failed attempts) are a `⚠` of their own, never a `✗` and never waited for.
- **After:** `tests/post.bats`, `ui.bats`, `stop-start.bats` and `check-gitops-scan.bats` cover the API not answering, Pods Pending under and over 15 minutes, the UI wait, its timeout, and the start's wait, timeout and ⚠ with exit 0, all with stubs and no real sleep. Not tried against a real start (the owner's next one).
- **Record:** PR #135.
- **Lodestar:** a status check that reads "Healthy" from a controller can pass while the workloads it manages are not running; read the Pods too, and say "still starting" with the age rather than failing or passing. A wait on a not-yet-ready dependency is a bounded `wait`, not a counted retry.

### A tools download failed on a reset connection that curl does not retry
- **Before:** `--retry 3 --retry-connrefused` (PR #130) covers timeouts, refused connections and HTTP 408, 429 and 5xx, but a connection reset during TLS or the transfer makes curl exit 35 or 56 at once. PR #136's OpenTofu job failed that way and passed on a rerun. `--retry-all-errors` would also retry a real 404, which PR #130 ruled out.
- **Fix:** `scripts/check/tools.sh` runs the download in a loop of at most 3 attempts, 5 s apart, that repeats only on curl exit 35, 52 or 56 (`⚠ download of <tool> reset (curl exit N), attempt K of 3`). Any other exit fails at once; the third failure says `after 3 attempts`. The curl arguments are unchanged. A partial file from a failed try is overwritten by the next try and removed with the temp directory; the sha256 check only sees a file from a try that exited 0.
- **After:** `tests/tools.bats` covers exit 35 then 0, 52 then 0, 56 three times, 22 once (one call) and the same arguments on every try, with the curl stub's opt-in `STUB_CURL_EXITS` and the `nosleep` stub. No live call.
- **Record:** PR #139.
- **Lodestar:** a client's built-in retry list is not "transient errors": check which exits it skips (a reset) and which it must not retry (a 404), and bound the extra loop.

### A stop test gave the stub less than a second, and main turned red after a change of text only
- **Expected:** #193 changed only `AGENTS.md`; CI on main is as green as on the pull request.
- **Happened** (2026-12-31): `stop: graceful shutdown, workers before the control plane` failed on main. `stop.sh` had forced `orrery-cp1` off.
- **Why:** the test's limit was 1 s. bash's `SECONDS` counts whole seconds, so the limit is anything from almost none to one second, and the stub's shutdown runs in the background. On a busy runner it came too late.
- **Fix:** 30 s in that test, as `tests/stop-start.bats` has; it ends as soon as the nodes are off. A stub shutdown made 1.5 s late fails the old test and passes the new one. PR #194.
- **Lesson:** a limit of one second belongs only in a test that wants it to run out.

## Secrets

### A replica of OpenBao made a second store of its own
- **Expected:** three replicas with `retry_join` and one `initialize` block form one cluster, as in the trial.
- **Happened**, on a throwaway kind cluster (OpenBao 2.7.4): `openbao-2`'s join did not finish within about ten seconds, so it initialized itself. All Pods were Ready and unsealed, with two cluster IDs.
- **Why:** self-initialization and the join race on every replica with an empty volume.
- **Fix:** only `openbao-0` reads the block, and only while no other replica holds a store (`gitops/values/openbao.yaml`, the init container `first-start`).
- **Lesson:** "three Pods Ready" is not "one cluster": compare the cluster IDs and count the voters. `scripts/openbao-trial.sh` still gives the block to every replica.
- **Record:** the pull request that installs OpenBao ([openbao.md](../docs/operations/openbao.md)).
- **Review found more:** a peer that does not answer counted as "no store", so a lost volume of `openbao-0` with silent peers still made an empty one. Now only two explicit "not initialized" answers do. Silence is never "no".

### OpenBao behaves differently from what its status says
- **Expected:** ready Pods can be logged in to, an allow-list takes a plain list, a restore keeps the new cluster's logins, and a blocked audit log shows in the health probes.
- **Happened**, on a throwaway kind cluster (OpenBao 2.7.4, chart 0.30.9):
  - "Ready" does not mean "has a leader": after a restart the Pods are ready before a leader is chosen, and a login then fails with 500.
  - The limit on account names in a policy is a list in a list, `"bound_service_account_names" = [["external-secrets"]]` with `"*" = []`. The plain list refuses the good role too.
  - A snapshot replaces the logins too: after a restore the Kubernetes login is the old store's, so a role bound to a namespace needs that same namespace.
  - A blocked audit log does not fail the health probes: a full file answers 500 and a blocked standard output hangs requests, while `bao status` says unsealed.
- **Lesson:** wait for the active node, not for Pod readiness. Give every refusal test a passing case beside it. Test a restore in a new cluster under the same namespace name. Alert on a request of its own, not on the health probes.
- **Record:** `make openbao-trial` ([operate.md](../docs/operations/operate.md#try-openbao-on-a-throwaway-cluster)).
- **Lodestar:** open, for the OpenBao plan: its scripts, restore test and alerts take these four over.

### bao-config can give itself everything
- **Expected:** `allowed_parameters` on `auth/kubernetes/role/app-*` could keep the config job's roles to `app-` policies, so a taken-over job gets no more than app secrets.
- **Happened**, on a throwaway kind cluster (OpenBao 2.7.4), logged in as `bao-config`:
  - Refused: a role for `default`, for `external-secrets` and `default`, for `*`; another or an empty audience; `token_ttl` or `token_max_ttl` over 600; `token_period`, `token_num_uses`, a namespace selector and every other field not listed; its own policy and role, `bao-admin`'s, and reads under `apps/` and `platform/`.
  - **Allowed:** a role `app-evil` with `token_policies = ["bao-admin"]`, and a policy `app-evil` with `path "*"`, then a role naming it, for the namespace `openbao`.
  - `required_parameters` also refuses **reading** a role, so the job's second run failed on its first real run. Without it a role that leaves out the audience or the lifetimes is accepted.
  - A glob does not work inside a list: `"token_policies" = [["app-*"]]` and `["app-*"]` refused the good role too. Only exact lists match, and the job's own policy is made once, before any service is known.
  - A time limit must be written in seconds (`[600]`): `["10m"]` refused the good role.
- **Why:** OpenBao compares the converted value of a list as a whole; and whoever writes policies can write one for himself in any case.
- **Fix:** no limit in the policy closes it. The limits that work stay (they stop mistakes); the runbook and the comments say that `bao-config` is as powerful as the administrator: guard who may create Pods in `openbao`.
- **OpenBao namespaces do bound it** (tried on kind, nothing changed in the layout): in a child namespace with its own Kubernetes login, `apps/` and `bao-config`, that `bao-config` wrote a `path "*"` policy and a role naming it and `bao-admin`. The token held both and could work inside the child, but got 403 on root's `platform/data/x`, `sys/policies/acl/bao-admin` (read and write), `sys/mounts`, `auth/kubernetes/role/bao-admin` and on a new namespace; `bao-admin` in it is the child's, not root's. Using it would move the app secrets into the child: a design decision, not taken here.
- **Lesson:** test a limit with the attack it is meant to stop, not only with a bad value of the field it names. Run every operation the job does, reads too, under its own policy.
- **Record:** the pull request that adds the config job ([openbao.md](../docs/operations/openbao.md#what-bao-config-can-do)).

### A failed comparison would have blocked its own repair
- **Expected:** the weekly comparison fails on a difference, and a sync of `openbao` runs the job that repairs it.
- **Happened**, on a throwaway kind cluster with the pinned Argo CD: the CronJob was Degraded after the failed run, the sync ended `Failed` (`one or more synchronization tasks completed unsuccessfully`), its PostSync job did not run, and the hand-changed policy stayed.
- **Why:** Argo CD calls a CronJob whose last run did not succeed Degraded, and a Degraded resource fails the sync before PostSync.
- **Fix:** `resource.customizations.health.batch_CronJob` in `gitops/values/argocd.yaml` says Healthy, for every CronJob of the cluster; `KubeJobFailed` is the signal.
- **Lesson:** a job that reports by failing must not be a health input of what repairs it. Run the failure path with the real GitOps controller, not with `kubectl apply`.
- **Record:** the pull request that adds the config job ([openbao.md](../docs/operations/openbao.md#the-weekly-comparison)).

### Writing a secret and breaking the glass: what the ways in did
- **Expected:** `read -s` hides a typed value; a root token is made from the recovery key with `bao operator generate-root` while the Kubernetes login is broken; `bash -x` can be turned off inside a script.
- **Happened:**
  - The tty echoed a value typed between the prompt and the moment `read -s` switched the echo off (a test on a pseudo-terminal that types when the prompt shows). The script now switches it off before the prompt.
  - OpenBao 2.7.4 answers `sys/generate-root/attempt` with 405 by default, and its `generate-root-token` form needs a login: with a broken login there is no way in until the listener has `disable_unauthed_generate_root_endpoints = false`.
  - `set +x` leaves an exported `SHELLOPTS` in place, and every shell among the tools traced again.
  - A second `sys/rotate/recovery/init` does not replace the key: it asks for the old one. With `require_verification` the first key counts only after it is sent back, so it is encrypted and read back first.
  - A review found: a root token exists from the answer to the recovery key on, before it is decoded, and a signal or a failed decode lost it; a second signal cut the revocation off; jq 1.8.1, reading raw text, breaks a character that lies across byte 4096.
- **Why:** each is the tool's default.
- **Fix:** the requests that make a token and the whole close ignore INT, TERM and HUP; the exit path decodes the token itself; jq gets base64 only; `stty -echo`, `export -n SHELLOPTS BASHOPTS`; the listener stays closed and the runbook opens it for the emergency (tried on kind: closed, opened, a root token, revoked and refused, closed again).
- **Lesson:** run the emergency way on a real server before writing it down.
- **Record:** the pull request that adds `scripts/openbao.sh` ([openbao.md](../docs/operations/openbao.md#break-glass)).

### OpenBao's metrics, audit log and alerts: what the server did
- **Expected:** one set of metrics per replica; a blocked audit device shows as a failure.
- **Happened**, on a throwaway kind cluster with OpenBao 2.7.4:
  - A replica that lost the leadership keeps exporting its last autopilot and peer gauges, so the rules read only the active one.
  - A full audit disk fails requests and counts `vault_audit_log_request_failure`; a blocked one hangs them and counts nothing.
  - No health probe or metrics scrape is audited: an idle store writes no audit line at all.
  - A sealed replica still serves its metrics.
  - `vault_core_unsealed` has two series, with and without the label `cluster`, and either one can be stale: on a new store `openbao-0` kept the one without at `0` (the first rule, `min`, fired for a healthy replica); after a seal by hand the one without stays `1`. The rule takes the named series where there is one.
  - A new replica logs `failed to unseal core ... is the server initialized?` while it waits for the store: excluded from `OpenBaoUnsealFailed`.
  - The first start of a new store sets itself up with a root token, so `OpenBaoRootTokenUsed` fires once then; documented, not filtered out.
  - A changed `audit` block on an existing store leaves it with no leader (`modifications to audit devices are not allowed`).
- **Why:** gauges are kept for `prometheus_retention_time`; a hanging write never returns.
- **Fix:** a CronJob makes one audited request every 5 minutes (`openbao-audit-probe`); its failure is the alert for a blocked log, and its lines are the sign that the audit log arrives.
- **Lesson:** an alert that waits for a log line needs something that makes the line.
- **Record:** the pull request that adds the alerts ([openbao.md](../docs/operations/openbao.md#alerts)).

### After a snapshot restore, one replica can't come back alone
- **Expected:** after `sys/storage/raft/snapshot` the cluster is as before, with the old data.
- **Happened**, on a throwaway kind cluster (OpenBao 2.7.4, three replicas): all was well until the replica that had taken the snapshot restarted. It stayed a standby without a leader, its Pod Ready, and the leader logged `tls: unrecognized name` for it. Three times of three; not without a restore, and not for a restarted standby.
- **Why:** not proven. It fits Raft TLS keys that the running replica holds in memory and the restored storage does not.
- **Fix:** `openbao-restore.sh` restarts all three together after a restore, once each has applied what the others have.
- **Lesson:** a restore is tried only when every replica has also restarted after it.
- **Record:** the pull request that adds the snapshots ([records/0015](0015-openbao-restore.md)).

### A check that cannot read its answer must not pass
- **Expected:** the restore script refused a store with values, proved the restore and found root tokens.
- **Happened**, in review and with the stand-in server: a 204 was taken for "restored"; a failed or unreadable list counted as "no values" and "no root token"; `--replace` took a name that every Talos cluster shares; a file read second kept the first file's values where it had none.
- **Why:** each check treated no answer like the good answer.
- **Fix:** the restore waits for a 403 for the token used before it; every list and status must be readable; `--replace` needs `name/build id`; the loader starts empty.
- **Lesson:** for every check, ask what it does with a 500, no answer and a cut-off body.
- **Record:** the pull request that adds the snapshots ([records/0015](0015-openbao-restore.md)).

### A green `gitops-up` says nothing about a change that is not merged
- **Expected:** after `make gitops-up` the snapshots' CronJob exists.
- **Happened**, on the lab on 2026-12-24: every Application was Synced and Healthy, and there was no CronJob. The pull request was still open.
- **Why:** the check compares the cluster with `main`, and `main` did not have the change yet.
- **Fix:** the steps that turned the snapshots on checked `git log -1` after the pull, and named what must exist afterwards (removed 2026-12-31, once the snapshots were on).
- **Lesson:** end a deploy with a look for the new thing itself, not only for green.
- **Record:** the first snapshot setup on the lab, 2026-12-24.

### Two mixed-up keys looked like a slow job
- **Expected:** the first snapshot reaches the bucket in a minute or two.
- **Happened**, on the lab on 2026-12-24: `kubectl wait` was silent for 10 minutes while seven tries failed with `HTTP 403 AccessDenied`. The upload file held the read-only key; the restore file held an ID and a secret that did not match (`SignatureDoesNotMatch`).
- **Why:** both tokens were created before the files were filled, and nothing tried a key before the deploy.
- **Fix:** the runbook fills and tests one file at a time, with a read and a write straight to R2, and waits 2 minutes instead of 10 ([openbao.md](../docs/operations/openbao.md#test-the-two-keys)).
- **Lesson:** try a credential by itself, with the one thing it must do and the one it must not, before a job depends on it.
- **Record:** the first snapshot setup on the lab, 2026-12-24.

### The External Secrets chart gives its operator more than copying values needs
- **Expected:** an operator that copies values needs rights on the Secrets it writes.
- **Happened:** with the chart's defaults the controller may make a token for every ServiceAccount, and a second Deployment, the certificate controller, reads every Secret of the cluster.
- **Why:** a store may name any ServiceAccount, and the chart makes its webhook's certificate itself.
- **Fix:** `rbac.serviceAccountTokenCreate: false` with a Role per reader namespace, and `webhook.certManager.enabled: true`. What stays: the controller creates and reads every Secret, so it can still make a token Secret for any ServiceAccount and read the unseal key. Its Pod is as good as cluster admin.
- **Proven on kind** (2026-12-24): each reader got only its own path, the webhook refused a store borrowing another account. **On the lab** (2026-12-25): the operator reads OpenBao through the CiliumNetworkPolicies, and Argo CD syncs it. **Not proven:** that those policies refuse what they should.
- **Lesson:** read the rendered ClusterRoles of a new chart, and ask what each right leads to, not only what it names.
- **Record:** the pull request that added External Secrets, 2026-12-24 ([addons-external-secrets.md](addons-external-secrets.md)).


### A label and a finalizer come with every ExternalSecret, whatever its policies
- **Expected:** with `creationPolicy: Orphan` and `deletionPolicy: Retain` an ExternalSecret that cannot read its value leaves the Secret alone, and deleting it needs nothing.
- **Happened**, on kind on 2026-12-25 with External Secrets 2.15.0: the data stayed, but every existing Secret got the label `reconcile.external-secrets.io/managed` at the first failed read. Every ExternalSecret had the finalizer `externalsecrets.external-secrets.io/externalsecret-cleanup`. With the operator gone, `kubectl delete` answered `failed calling webhook "validate.externalsecret.external-secrets.io"`: the webhook checks deletes too, and fails closed.
- **Why:** the operator marks the Secrets it watches, and it adds its finalizer whatever the deletion policy.
- **Fix:** `gitops.sh down` deletes ExternalSecrets and stores while the operator runs, and else removes the webhook configurations, then the finalizers. The Secrets stayed equal through every way of undoing.
- **Lesson:** try the teardown with the operator already dead, not only the install.
- **Record:** [addons-external-secrets.md](addons-external-secrets.md).
- **Lodestar:** open: the platform's External Secrets needs the same order in its teardown (new OPEN item).

### A store made before the config job had no login for it
- **Symptom:** `the login as bao-config failed` (the CronJob: `bao-config-check`), or `openbao-config` cannot set up the snapshots.
- **Cause:** `gitops/openbao/initialize.yaml` runs once, on an empty store, so an older store had neither the policies and roles `bao-config` and `bao-config-check` nor, later, the lines for `bao-snapshot`.
- **Fix:** they were written by hand once, as the administrator; a new store gets them at its first start. Both steps left the runbook on 2026-12-31.
- **Record:** the pull requests that add the config job and the snapshots.
- **Lodestar:** applies: what a first start sets up does not reach an existing store.

### A Secret's user before its store would have blocked an empty cluster
- **Expected:** moving values into OpenBao only needs OpenBao to start before the add-ons that read them.
- **Happened**, reading the manifests on 2026-12-25 (the change to a running cluster was then tried on kind, a fresh install was not): OpenBao needs the lab CA (gateway), a PodMonitor CRD (monitoring) and the class `longhorn-single` (then in `app-db`), all of the same or a later wave than it must now come before; cert-manager, Kyverno and CloudNativePG need the monitoring CRDs, so monitoring cannot move later either.
- **Why:** sync waves wait for `Healthy`, so a cycle through them never ends.
- **Fix:** OpenBao and the gateway join wave 0 with monitoring and wait by retry, the StorageClass moves into `gitops/openbao`, and Argo CD calls a store and an ExternalSecret `Healthy`.
- **Lesson:** before moving a wave, list what the moved Application needs and what needs what it leaves behind.
- **A running lab got it in two merges, in this order** (2026-12-25, PR #152): first Argo CD's health setting for stores and ExternalSecrets, then the stores and ExternalSecrets, then `make gitops-up`; nothing was typed into OpenBao. Until that run the Secrets kept their values, and after 15 minutes `ExternalSecretNotReady` (5) and `SecretStoreNotReady` (3) fired.
- **Record:** [addons-external-secrets.md](addons-external-secrets.md).
- **Lodestar:** n/a: the platform's OpenBao does not start in the same sync as its monitoring yet.

### The health setting and the objects that need it must not arrive together
- **Expected:** one commit can hold both the Argo CD health setting for stores and the first stores.
- **Happened**, on kind with Argo CD 3.6.3 on 2026-12-25: with `monitoring` synced before the setting was there, its store that was not ready made it `Degraded`, and three attempts of root's sync failed (`one or more synchronization tasks completed unsuccessfully`). The fourth passed, about 105 s later, after the setting had arrived.
- **Why:** each Application follows the branch by itself. Argo CD retries an automated sync 5 times and then leaves that commit alone, so the margin was two attempts.
- **Fix:** two merges: the setting first. With it in place root's sync of the second ended at once and every Application stayed `Healthy`.
- **Lesson:** merge what changes how Argo CD judges an object before the object. `gitops/root.yaml` itself only reaches a cluster through `make gitops-up`.
- **Record:** [addons-external-secrets.md](addons-external-secrets.md).
- **Lodestar:** n/a: the platform has no health override yet.

### A StorageClass that moves between two Applications can be gone for a moment
- **Expected:** moving a manifest from one Application's folder to another is a change of owner.
- **Happened**, on kind on 2026-12-25: when `app-db` synced first it pruned `longhorn-single`, and `openbao` made it again, 3 to 15 s later. The app's reader account was deleted in that order too (for 43 s), and on every revert. When `openbao` synced first nothing was deleted.
- **Why:** `prune: true`, and the Applications follow the branch on their own; the sync waves do not order them after the first install.
- **Fix:** none: bound volumes do not use the class any more, and nothing asks for a new one in those seconds.
- **Lesson:** look for moved manifests in a change, and ask what happens between the prune and the create.
- **Record:** [addons-external-secrets.md](addons-external-secrets.md).
- **Lodestar:** n/a: the platform moves no object between Applications today.

### A changed database password stays in the Secret until CloudNativePG is told
- **Expected:** the operator that made the database from a Secret follows that Secret.
- **Happened**, on kind on 2026-12-25 with CloudNativePG: after `app-db-credentials` got a new password, a login with it was refused for more than 2 minutes. With the label `cnpg.io/reload=true` on the Secret it was accepted within 45 s, and the label stayed through the next refresh by External Secrets.
- **Why:** the operator watches only Secrets that carry that label (and the ones it made).
- **Fix:** the runbook's rebuild and password steps set the label ([openbao.md](../docs/operations/openbao.md#a-rebuild)).
- **Lesson:** after moving a password into a store, change it once and log in with it.
- **Record:** [addons-external-secrets.md](addons-external-secrets.md).
- **Lodestar:** open: check how the platform's database takes a rotated password (new OPEN item).

### A PKI role's longest lifetime does not bound a request that names its own end
- **Expected:** `max_ttl` of 90 days on an OpenBao PKI role means no certificate lives longer.
- **Happened**, on kind with OpenBao 2.7.4 on 2026-12-25: a `sign` request with `not_after` 200 days ahead was signed for 200 days. A `ttl` of 91 days was cut to 90 with a warning, not refused. The engine's own limit (32 days by default) had cut every certificate to 32 days until the mount was tuned.
- **Why:** the role's `not_after_bound` is `permit` by default.
- **Fix:** `not_after_bound` and `not_before_bound` `forbid` on the role, `max_lease_ttl` 90 days on the mount (`scripts/openbao-ca.sh`).
- **Lesson:** test a limit with the request that goes round it, not only with the one it names.
- **Record:** [0016-openbao-ca.md](0016-openbao-ca.md).
- **Lodestar:** open: set the same two bounds on any PKI role of the platform.

### An OpenBao PKI role that allows a domain also signs mailboxes of it
- **Expected:** a server role for `orrery.test` (no e-mail protection) signs DNS names only.
- **Happened**, on kind with OpenBao 2.7.4 on 2026-12-25: a request with the e-mail name `x@orrery.test` or `x@a.orrery.test` was signed, whatever `cn_validations` said.
- **Why:** the role checks the domain part of an e-mail name against `allowed_domains`, and has no setting that refuses the kind.
- **Fix:** both CA certificates permit one mailbox host that does not exist, so a verifier rejects every real one; `cn_validations` `hostname` closes it in the common name (`scripts/openbao-ca.sh`).
- **Lesson:** a role limits what is asked by name; a name constraint limits what is believed.
- **Record:** [0016-openbao-ca.md](0016-openbao-ca.md).
- **Lodestar:** open: constrain the mailbox names of any private CA of the platform.

### A value registered for masking is written to the run log's folder
- **Expected:** `redaction::add` keeps a secret in memory and hides it.
- **Happened**, in the security review on 2026-12-25: under a run log it also appends the value to the registrations file (`ORRERY_LOG_REGS`), so the CA's root key and OpenBao's unseal key lay in a plain file until the run ended.
- **Why:** the log's logger is another process and reads what to mask from that file.
- **Fix:** neither key is registered: nothing prints them (`scripts/openbao-ca.sh`, `scripts/openbao-key.sh`).
- **Lesson:** register what may be printed, not every secret.
- **Record:** [0016-openbao-ca.md](0016-openbao-ca.md).
- **Lodestar:** n/a: the platform's scripts have no such log.

### OpenSSL 3.0 exits 0 when a request's signature does not verify
- **Expected:** `openssl req -verify` exits non-zero for a certificate request with a bad signature.
- **Happened**, on 2026-12-25: OpenSSL 3.0 (Ubuntu 24.04, GitHub's runner) exits 0 and only prints "Certificate request self-signature verify failure". OpenSSL 3.5 exits non-zero. Signing (`openssl x509 -req`) refuses the request on both.
- **Why:** 3.0 does not put the result of the verification into the exit code.
- **Fix:** the script reads the words "verify OK", not the exit code (`scripts/openbao-ca.sh`).
- **Lesson:** check what a tool says on the runner's version before trusting its exit code.
- **Record:** [0016-openbao-ca.md](0016-openbao-ca.md).
- **Lodestar:** n/a: the platform's scripts verify no certificate requests.

### A restore ended by a signal had left one private directory, once
- **Expected:** when a restore is ended by a signal, the private directories of its three nested scripts are gone as soon as the command returns.
- **Happened**, on 2026-12-25: once on GitHub, after a HUP, the directory of the middle one (`openbao.sh`) was still there, with its port-forward log and the public CA. Those of the other two, with the snapshot and the answer that held a token, were gone.
- **Why:** not known. Either the outer script returned while the middle one was still cleaning up, or the middle one died before its cleanup. The second would also skip revoking the administrator's token, which then ends within the hour. More than 370 runs of the same signal, under load, did not show it again.
- **Fix:** none yet in the scripts. The test looks for the snapshot and the answer at once and gives the rest 5 seconds: a late cleanup passes, a missing one fails and prints the run's output.
- **Lesson:** a test of a cleanup must tell "late" from "never", and must print what it needs to be explained.
- **Record:** [0015-openbao-restore.md](0015-openbao-restore.md).
- **Lodestar:** applies: a test of a cleanup after a signal waits for the condition with a limit.

### A step for a new terminal did not name the cluster
- **Expected:** the first check of the certificate authority's steps lists the applications.
- **Happened**, on 2026-12-25: kubectl answered `The connection to the server localhost:8080 was refused`, which reads as if the lab were down. It was up.
- **Why:** the terminal had no `KUBECONFIG`, and orrery never writes `~/.kube/config`. Five sections of the OpenBao page left the line out as well.
- **Fix:** those sections name the kubeconfig in their first block, and the troubleshooting page has an entry for the message.
- **Lesson:** a runbook section starts in a new terminal: its first block names the cluster.
- **Record:** [0016-openbao-ca.md](0016-openbao-ca.md).
- **Lodestar:** applies: every guide's first `kubectl` block names its kubeconfig.

### OpenBao waited for a certificate that its own sync had failed to make
- **Expected:** on an empty cluster Argo CD applies OpenBao's Certificate and StatefulSet together, and retries what fails.
- **Happened:** cert-manager's webhook was not up yet, so the Certificate `openbao-tls` failed. The sync did not end and retry: it waited for the StatefulSet, whose Pods waited for that Certificate's Secret. `gitops-up` stood at "waiting for an active OpenBao". Two applications of the same form, `external-secrets` and `monitoring`, came through by themselves, when their Deployments passed the 10 minutes in which they must make progress; this costs an empty cluster about 10 minutes.
- **Fix:** the Certificate has sync wave -1, so it fails, and is retried, before the StatefulSet exists. The other two are as they were.
- **Lesson:** Argo CD retries a sync only when it has ended, and a wave ends only when everything in it is healthy. What a workload needs to start goes in a wave before it.
- **Record:** [0016-openbao-ca.md](0016-openbao-ca.md).
- **Lodestar:** applies: any GitOps application that holds a workload and the custom resource it waits for.

### A lint that needs the network turned main red after a good merge
- **Expected:** what is green on a pull request is green on main, for the same files.
- **Happened**, on 2026-12-25: `gitops-lint` failed on main with `failed downloading schema` for some 30 resources, `Invalid: 0`. The same tree had passed on the pull request and on the laptop.
- **Why:** kubeconform fetches each schema once and counts a failed download as an error. Every other download in the scripts is tried 3 times.
- **Fix:** the check runs kubeconform again, 3 times in all, only when a download failed; a wrong resource still fails at once.
- **Lesson:** a check that needs the network tells "could not look" from "found a fault", and tries the first again.
- **Record:** [troubleshooting](../docs/operations/troubleshooting.md).
- **Lodestar:** applies: the template's and the shared CI's kubeconform step. **Open:** see whether they retry.

### The operator dropped an empty setting from Alertmanager's configuration
- **Expected:** what the chart's values say is what Alertmanager loads, so `parse_mode: ""` turns Telegram's HTML mode off.
- **Happened**, on a kind cluster: the Prometheus operator reads the configuration into its own types and writes it again; an empty `parse_mode` was gone, and Alertmanager took its default, `HTML`.
- **Fix:** the setting is not written; the message is made in the default mode, which escapes what it holds.
- **Lesson:** read the generated Secret, not the values, when an operator sits between them.
- **Record:** [alerts](../docs/operations/alerts.md), PR #188.
- **Lodestar:** applies: any Alertmanager run by the operator.

### Too many alerts at once made a message without a single name
- **Expected:** a message that is too long for Telegram arrives cut.
- **Happened**, in a test with Alertmanager 0.35.1 and 60 warnings at once: the whole text was replaced by a notice that it needs a template that makes less. All warnings are one group and are sent once a day, so nobody would have known which alerts fired.
- **Why:** in the mode `HTML`, the default, Alertmanager does not cut a text, because it could cut inside a tag.
- **Fix:** the template names 12 firing and 6 ended alerts and then says how many there are. A test renders 60 of each and counts the characters.
- **Lesson:** try a message with many alerts, not only with one.
- **Record:** [alerts](../docs/operations/alerts.md), PR #192.
- **Lodestar:** applies: any Alertmanager that sends to Telegram; the template's guide has the same limit.

### Two alerts of the first evening were about the way in, and one counted wrongly
- **Expected:** a message on Telegram means that something needs a look.
- **Happened**, on 2026-12-30, in the first minutes with the bot: `KubeMemoryOvercommit` fired, while `make capacity-check` says that everything fits with any node down; `AlertmanagerClusterFailedToSendAlerts` fired for the messages that failed before the token was there; and one message was lost because its text arrived half a minute before the address of the runbooks.
- **Why:** the chart's alert compares the requests of all Pods with the room of two nodes, and so also counts the lost node's own DaemonSet and static Pods. The two parts of a message come from two Applications.
- **Fix:** `MemoryDoesNotFitWithOneNodeDown` counts as the check does, and the chart's alert is off. The other two ended by themselves and are in the troubleshooting page.
- **Lesson:** before alerts go to a person, read each one that already fires, and compare it with the rule you live by.
- **Record:** [troubleshooting](../docs/operations/troubleshooting.md#the-memory-requests-do-not-fit-with-one-node-down).
- **Lodestar:** applies: any three-node cluster with the kube-prometheus-stack.

### A protected label has to fit what owns the object
- **Expected:** one label on everything that holds data stops an accidental deletion.
- **Happened**, on 2026-12-30, when the deletion guard came in: a claim template of a StatefulSet can't be changed, CloudNativePG
  gives a claim a label only together with the Pods, and most charts label CRDs only together with the Pods. And the guard refuses
  the repository's own teardown.
- **Fix:** OpenBao's claims are labelled by `make gitops-up`; the database's Cluster is labelled and its claims stay unprotected; `make gitops-down` removes the
  guard's bindings behind a break-glass question.
- **Lesson:** before a guard goes in, list who deletes each protected kind: people, controllers, hooks and teardowns.
- **Record:** [deletion guard](../docs/operations/deletion-guard.md).
- **Lodestar:** applied: the deploy repository's guard.

