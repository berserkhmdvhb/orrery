# The scripts: one library, one convention

Every script under `scripts/` sources `scripts/lib/common.sh` and behaves the same way. Read this page once; the
runbooks then show only what is specific to a step.

## Layout

| Directory | What | Runs in CI |
|---|---|---|
| `scripts/lib/` | `common.sh`, the library. Source it; run directly it only says so. | n/a |
| `scripts/check/` | The check scripts: `tools`, `versions`, `rules`, `render`, `actions`, `scripts`, `tofu`, `gitops-lint`. CI calls them only through the same `make` targets you run locally, so the two cannot drift. They never call `require_lab`. | yes |
| `scripts/` (lab) | `machines`, `cluster`, `down`, `stop`, `start`, `status`, `gitops`, `nodes`, `upgrade`, `capacity`, `etcd`, `certs`, `writer`. They need libvirt and the VMs (gitops and writer: the cluster). They call `require_lab`, which exits 2 under `CI` or `GITHUB_ACTIONS=true`, and when `qemu:///system` is not reachable. | never |
| `scripts/` (helpers) | `host` (read-only: reads /proc), `addons` (verify and render-check run in CI), `image`, `ovh-image`, `preflight`, `tofu`, `virt`. Called by the others. | partly |

`make` targets are one line each: `make help` lists them.

## What every script does

- **`-h` / `--help`** prints the description, usage, subcommands and options, the environment, examples and the exit codes, and exits 0.
  An unknown option or subcommand prints the usage to stderr and exits 2.
- **A banner, steps, a result line.** Presentation goes to stderr, so a script's stdout stays data (`image.sh` prints only the image path).
  The result line is `✓ 3 checks passed (0s)`, `✗ 1 of 3 checks failed (0s)`, or `✓ <what was done> (12s)`. A script that dies
  still ends with `✗ <name> failed (exit N, Ns)`. Silence is never success: a check prints one `✓` or `✗` line for each thing it compared.
- **`-q`** keeps only the failures and the result line.
- **Commands that change something are printed first**, with `▶`, quoted so you can paste them:
  `▶ kubectl --kubeconfig /home/you/.local/state/orrery/kubeconfig delete namespace monitoring --ignore-not-found --timeout=600s`.
  Secrets never travel in argv (they go by stdin or the environment), so every printed line is safe to share.
- **Strict mode** (`set -Eeuo pipefail`) and an ERR trap that prints the file, the line and the failed command.
- **Colour** only on a terminal, never with `NO_COLOR` or `TERM=dumb`. Under `GITHUB_ACTIONS=true` a banner opens a `::group::`,
  the summary closes it, and errors are `::error::` lines.

## Environment and exit codes

| Variable | Effect |
|---|---|
| `DRY_RUN=1` | Print each command that would change something (the `▶` lines) and run none of them. **Reads still run** (kubectl get, `helm pull`, the preflight's checks are read-only): a dry run needs the cluster for `gitops`, and `gitops up` and `down` do not wait. `cluster.sh up` writes no file. |
| `ORRERY_YES=1` | Answers `confirm` for an unattended run. |
| `NO_COLOR=1` | No colour. |
| `ORRERY_ENV` | The environment: `laptop` (the default, with it unset) or `ovh`; any other value fails with a `✗` line and exit 2. It picks the state directory and the machines root (see below). |

### Environments

`orrery_state_dir` and `orrery_machines_root` (in `scripts/lib/common.sh`) hold what differs. Kubeconfig, talosconfig, the tofu state and saved plans live in the state directory. `scripts/tofu.sh` takes the roots `machines`, `talos` and `ovh` (the `ovh/` root is not there yet: it fails with a `✗` line naming the missing directory); `tofu.sh` also gives the talos root `TF_VAR_env`.

| `ORRERY_ENV` | State directory | Machines root |
|---|---|---|
| `laptop` (default) | `~/.local/state/orrery` | `machines/` |
| `ovh` | `~/.local/state/orrery/ovh` | `ovh/` |

```bash
make up                      # the laptop, as always
ORRERY_ENV=ovh scripts/machines.sh up        # the ovh root, state in ~/.local/state/orrery/ovh
ORRERY_ENV=ovh scripts/tofu.sh talos plan    # tofu state ~/.local/state/orrery/ovh/talos.tfstate
ORRERY_ENV=ovh scripts/cluster.sh up         # talosconfig and kubeconfig in ~/.local/state/orrery/ovh
```

Every script takes its state directory from `orrery_state_dir`, so all of them (nodes, upgrade, etcd, gitops, ca, ...) follow `ORRERY_ENV`; the address plan and the nodes file come from `orrery_hosts_file` and `orrery_nodes_file` (`network/hosts.json` and `nodes.json`; with `ovh`, `network/hosts-ovh.json` and `nodes-ovh.json`, which come with the ovh root). `tofu.sh` refuses a root of the other environment (`machines` needs `laptop`, `ovh` needs `ovh`, `talos` takes both), before it calls tofu.

| Exit | Meaning |
|---|---|
| 0 | success |
| 1 | the operation or a check failed; also, you typed something other than `yes` at a confirmation |
| 2 | misuse (unknown option or subcommand); a lab script refused (CI, no libvirt); `confirm` with no terminal and no `ORRERY_YES` |
| 127 | a required tool is missing (`make tools`) |

## Confirmations

`confirm` asks you to type `yes`. These ask, and nothing else does:

| Command | Asks about |
|---|---|
| `make down` | once, for the cluster state and the machines (`down.sh` then answers the two it calls) |
| `make machines-down`, `make cluster-down` | each on its own |
| `make gitops-down` | deleting every Application and the Longhorn volumes; it then removes every CRD of the add-ons and checks that none of their groups or `argoproj.io` is left, and that no add-on webhook configuration remains |
| `scripts/nodes.sh remove NODE` | taking the node out of the cluster (cordon, database, Longhorn, drain, etcd, delete); `ORRERY_YES=1` answers |
| `scripts/nodes.sh reboot NODE` (`make reboot NODE=`) | the planned reboot: drain, primary off the node, reboot, wait, uncordon; `ORRERY_YES=1` answers |
| `scripts/upgrade.sh talos VERSION`, `kubernetes VERSION` | upgrading every node (Talos, one at a time, drained) or the cluster's Kubernetes; `ORRERY_YES=1` answers |
| `scripts/etcd.sh recover FILE` (`make etcd-recover FILE=`) | wiping etcd on every control plane and restoring it from an encrypted snapshot; `ORRERY_YES=1` answers |
| `scripts/certs.sh import`, `rotate`, `restart`, `regain` (`make talos-secrets-import`, `certs-rotate`, `certs-restart SINCE=`, `talosconfig-regain`) | replacing the talos root's machine secrets in its state with the bundle; rotating the Talos and Kubernetes CAs (every older talosconfig and kubeconfig stops working), restarting the Pods that hold the old CA, and applying the talos root's plan when it passes the gate (rotate-ca's output holds CA keys and is never shown); restarting those Pods alone; installing a talosconfig made from the bundle. `check` (`make certs`) only reads and `bundle` (`make talos-bundle`, also run by `cluster-up`) only writes the encrypted bundle: neither asks. `ORRERY_YES=1` answers. |
| `make stop` | only when a graceful shutdown timed out: it names the machines still running and says a forced power-off loses what the guests have not synced (etcd and Longhorn writes). Once per group (workers, then the control plane). A graceful stop never asks. |

With no terminal and no `ORRERY_YES=1` it refuses with exit 2 and changes nothing. Unattended: `ORRERY_YES=1 make gitops-down`.
`ORRERY_YES=1` answers orrery's own confirmations only (the machines plan of `make up` is one of them: the guard reads the plan, then orrery asks, then applies that plan file). `tofu` asks its own `yes` for the other applies and destroys (there is no `-auto-approve`, so you read the plan before you approve it); `ORRERY_YES` does not answer that one: type `yes` after reading the plan. An unattended run (an agent, a script) feeds it on stdin: `ORRERY_YES=1 bash -c 'yes yes | make up'` (plain `yes` prints `y`, which tofu refuses).

## PATH

`common.sh` puts `<repo>/.tools/bin` first on `PATH` unless it is already there (the Makefile puts it first too). So
`scripts/status.sh --check`, run directly, uses the pinned `kubectl`, `tofu` and the rest, not a system copy. Run `make tools` once.

## The library

| Function | What it does |
|---|---|
| `info`, `ok`, `warn`, `err` | One line to stderr with the script's name. |
| `die MSG [CODE]` | `err`, then exit (1; 2 for misuse; 127 for a missing tool). |
| `banner TITLE [SUB]`, `step TEXT` | Headings. |
| `run CMD...` | Print `▶ CMD...`, then run it; under `DRY_RUN=1` only print. `dry` is true under `DRY_RUN=1`. |
| `need_cmd NAME...` | A missing tool exits 127 with `run make tools`. |
| `need_file PATH [MODE [HINT]]` | The file exists and, if given, has that mode. |
| `confirm PROMPT` | Type `yes`; `ORRERY_YES=1` answers; no terminal and no `ORRERY_YES`: exit 2; any other answer: exit 1. |
| `require_lab [cluster]` | Refuse (exit 2) under CI or when libvirt is not reachable; `cluster` skips the libvirt check. |
| `cleanup_add PATH...` | An EXIT trap removes each path, whatever the exit. |
| `pass TEXT`, `fail TEXT`, `summary [TEXT]` | The `✓`/`✗` lines, and the result line with the time taken (exit 1 if any `fail`). |
| `parse_args "$@"` | The leading `-h` and `-q`; other leading options go to the script's `script_opt`; the rest is in `ARGS`. |
| `with_libvirt_group CMD...` | Run directly in the libvirt group, else through `sg libvirt -c`. |
| `data_script` | For scripts whose stdout is data or that run in loops (`virt.sh`): no banner, no result line. |

## Tests

`make scripts` runs shellcheck (`.shellcheckrc`: `external-sources`, `require-variable-braces`, `check-unassigned-uppercase`) over `scripts/**/*.sh`
and `tests/*.bats`, `shfmt -d -i 2 -ci` over the scripts, `bats tests/` and `scripts/check/versions.sh`. `tests/characterization.bats`
compares the stub call log of `gitops up/down`, `stop`, `start` and `down` with `tests/golden/`: a refactor may change how a script talks to you,
not which commands it runs. Change a golden file only in a commit of its own, with the reason in the message.

## What the output looks like

From a real run (2026-12-08; paths shortened). `make status` on a clean host:

```
══ status ══
orrery- domains and leftovers in libvirt
✓ no orrery- domains
✓ no orrery- leftovers
✓ 2 checks passed (0s)
```

`make stop`:

```
══ stop ══
node VMs, workers first
▶ .../scripts/virt.sh shutdown orrery-cp1
▶ .../scripts/virt.sh shutdown orrery-cp2
Domain 'orrery-cp2' is being shutdown
stop.sh: ✓ orrery-cp1 is off
stop.sh: ✓ orrery-cp2 is off
▶ .../scripts/virt.sh shutdown orrery-cp1
stop.sh: ✓ orrery-cp1 is off
✓ every node is off (63s)
```

`make gitops-down` with no terminal and no `ORRERY_YES` (exit 2, nothing changed; the ten Applications were still there):

```
══ gitops down ══
Argo CD, the add-ons and the Longhorn volumes
gitops.sh: This deletes every Application, the Longhorn volumes (their data) and the namespaces argocd longhorn-system monitoring cert-manager gateway-system app cnpg-system kyverno. Refusing without a terminal: set ORRERY_YES=1 to confirm unattended.
✗ gitops.sh failed (exit 2, 0s)
```

`ORRERY_YES=1 make down`:

```
══ down ══
down.sh: ORRERY_YES=1: confirmed: This destroys the Talos cluster state and the libvirt machines (the VMs, their disks and the network).
══ cluster down ══
▶ .../scripts/tofu.sh talos destroy
Destroy complete! Resources: 7 destroyed.
▶ rm -f ~/.local/state/orrery/talosconfig ~/.local/state/orrery/kubeconfig
✓ the cluster state is destroyed (2s)
══ machines down ══
▶ .../scripts/tofu.sh machines destroy
Destroy complete! Resources: 13 destroyed.
✓ the machines are destroyed (6s)
✓ the lab is down (8s)
```

`-h` exits 0 and an unknown option exits 2 on every script under `scripts/` and `scripts/check/` (and on `lib/common.sh`, which says it is a library).

## `ovh-image.sh` and `lib/ovh-env.sh` (OVHcloud, step 7, being built)

`scripts/ovh-image.sh` (`ORRERY_ENV=ovh make ovh-image`) makes the Talos image for OVHcloud. It downloads the Image Factory's `openstack-amd64.raw.xz` for `image/schematic.id` and `image/talos-version` (about 226 MiB; 4.1 GiB decompressed), checks it against `image/openstack.sha256` (written on the first run, a mismatch refused), decompresses it into the image cache and uploads it with `openstack image create --private --disk-format raw --container-format bare`. The image is named `orrery-talos-<version>-<first 12 of the schematic ID>` and has the properties `orrery=lab`, `talos=<version>` and `schematic=<first 12>`. An active private image with those three properties is reused, with no download and no upload. The decompressed raw is deleted after the upload. stdout is the image name and ID on one line; the rest goes to stderr.

`scripts/lib/ovh-env.sh` holds `ovh_env_load FILE`, which reads the credentials file, `${ORRERY_OVH_OPENSTACK_ENV:-~/.config/orrery/ovh-openstack.env}` (mode 600). It is read as data, never sourced: exactly the keys `OS_AUTH_URL`, `OS_IDENTITY_API_VERSION`, `OS_USER_DOMAIN_NAME`, `OS_PROJECT_DOMAIN_NAME`, `OS_PROJECT_ID`, `OS_USERNAME`, `OS_PASSWORD` and `OS_REGION_NAME`, each once and non-empty; blank lines and `#` lines are allowed; a value is literal (no quotes stripped, nothing expanded). A failure names the key or the line number, never a value.
