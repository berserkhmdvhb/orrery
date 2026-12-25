# Records

A record is one exercise, written as course material for a learner who has never done it.

- Each record has the sections of [template.md](template.md): *Goal*, *Commands*, *Expected*, *What happened*,
  *Time taken*, *What to remember*.
- Every command can be copied and pasted into zsh, run from the repository root, in the order written.
- Say what each step does inside the cluster, not only what to type.
- No secret in any output: no key, certificate, token or passphrase. Node names, private `10.231.0.x`
  addresses, versions and statuses are fine.
- *Expected* comes from a real run. *What happened* and *Time taken* are filled in by the person who runs it.
- Never use `~/.talos/config` or `~/.kube/config`.

## The records

| Record | What it is |
|---|---|
| [0001-build-by-hand-then-from-code.md](0001-build-by-hand-then-from-code.md) | the Talos cluster with `talosctl`, then from code |
| [data-disk.md](data-disk.md) | a data disk per node |
| [addons-cilium.md](addons-cilium.md) | step 4: Cilium replaces Flannel and kube-proxy |
| [addons-longhorn.md](addons-longhorn.md) | step 4: Longhorn through Argo CD, its teardown and the bug found there |
| [addons-monitoring.md](addons-monitoring.md) | step 4: kube-prometheus-stack through Argo CD |
| [addons-logs-traces.md](addons-logs-traces.md) | step 4: the OpenTelemetry Collector, Loki and Tempo |
| [addons-cert-manager-gateway.md](addons-cert-manager-gateway.md) | step 5: cert-manager, the lab CA and the Gateway |
| [addons-external-secrets.md](addons-external-secrets.md) | the External Secrets operator and the readers of OpenBao for add-ons and the app |
| [addons-kyverno.md](addons-kyverno.md) | step 5: Kyverno admits only signed or allowlisted images in `app` |
| [addons-cnpg.md](addons-cnpg.md) | step 5: CloudNativePG and the template app's database |
| [app.md](app.md) | step 5: the template app through the Gateway, its log and its trace |
| [0002-three-control-planes.md](0002-three-control-planes.md) | step 6: three control planes behind a shared VIP, growing a running cluster, and the network that must not be replaced |
| [0003-upgrades.md](0003-upgrades.md) | step 6: rolling Talos and Kubernetes upgrades and reboots with the app serving |
| [0004-sizing.md](0004-sizing.md) | step 6: the nodes sized from the laptop's measured budget, and every request from measurement |
| [0005-etcd-recovery.md](0005-etcd-recovery.md) | step 6: encrypted etcd snapshots, and recovery from them after a deletion and after every system disk was lost |
| [0006-certificates.md](0006-certificates.md) | step 6: certificate dates, a CA rotation of the Talos and Kubernetes CAs with the app serving, and a lost talosconfig made again from an encrypted bundle |
| [0007-dead-nodes.md](0007-dead-nodes.md) | step 6: control-plane nodes lost without warning, six drills with the probe and a database writer, the mechanisms behind each delay, and the fixes |
| [0008-dns-policy.md](0008-dns-policy.md) | step 6: a default-deny egress policy that breaks DNS, diagnosed with Hubble and fixed with a rule to kube-dns |
| [0009-lost-storage-node.md](0009-lost-storage-node.md) | step 6: a storage node lost under writes, three drills, the recovery from empty disks, four findings, and why `app-db` stays asynchronous |
| [0010-point-in-time-restore.md](0010-point-in-time-restore.md) | step 6: database backups to Cloudflare R2 through the Barman Cloud plugin, and a restore to a chosen minute after the table was emptied |
| [0011-refused-images.md](0011-refused-images.md) | step 6: `make drill-check-images`, five dry runs that show which rule of the image policy refuses each image |
| [0012-node-pressure.md](0012-node-pressure.md) | step 6: a full disk and then memory pressure on one node, debugged the Talos way: the evictions, Talos's OOM controller, and what etcd, the API and the app saw |
| [0014-offsite-restore.md](0014-offsite-restore.md) | step 7: an encrypted etcd copy off site in R2 and fetched without the cluster, and a Velero backup and restore of a namespace's objects with the probe running |
| [0016-openbao-ca.md](0016-openbao-ca.md) | OpenBao as a certificate authority on kind: a root on this computer, an intermediate inside OpenBao, and what the role and the login refuse |
| [0015-openbao-restore.md](0015-openbao-restore.md) | OpenBao's snapshots off site and a tried restore on kind: the values compared by hash, a wrong key, a cut snapshot, and the replica that could not rejoin |
| [findings.md](findings.md) | the lab's most useful surprises, one short entry each, with what applies to Lodestar (a log, not an exercise) |
| [app-disruption.md](app-disruption.md) | step 5: a request probe, the app under a worker drain, the network policies, the memory |

The runbook that ties them together is [end-to-end.md](../docs/operations/end-to-end.md); `tests/docs.bats` checks that every record
has the sections above.
