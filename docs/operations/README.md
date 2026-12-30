# Operations runbooks

Every command you run by hand on orrery, grouped by what you are doing. Each step says what it does and
what you should see (*Expected:*). All commands are written for zsh and run from the repository root:

```
cd ~/Documents/projects/k8s/repo/orrery
```

Why the lab is built this way: the [decision records](../adr/README.md).

## Before you start

- **libvirt group.** Your user must be in the `libvirt` group (`id -nG`). Until you log in again, the
  scripts reach libvirt through `sg libvirt -c` on their own.
- **Passphrase.** The file `~/.config/orrery/state-passphrase` must exist (mode 600) and be backed up. Without
  it the encrypted state cannot be read. Never print it or put it in the repository.
- **Memory.** Starting nodes needs 4 GiB plus the memory of the nodes being started (11 GiB per node; 37 GiB for all three; only the nodes not yet running count, so adding one needs 15 GiB); `ORRERY_MIN_FREE_GIB` overrides it.
- Steps marked "(owner, once)" need sudo or create a secret. Nothing else uses sudo.

## Index

| Category | Page | Use it to |
|---|---|---|
| **End to end** | [end-to-end.md](end-to-end.md) | the whole path in order: prerequisites, checks, the cluster, GitOps, each add-on and step 6's checks verified, day to day, changes, teardown; timed from a fresh clone on 2026-12-10 ([timings](end-to-end.md#timings)) |
| Setup | [setup.md](setup.md) | prepare the workstation once; [section 7](setup.md#7-ovhcloud-the-account-the-project-and-the-two-files-owner-once-step-7): the OVHcloud account, project, user and files (owner, once) |
| Build | [build.md](build.md) | fetch the image, create the network, pool, volumes and three VMs, then the Talos cluster |
| Build, by hand | [Talos by hand](../../records/0001-build-by-hand-then-from-code.md) | build the Talos cluster with `talosctl` alone (Part A) |
| Operate | [operate.md](operate.md) | stop, start, look at, and repair the nodes day to day |
| Operate, the UIs | [uis.md](uis.md) | `make ui-open` and `make ui-list`: every web UI (Grafana, Prometheus, Alertmanager, Argo CD, Hubble, Longhorn) in one command, and what to look at first in each |
| Operate, protected objects | [deletion-guard.md](deletion-guard.md) | what can't be deleted without an approval, `make approve-delete`, the teardown, emergency removal |
| Scripts | [scripts.md](scripts.md) | how every script behaves: `-h`, `DRY_RUN`, `ORRERY_YES`, exit codes, lab and CI |
| Troubleshooting | [troubleshooting.md](troubleshooting.md) | symptom, check, cause, fix |
| Build, network | [build.md, section 6](build.md#6-the-network-cilium-comes-with-make-up), [Cilium by hand, then from code](../../records/addons-cilium.md) | Cilium replaces Flannel and kube-proxy; `cilium status`, Hubble and flows are in [operate.md](operate.md#cilium-status-hubble-flows) |
| Build, storage | [build.md, section 7](build.md#7-the-data-disk-one-per-node-for-longhorn), [The data disk](../../records/data-disk.md) | a second disk per node for Longhorn; checks in [operate.md](operate.md#the-data-volume) |
| Build, GitOps | [build.md, section 8](build.md#8-argo-cd-installed-once-then-self-managed), [setup.md, section 5](setup.md#5-the-argo-cd-deploy-key) | Argo CD from this repository, the deploy key; UI in [operate.md](operate.md#argo-cd-the-ui-and-the-applications) |
| Operate, storage | [operate.md](operate.md#longhorn-the-ui-and-volume-health), [troubleshooting.md](troubleshooting.md#a-longhorn-volume-is-degraded) | Longhorn UI by port-forward, volume health, degraded volumes and unschedulable disks |
| Operate, monitoring | [build.md](build.md#monitoring-arrives-through-make-gitops-up), [operate.md](operate.md#monitoring-grafana-prometheus-and-alertmanager), [troubleshooting.md](troubleshooting.md#a-prometheus-target-is-down) | Prometheus, Alertmanager and Grafana by port-forward, the Grafana password file, down targets and stuck Applications |
| Operate, alerts | [alerts.md](alerts.md) | alerts on Telegram: make the bot, turn it on, test, change the token, turn it off; [no message comes](troubleshooting.md#no-alert-message-comes-on-telegram) |
| Operate, logs and traces | [build.md](build.md#logs-and-traces-arrive-through-make-gitops-up), [operate.md](operate.md#logs-events-and-traces-loki-tempo-and-grafana), [debug.md](debug.md), [Logs and traces](../../records/addons-logs-traces.md) | LogQL, the Events of a deleted namespace, following a trace, the Grafana click-through, and finding a node's missing logs |
| Debug | [debug.md](debug.md) | gather evidence first (Argo CD logs and conditions, Events, `talosctl` logs, the timed watchers), a sync stuck on an old revision, a node's missing logs, traces that do not arrive |
| Operate, OpenBao | [openbao.md](openbao.md) | the secret store: set up, the voters, log in, write and rotate a value, break glass, the certificate, add and remove a service, the weekly comparison, unseal problems, remove |
| Debug, OpenBao alerts | [openbao.md](openbao.md#alerts) | what each OpenBao alert means, first look and fix; [cause each once](openbao.md#cause-each-alert-once) |
| Restore, OpenBao | [openbao.md](openbao.md#snapshots) | [set up the bucket](openbao.md#set-up-the-bucket), [snapshot now](openbao.md#snapshot-now), [restore](openbao.md#restore), [the quarterly rehearsal](openbao.md#the-quarterly-rehearsal), [secrets outside OpenBao](openbao.md#secrets-outside-openbao) |
| Operate, OpenBao values | [openbao.md](openbao.md#write-a-secret) | [write a secret](openbao.md#write-a-secret), [rotate a secret](openbao.md#rotate-a-secret), [break glass](openbao.md#break-glass) |
| Operate, OpenBao trial | [operate.md](operate.md#try-openbao-on-a-throwaway-cluster) | `make openbao-trial`: repeat the OpenBao trial on a throwaway kind cluster |
| Operate, OpenBao on the lab | [operate.md](operate.md#try-openbao-on-the-lab) | `make openbao-trial-lab`: three of the checks in one namespace of the lab; you stop and start a machine |
| Operate, the app | [operate.md](operate.md#the-app), [the database](operate.md#the-apps-database-cloudnativepg), [Kyverno](operate.md#kyverno-only-signed-or-allowlisted-images-run-in-app), [the Gateway](operate.md#the-lab-ca-and-the-gateway-https-on-orrerytest), [the probe and a drain](operate.md#the-request-probe-and-draining-a-worker-safely), [records/app.md](../../records/app.md), [records/app-disruption.md](../../records/app-disruption.md) | the template app at `https://app.orrery.test`, CloudNativePG, the image policy, `make probe-run` and draining a worker |
| Build, storage | [Longhorn, install and uninstall](../../records/addons-longhorn.md) | Longhorn through Argo CD, its teardown and the bug found there |
| Teardown | [teardown.md](teardown.md) | remove everything orrery made; [OVHcloud](teardown.md#ovhcloud-teardown-and-the-empty-check): teardown, a half-failed one and `make ovh-check` |
| OVHcloud | [build.md](build.md#8b-ovhcloud-the-machines-and-the-cluster-step-7), [operate.md](operate.md#ovhcloud-your-address-changed), [cost](operate.md#ovhcloud-reading-the-cost), [debug.md](debug.md#ovhcloud-what-does-the-project-hold), [troubleshooting](troubleshooting.md#ovh-the-preflight-says-a-flavor-the-qos-policy-ext-net-or-the-quota-is-missing) | the OVHcloud environment (step 7, live checks pending) |
| Build, from code | [build.md, section 5](build.md#5-from-code-the-talos-cluster), [Part B](../../records/0001-build-by-hand-then-from-code.md#part-b-the-from-code-build) | configure the Talos cluster with the `talos/` root (`make up`), and compare it with Part A |

## Rules that hold on every page

- libvirt is always `qemu:///system`, through `scripts/virt.sh`. It refuses anything that is not an
  `orrery-` object. Write options as `--opt=value`.
- Always pass `--talosconfig` and `--kubeconfig`. Never use `~/.talos/config` or `~/.kube/config`.
- State lives in `~/.local/state/orrery/local`, outside the repository.
