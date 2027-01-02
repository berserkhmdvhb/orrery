# Scripts

What each script is for, and the `make` command that runs it. The conventions, exit codes and the library are on
[the page about the scripts](../docs/operations/scripts.md). Looking for a task instead? Start at [the operations](../docs/operations/README.md).

- **Use `make`.** `make help` shows the commands in groups, and `make help TARGET=<name>` one of them with its details.
- Each script begins with what it does, its usage and its exit codes. `-h` prints that.
- Scripts work on the lab on this computer, or on the OVHcloud servers with `ORRERY_ENV=ovh`.

## The machines and the cluster

How to use them: [set up](../docs/operations/setup.md), [build](../docs/operations/build.md), [operate](../docs/operations/operate.md), [tear down](../docs/operations/teardown.md).

| Script | What it is for | `make` command |
|---|---|---|
| [preflight.sh](preflight.sh) | is there enough memory, and is the network free | none |
| [image.sh](image.sh) | makes the Talos disk image | `image-fetch` |
| [machines.sh](machines.sh) | creates the machines, or removes them | `machines-up`, `machines-down` |
| [cluster.sh](cluster.sh) | makes the cluster on them, or removes it | `cluster-up`, `cluster-down` |
| [start.sh](start.sh) | starts the nodes that are off | `start` |
| [stop.sh](stop.sh) | stops every node, in the right order | `stop` |
| [status.sh](status.sh) | says how the lab is, and what was left over | `status` |
| [nodes.sh](nodes.sh) | takes a node out safely, or reboots one | `nodes-reboot` |
| [upgrade.sh](upgrade.sh) | upgrades Talos or Kubernetes while the app answers | `talos-upgrade`, `k8s-upgrade` |
| [down.sh](down.sh) | removes the whole lab; asks once | `down` |
| [capacity.sh](capacity.sh) | says what the nodes hold and what still fits | `capacity-check` |
| [host.sh](host.sh) | measures this computer's memory while the lab runs | `host-watch`, `host-report` |
| [tofu.sh](tofu.sh) | runs OpenTofu with its state outside the repository | none |
| [virt.sh](virt.sh) | runs `virsh` on the system connection only | none |
| [state.sh](state.sh) | moved old state to one folder for each environment | `state-move` |

## Argo CD, add-ons and screens

| Script | What it is for | `make` command |
|---|---|---|
| [gitops.sh](gitops.sh) | installs Argo CD, says how it is, removes it | `gitops-up`, `gitops-status`, `gitops-down`, `gitops-keygen` |
| [addons.sh](addons.sh) | the pinned charts of the add-ons | `addons-verify`, `cilium-check`, `cilium-render`, `addons-lock` |
| [ui.sh](ui.sh) | opens the web screens on this computer | `ui-open`, `ui-list` |
| [approve-delete.sh](approve-delete.sh) | lets one protected object be deleted | `approve-delete` |
| [drill.sh](drill.sh) | checks that the lab refuses wrong images | `drill-check-images` |

## Certificates, backups and OpenBao

[Operate](../docs/operations/operate.md) and [OpenBao](../docs/operations/openbao.md).

| Script | What it is for | `make` command |
|---|---|---|
| [certs.sh](certs.sh) | the dates of the certificates, and their replacement | `certs-check`, `certs-rotate`, `certs-restart`, `talos-secrets-export`, `talos-secrets-check`, `talos-secrets-import`, `talosconfig-regain` |
| [ca.sh](ca.sh) | exports the certificates that a browser needs | `ca-export` |
| [backup-key.sh](backup-key.sh) | makes the key that encrypts backups | `backup-keygen` |
| [etcd.sh](etcd.sh) | a snapshot of the cluster's state, and the way back from it | `etcd-snapshot`, `etcd-recover` |
| [etcd-offsite.sh](etcd-offsite.sh) | a copy of that snapshot at a second company | `etcd-offsite-backup`, `etcd-offsite-fetch` |
| [openbao.sh](openbao.sh) | writes values, logs a person in, and the emergency login | `openbao-login`, `openbao-recovery-keygen`, `openbao-recover` |
| [openbao-key.sh](openbao-key.sh) | makes the unseal key and its encrypted copy | `openbao-keygen`, `openbao-key-restore` |
| [openbao-ca.sh](openbao-ca.sh) | the lab's certificate authority | `openbao-ca-keygen`, `openbao-ca-install`, `openbao-ca-status`, `openbao-ca-reissue` |
| [openbao-restore.sh](openbao-restore.sh) | fetches a snapshot and restores it | `openbao-restore-fetch`, `openbao-restore` |
| [openbao-rehearsal.sh](openbao-rehearsal.sh) | proves that a restore works, on a throwaway cluster | `openbao-canary`, `openbao-rehearsal` |
| [openbao-trial.sh](openbao-trial.sh) | tries OpenBao with made-up values | `openbao-trial`, `openbao-trial-lab` |
| [openbao-snapshot.sh](openbao-snapshot.sh) | takes and uploads a snapshot; runs inside the cluster | none |
| [openbao-apply.sh](openbao-apply.sh) | makes policies and roles equal to the files; runs inside the cluster | none |
| [openbao-render.sh](openbao-render.sh) | writes those files from the list of projects | none |

## Measuring during a change

Each writes a line a second, so an interruption is seen.

| Script | What it is for | `make` command |
|---|---|---|
| [probe.sh](probe.sh) | asks the app, five times a second | `probe-run` |
| [writer.sh](writer.sh) | writes into the database, and checks that nothing was lost | `writer-run`, `writer-check` |

## OVHcloud

| Script | What it is for | `make` command |
|---|---|---|
| [ovh-preflight.sh](ovh-preflight.sh) | is the project ready; only reads | none |
| [ovh-image.sh](ovh-image.sh) | uploads the Talos image | `ovh-image` |
| [ovh-check.sh](ovh-check.sh) | is the project empty; only reads | `ovh-check` |
| [ovh-firewall.sh](ovh-firewall.sh) | changes who may reach the load balancer | `ovh-firewall` |
| [ovh-allowlist-check.sh](ovh-allowlist-check.sh) | proves that the load balancer refuses others | `ovh-allowlist-check` |

## Checks

`make check` and CI run most of these.

| Script | What it is for | `make` command |
|---|---|---|
| [check/tools.sh](check/tools.sh) | installs the pinned tools | `tools` |
| [check/scripts.sh](check/scripts.sh) | the scripts: shellcheck, format and tests | `scripts-check` |
| [check/scripts-fmt.sh](check/scripts-fmt.sh) | repairs the format of the Python files | `scripts-fmt` |
| [check/names.sh](check/names.sh) | the names against [NAMING.md](../NAMING.md) | `scripts-check` |
| [check/actions.sh](check/actions.sh) | the workflows | `actions-check` |
| [check/tofu.sh](check/tofu.sh) | the OpenTofu files | `tofu-check` |
| [check/rules.sh](check/rules.sh) | the alert rules | `rules-check` |
| [check/gitops-lint.sh](check/gitops-lint.sh) | the add-ons' objects against Kubernetes' schemas | `gitops-lint` |
| [check/render.sh](check/render.sh) | rules for the rendered add-ons, for `gitops-lint.sh` | none |
| [check/requests.sh](check/requests.sh) | every container asks for memory and CPU, for `gitops-lint.sh` | none |
| [check/gitops-scan.sh](check/gitops-scan.sh) | security of those objects | `gitops-scan` |
| [check/addons-scan.sh](check/addons-scan.sh) | known vulnerabilities of the images | `addons-scan` |
| [check/versions.sh](check/versions.sh) | the tools fit the versions of Talos and Kubernetes | none |
| [naming-sync.sh](naming-sync.sh) | fetches the shared naming rules | `naming-sync` |
| [../tools/docs_check.py](../tools/docs_check.py) | the Markdown pages; a shared copy, not edited here | none |
| [../tools/naming_copy.py](../tools/naming_copy.py) | the shared copies are unchanged; a shared copy itself | none |

## Shared parts

| File | What it is for |
|---|---|
| [lib/common.sh](lib/common.sh) | messages, questions, the run lock: every script uses it |
| [lib/redaction.sh](lib/redaction.sh) | hides private values in what is printed |
| [redact.sh](redact.sh) | the same for the output of another command |
| [lib/ovh-env.sh](lib/ovh-env.sh) | reads the OVHcloud settings |
| [lib/post.sh](lib/post.sh) | looks whether the cluster is well after a change |
| [lib/rolling.sh](lib/rolling.sh) | one node after another |
| [lib/make-help.awk](lib/make-help.awk) | writes `make help` |
| [safe_extract.py](safe_extract.py) | unpacks an archive without leaving its folder |
| [compare_configs.py](compare_configs.py) | compares the machine settings of two folders |
| [scripts-skeleton.sh](scripts-skeleton.sh) | the start of a new script: [how to write one](../docs/operations/scripts.md#writing-a-script) |
