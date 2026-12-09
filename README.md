# orrery

Runbooks for every operation: start with the whole path, [docs/operations/end-to-end.md](docs/operations/end-to-end.md) (an empty machine to a running platform and back); the index is [docs/operations/README.md](docs/operations/README.md).

A learning lab: a three-node Talos Linux cluster on libvirt, built with OpenTofu. It is a private
repository, never part of any platform release, CI run or deploy.

The repository holds two builds that mirror each other, so a learner can compare them step for step:
a by-hand runbook with `talosctl`, and a from-code build with two OpenTofu roots (`machines/` for
libvirt, `talos/` for the cluster). Both read one node map and the pins in `image/`.

## Safety rules

- libvirt is always `qemu:///system`. Every object orrery makes is named `orrery-...`; nothing else on
  the host is touched, including the distribution's `default` network.
- The cluster has its own NAT network (`orrery-net`, `10.231.0.0/16`), never bridged to a host interface.
- State, `talosconfig` and `kubeconfig` live outside the repository, in `~/.local/state/orrery/`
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
| `make check` | Runs every gate: gitleaks, actionlint, zizmor, shellcheck, bats, version pins, OpenTofu fmt, validate and test |
| `make image` | Makes the Talos Image Factory schematic and downloads the qcow2 into `~/.cache/orrery`, verified against `image/image.sha256` |
| `make machines-up` | Preflight, then `tofu apply` of the `machines/` root (network, pool, volumes, three VMs); asks you to confirm |
| `make machines-down` | `tofu destroy` of the `machines/` root; asks you to confirm |
| `make cluster-up` | `tofu apply` of the `talos/` root, then writes `talosconfig` and `kubeconfig` (mode 600) to `~/.local/state/orrery`; asks you to confirm |
| `make cluster-down` | `tofu destroy` of the `talos/` root, then removes those two files; asks you to confirm |
| `make up` / `make down` | `machines-up` then `cluster-up`, which waits until the API answers and all three nodes are Ready (`ORRERY_READY_TIMEOUT`, 300 s) / `cluster-down` then `machines-down` (`down` asks once; `ORRERY_YES=1` for an unattended run; tofu asks its own `yes`) |
| `make stop` | Shuts the node VMs down (workers first when a nodes file has any); after `ORRERY_STOP_TIMEOUT` seconds per group (default 120) it asks before a forced power-off (`ORRERY_YES=1` for an unattended run) |
| `make start` | Starts the node VMs that are not running; runs the preflight first only if one needs starting |
| `make status` | Lists the `orrery-` domains and any leftover network, pool or volume |
| `make addons-lock`, `make addons-verify` | Append the sha256 of new chart archives to `addons/charts.lock`; check every chart reference against it (network) |
| `make render-cilium`, `make render-check` | Re-render `talos/manifests/cilium.yaml`; fail when it is stale (network) |
| `make gitops-lint` | `kubeconform -strict` over the rendered charts and manifests, the collector configs and the StatefulSet retention (network) |
| `make gitops-keygen` | Writes the read-only Argo CD deploy key pair to `~/.config/orrery` (never overwrites) |
| `make gitops-up` | Creates the database credentials once, installs Argo CD and the root Application, then waits until every Application is Synced and Healthy (`GITOPS_TIMEOUT`, default 1200 s; a fresh cluster needs about 12 minutes) |
| `make gitops-status` | Lists the Argo CD Applications |
| `make gitops-down` | Asks you to confirm, then removes the Applications, Argo CD, their namespaces, CRDs and webhook configurations |
| `make ca-cert` | Writes the lab CA certificate to `~/.local/state/orrery/orrery-ca.crt`, for `curl --cacert` against `https://app.orrery.test` |
| `make probe DURATION=30` | Sends five requests a second through the Gateway and prints one line per second; exits 1 on any failure |
| `make writer DURATION=30` | Starts a Pod in `app` that inserts five rows a second into the database and prints one line per second and a result line; saves the acknowledged numbers under `~/.local/state/orrery/drills/`; exits 1 on any failed insert |
| `make writer-verify FILE=<.acks>` | Read-only: counts the acknowledged writes of a writer run that the table `writer_drill` lacks; exits 1 if any |
| `make secrets`, `actions`, `scripts`, `rules`, `tofu` | The individual gates |

CI runs the same through `make tools check`. Pins are in `tools/pins.tsv`; `image/talos-version` and
`image/kubernetes-version` are checked against the `talosctl` and `kubectl` pins. Kubernetes is v1.36.7:
the newest minor that both Talos v1.14 and Cilium 1.20 list as supported (see `docs/operations/setup.md`).

## What changed in step 5

The template app now runs on the lab: its chart (4.5.2) is the Application `app`, behind a Gateway at `https://app.orrery.test`, with its
database in CloudNativePG (`app-db`, two instances), cert-manager for the lab CA, and Kyverno allowing only signed or allowlisted images in
`app`. `make gitops-up` makes the database credentials once; `make probe` measures the app, and a worker drain proves it
([records/app-disruption.md](records/app-disruption.md)). `make gitops-up` installs 17 Applications; a rebuild from a fresh clone takes
about 590 s ([timings](docs/operations/end-to-end.md#timings)).
