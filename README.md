# orrery

Runbooks for every operation: start with the whole path, [docs/operations/end-to-end.md](docs/operations/end-to-end.md) (an empty machine to a running platform and back); the index is [docs/operations/README.md](docs/operations/README.md).

A learning lab: a three-node Talos Linux cluster on libvirt, built with OpenTofu. The repository is public. It is
not part of any platform release or deploy: its CI checks the files and reaches no cluster, VM or cloud. The lab runs the template
app behind a Gateway, with its database in CloudNativePG ([operate.md](docs/operations/operate.md#the-app)).

The repository holds two builds that mirror each other, so a learner can compare them step for step:
a by-hand runbook with `talosctl`, and a from-code build with two OpenTofu roots (`machines/` for
libvirt, `talos/` for the cluster). Both read one node map and the pins in `image/`.

## Safety rules

- libvirt is always `qemu:///system`. Every object orrery makes is named `orrery-...`; nothing else on
  the host is touched, including the distribution's `default` network.
- The cluster has its own NAT network (`orrery-net`, `10.231.0.0/16`), never bridged to a host interface.
- State, `talosconfig` and `kubeconfig` live outside the repository, in `~/.local/state/orrery/local/`
  (mode 700). State and plans are encrypted, and the passphrase never enters the repository.
- Always pass `--kubeconfig` and `--talosconfig`. Never use `~/.kube/config` or `~/.talos/config`.
- The VMs' VNC consoles listen on 127.0.0.1 only; open one with `virt-viewer --connect qemu:///system orrery-cp1`.
- No sudo, ever.
- `make up` and `make start` refuse when free memory is below 4 GiB plus the node memory (11 GiB per node; 37 GiB for all three, 15 GiB for one more on a running cluster; `ORRERY_MIN_FREE_GIB` overrides).

## One-time setup (owner)

libvirt must be installed and your user in the `libvirt` group. Then create the state passphrase once:

```
mkdir -p -m 700 ~/.config/orrery
(umask 077; openssl rand -base64 32 > ~/.config/orrery/state-passphrase)
```

Keep a copy somewhere safe: without it the encrypted state cannot be read.

## Targets

| Target | What it does |
|---|---|
| `make tools` | Installs the pinned tools into `.tools/bin`, verifying every sha256 |
| `make check` | Runs every gate: gitleaks, actionlint, zizmor, shellcheck, bats, version pins, the two page checks (needs Docker), OpenTofu fmt, validate and test |
| `make docs-check`, `make docs-style-check` | Check the links, commands and paths of the Markdown pages; check how they are written (needs Docker) |
| `make image-fetch` | Makes the Talos Image Factory schematic and downloads the qcow2 into `~/.cache/orrery`, verified against `image/image.sha256` |
| `make machines-up` | Preflight, then `tofu apply` of the `machines/` root (network, pool, volumes, three VMs); asks you to confirm |
| `make machines-down` | `tofu destroy` of the `machines/` root; asks you to confirm |
| `make cluster-up` | `tofu apply` of the `talos/` root, then writes `talosconfig` and `kubeconfig` (mode 600) to `~/.local/state/orrery/local`; asks you to confirm |
| `make cluster-down` | `tofu destroy` of the `talos/` root, then removes those two files; asks you to confirm |
| `make up` / `make down` | `machines-up` then `cluster-up`, which waits until the API answers and all three nodes are Ready (`ORRERY_READY_TIMEOUT_SECONDS`, 300 s) / `cluster-down` then `machines-down` (`down` asks once; `ORRERY_YES=1` for an unattended run; every apply and destroy runs from a saved plan after a line per change, and tofu never asks) |
| `make stop` | Shuts the node VMs down (workers first when a nodes file has any); after `ORRERY_STOP_TIMEOUT_SECONDS` seconds per group (default 120) it asks before a forced power-off (`ORRERY_YES=1` for an unattended run) |
| `make start` | Starts the node VMs that are not running; runs the preflight first only if one needs starting |
| `make status` | Lists the `orrery-` domains and any leftover network, pool or volume |
| `make addons-lock`, `make addons-verify` | Append the sha256 of new chart archives to `addons/charts.lock`; check every chart reference against it (network) |
| `make cilium-render`, `make cilium-check` | Re-render `talos/manifests/cilium.yaml`; fail when it is stale (network) |
| `make gitops-lint` | `kubeconform -strict` over the rendered charts and manifests, the collector configs and the StatefulSet retention (network) |
| `make gitops-keygen` | Writes the read-only Argo CD deploy key pair to `~/.config/orrery` (never overwrites) |
| `make openbao-keygen` | Makes OpenBao's unseal key in the cluster and an encrypted copy in `~/.config/orrery` (never overwrites); once, before the first `gitops-up` ([openbao.md](docs/operations/openbao.md)) |
| `make openbao-ca-keygen` | Makes the root CA of the Gateway's certificate on this computer, its key encrypted, in `~/.config/orrery` (never made twice); once, before the first `gitops-up` ([openbao.md](docs/operations/openbao.md#the-certificate-authority)) |
| `make gitops-up` | Creates the database credentials once, installs Argo CD and the root Application, then waits until every Application is Synced and Healthy (`ORRERY_GITOPS_TIMEOUT_SECONDS`, default 1200 s; a fresh cluster needs about 13 minutes) |
| `make gitops-status` | Lists the Argo CD Applications |
| `make gitops-down` | Asks you to confirm, then removes the Applications, Argo CD, their namespaces, CRDs and webhook configurations |
| `make ca-export` | Writes the CA certificates of the Gateway to `~/.local/state/orrery/local/orrery-ca.crt`, for `curl --cacert` against `https://app.orrery.test` |
| `make probe-run DURATION_SECONDS=30` | Sends five requests a second through the Gateway and prints one line per second; exits 1 on any failure |
| `make writer-run DURATION_SECONDS=30` | Starts a Pod in `app` that inserts five rows a second into the database and prints one line per second and a result line; saves the acknowledged numbers under `~/.local/state/orrery/local/drills/`; exits 1 on any failed insert |
| `make writer-check ACKS_FILE=<.acks>` | Read-only: counts the acknowledged writes of a writer run that the table `writer_drill` lacks; exits 1 if any |
| `make backup-keygen` | Writes the age key for the etcd snapshots and the secrets bundle to `~/.config/orrery` (never overwrites) |
| `make etcd-snapshot`, `make etcd-recover SNAPSHOT_FILE=<.db.age>` | Take an encrypted etcd snapshot; recover every control plane from one (break-glass: type `etcd-recover`, or `ORRERY_BREAK_GLASS=etcd-recover`) |
| `make etcd-offsite-backup` | Take a fresh encrypted etcd snapshot, upload it to the R2 bucket, keep the newest 7 (prints names and sizes only) |
| `make certs-check` | Read-only: the expiry of the Talos and Kubernetes CAs, the client certificates and the API server certificate |
| `make talos-secrets-export`, `make talos-secrets-import` | Write the encrypted Talos secrets bundle; import it into the state (break-glass: `talos-secrets-import`) |
| `make certs-rotate`, `make certs-restart`, `make talosconfig-regain` | Rotate the CAs (break-glass: `certs-rotate`); restart the API clients after it; make a lost talosconfig again from the bundle |
| `make drill-check-images` | Five server-side dry runs that show which rule of the image policy refuses each image |
| `make talos-upgrade TO_VERSION=<v>`, `make k8s-upgrade TO_VERSION=<v>`, `make nodes-reboot NODE=<name>` | Rolling Talos and Kubernetes upgrades, and a drained reboot of one node |
| `make capacity-check` | Read-only: whether the requests fit with any one node down, and cover the p95 of use |
| `make host-watch`, `make host-report WATCH_FILE=<file>` | Sample the host while a lab runs, then report its budget |
| `make secrets-check`, `actions-check`, `scripts-check`, `rules-check`, `tofu-check` | The individual gates |

CI runs the same through `make tools check`. Pins are in `tools/pins.tsv`; `image/talos-version` and
`image/kubernetes-version` are checked against the `talosctl` and `kubectl` pins. Kubernetes is v1.36.7:
the newest minor that both Talos v1.14 and Cilium 1.20 list as supported (see `docs/operations/setup.md`).

On GitHub the job `Baseline` checks secrets, workflows and new dependencies, as in every Lodestar repository. It
comes from [`pipelines`](https://github.com/lodestar-platform/pipelines) at a released version. `make secrets-check` and
`make actions-check` find the same faults before a push.

## Status

Step 6 (the exercises: three control planes, upgrades, sizing, etcd recovery, certificates, dead nodes, backups and restore, admission, node pressure) is done; step 7 (OVHcloud) is built, and its live checks are pending. A timed rebuild from a fresh clone, 2026-12-10, takes about 16 minutes to a platform that is Synced and Healthy ([timings](docs/operations/end-to-end.md#timings)). The records are in [records/](records/README.md).

## License

Apache License 2.0: see [LICENSE](LICENSE).
