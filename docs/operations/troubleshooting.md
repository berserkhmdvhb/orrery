# Troubleshooting

Each entry: Symptom, Check, Cause, Fix. Gather evidence first with [debug.md](debug.md); the symptoms in the order you meet them are in
[end-to-end.md](end-to-end.md#9-when-something-fails). All commands run from the repository root:

```
cd ~/Documents/projects/k8s/repo/orrery
```

## `warning: no run log: cannot write <dir>/logs`

**Symptom.** A mutating run (`make up`, `certs-rotate`, ...) prints the warning at its start and no `log:` line at its end. The run itself goes on.

**Check.**

```
ls -ld ~/.local/state/orrery/local ~/.local/state/orrery/local/logs
df -h ~/.local/state/orrery/local "${TMPDIR:-/tmp}"
```

*Expected:* both directories are yours, mode 700, with free space; `/tmp` is writable.

**Cause.** The state directory or `logs/` is not writable (a file in the way, wrong owner, a full disk), or `mktemp -d` cannot make the run's private directory (under `$XDG_RUNTIME_DIR` or `${TMPDIR:-/tmp}`).

**Fix.** Make the directory writable (`chmod 700`), free the space, then rerun. The output of the run that warned is only on the terminal.

## `orrery needs bash 5 or newer (found 3.2.57); install it with your package manager`

**Symptom.** Any script stops at once with that line and exit 2, before it prints a banner.

**Cause.** The library uses bash 5 features (`{fd}` redirections, `wait -n`, `${var,,}`). macOS ships bash 3.2, and some systems have 4.x as `/bin/bash`.

**Fix.** Install a newer bash (`brew install bash`, or your package manager) and put it first on `PATH`; `bash --version` shows it. The scripts start with `#!/usr/bin/env bash`, so the first bash on `PATH` runs them.

## `another orrery run holds the local lock`

**Symptom.** A mutating run (`make up`, `machines-up`, `gitops-up`, `certs-rotate`, `nodes`, `upgrade`, ...) stops at once with `✗ another orrery run holds the local lock: pid=N target=T run=ID started=UTC (~/.local/state/orrery/local/.lock)` (`ovh` for `ORRERY_ENV=ovh`) and exit 2.

**Check.** The message names the holder. Is that pid alive, and what runs?

```
cat ~/.local/state/orrery/local/.lock
ps -o pid,etime,args -p <pid>
ps -eo pid,etime,args | grep -E 'tofu|talosctl|kubectl'
```

*Expected:* the pid is a running orrery script, or it is gone and a `tofu`, `talosctl` or `kubectl` child of it still runs.

**Cause.** Another run is changing the same environment (another terminal), or a run died and left a child that may still write state; the lock stays until the last process that holds it ends. The holder's log (`~/.local/state/orrery/local/logs/`, named with its run id) shows what it was doing.

**Fix.** Wait for the holder to finish, or end it from its own terminal (Ctrl-C). If only an orphaned child remains, let it finish or stop it yourself after reading what it is, then rerun: the lock frees by itself, nothing needs deleting (never delete `.lock`: a new holder would not be excluded).

## The domain fails to start: "Could not open '<base volume>': Permission denied"

**Symptom.** `tofu apply` creates the volumes, then every domain fails with `Failed to Start Domain` and QEMU
says `Could not open '.../orrery-talos-...': Permission denied`.

**Check.**

```
scripts/virt.sh vol-dumpxml --pool=orrery-pool "orrery-talos-$(tr -d '[:space:]' < image/schematic.id)-$(tr -d '[:space:]' < image/talos-version)"
sg libvirt -c "virsh -c qemu:///system capabilities" | grep baselabel
journalctl -k --since "15 min ago" | grep -iE 'apparmor="DENIED"|callbacks suppressed'
```

*Expected:* the volume is owned by `64055:993` with mode `0600`; the QEMU label is `+64055:+993`, so file
permissions are fine. The journal may show no `DENIED` line, only `kauditd_printk_skb: N callbacks
suppressed`.

**Cause.** AppArmor does not cover the backing chain of a *volume* disk (`<disk type='volume'>`). QEMU may open
the node overlay but not its base. The denial can be hidden because the kernel throttles audit messages.

**Fix.** Use file disks. `machines/main.tf` already does (`source = { file = { file = <volume path> } }`).
Proof, from the real run: two transient probe domains on the same overlay, one with `<disk type='volume'>`
(failed to start) and one with `<disk type='file'>` (ran). Use the [probe recipe](#the-probe-vm-recipe) below
to repeat it.

## kubectl: `The connection to the server localhost:8080 was refused`

*Symptom:* several lines `Couldn't get current server API group list ... dial tcp [::1]:8080: connect: connection refused`, then
`The connection to the server localhost:8080 was refused - did you specify the right host or port?`

*Cause:* this terminal does not know the cluster. kubectl found no kubeconfig and tried this computer. orrery never writes
`~/.kube/config`, and `export` lasts only for the terminal it was typed in. The lab itself is not the reason.

*Fix:* name the kubeconfig, then run the command again:

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
kubectl get nodes
```

*Expected:* the nodes, all `Ready`. A refused connection to another address than `localhost:8080` means that the lab is not up or not
reachable: `make status`.

## A node has no IP and talosctl gets no answer

**Symptom.** `talosctl version --insecure` times out, there is no DHCP lease, and ping fails.

**Check**, in order:

```
scripts/virt.sh net-dhcp-leases orrery-net
ping -c1 -W1 10.231.0.11
scripts/virt.sh domiflist orrery-cp1
sg libvirt -c "virsh -c qemu:///system domifstat orrery-cp1 vnetN"
sg libvirt -c "virsh -c qemu:///system domblkstat orrery-cp1 vda"
sg libvirt -c "virsh -c qemu:///system screenshot orrery-cp1 ${HOME}/.local/state/orrery/local/cp1.png"
```

Replace `vnetN` with the interface name `domiflist` shows. `domifstat`, `domblkstat` and `screenshot` use direct
virsh because `virt.sh` refuses their non-`orrery-` arguments (`vnetN`, `vda`, a file name); they only read.

*Expected when healthy:* a lease, a ping reply, `tx_packets` above 0. *Failure signs:* `tx_packets 0` (the guest
sends nothing); `domblkstat` shows reads but no writes (it loaded the kernel and is running). In the
screenshot or `virt-viewer`: F1 shows Maintenance with IP n/a, and F3 shows `Interface (none)`. In the
dashboard log filter (`/` then `virtio`): `Unable to change power state from D3cold to D0, device
inaccessible`.

**Cause.** A q35 machine with SeaBIOS: the Talos 1.14 kernel cannot reach any device behind a PCIe root port,
so neither the NIC nor the disk works.

**Fix.** Machine type `pc` (i440fx), already set in `machines/main.tf`. Do not switch to q35 + UEFI: a probe
did not boot, because the Talos factory image here is BIOS-only.

## `checkov: N failed checks`, `checkov: N files could not be parsed`, `checkov exited N ...`, `checkov gave no JSON result` or `checkov scanned no checks at all`

**Symptom.** `make tofu-check` ends its checkov step with one of these lines.

**Check.**

```
.tools/bin/checkov -d . --framework terraform --compact --skip-download --skip-path '/\.tools/' --skip-path '/tests/' --skip-path '\.tftest\.hcl$'
```

*Expected:* the failed checks with their file and line, or the parse error.

**Cause.** `N failed checks`: a resource breaks a security check (the lines above list `CKV_ID resource file`). `could not be parsed`: checkov cannot read a `.tf` file, so it would escape the scan (checkov itself only warns). `exited N` or `no JSON result`: checkov crashed after or before its output, so its counts mean nothing. `scanned no checks at all`: the scan found no OpenTofu file or no checks for its resources, so a pass would mean nothing.

**Fix.** A real finding: fix it in the `.tf`, but only after reading the plan: a change to a live `ovh/` resource is applied by hand. A finding that does not apply to this lab: add `# checkov:skip=CKV_ID: <the reason, specific to this lab>` inside the resource block. A parse error: fix the syntax (`tofu validate` names it). A crash: rerun the command above and read its stderr; `make tools` reinstalls the pinned checkov.

## `tofu.sh: tofu not found; run make tools`

**Symptom.** Any `scripts/tofu.sh ...` command exits 1 with this message.

**Check.**

```
ls .tools/bin/tofu
```

**Cause.** The pinned tools are not installed, and no other `tofu` is on `PATH`.

**Fix.**

```
make tools
```

## `make stop` forces the nodes off, or `virsh shutdown` leaves a node `running`

**Symptom.** After `virsh shutdown`, a node of a configured cluster stays `running`. The old `make stop` forced all
three nodes off after 60 s and took 3 min 18 s.

**Check**, on `orrery-cp3` only, with the cluster up and healthy:

```
cd ~/Documents/projects/k8s/repo/orrery
time scripts/virt.sh shutdown orrery-cp3
scripts/virt.sh domstate orrery-cp3
scripts/virt.sh dumpxml orrery-cp3 | grep -c "<acpi"
sg libvirt -c "virsh -c qemu:///system screenshot orrery-cp3 ${HOME}/.local/state/orrery/local/cp3.png"
```

Then repeat with `scripts/virt.sh shutdown --mode=acpi orrery-cp3` and with
`.tools/bin/talosctl --talosconfig "${HOME}/.local/state/orrery/local/talosconfig" -n 10.231.0.13 -e 10.231.0.11 shutdown`.
Start the node again with `scripts/virt.sh start orrery-cp3` (after `scripts/virt.sh destroy orrery-cp3` if it hangs),
and wait for `talosctl health`. Open the screenshot: `xdg-open ~/.local/state/orrery/local/cp3.png`.

*Failure signs:* all three methods return in under a second (the agent path in about 10 s), `domstate` stays
`running` for 5 minutes, `grep -c` prints `0`, and the console shows the whole Talos shutdown (`phase
stopEverything ... done`, `waiting for sync...`, `sync done`) and then nothing. `--mode=acpi` starts no shutdown
at all.

**Cause.** The domain had no `<acpi/>` feature. Talos does shut down gracefully and fast, but the last step, the
power-off, needs ACPI in the guest, so the domain never ends. It was not a slow drain and not an ignored request.
(An earlier note blamed maintenance mode ignoring ACPI; that was measured without ACPI on, so it proved nothing.)

**Fix.** `features = { acpi = true }` in `machines/main.tf` (a test covers it). Apply it as an in-place update; it
takes effect at the next cold boot, so power the nodes off hard once (`scripts/virt.sh destroy orrery-...`) and
`make start`. With ACPI on, the same three methods powered `orrery-cp3` off within 10 s. Separately, `make stop` now
stops the workers first: stopped together, the workers cannot drain against the control plane going down, and the
stop took 62 s instead of 27 to 59 s. In maintenance mode, with ACPI on, `make stop` took 4 s and forced nothing.

## `Error applying configuration`: `UnattendedInstallConfig config is incompatible with v1alpha1 config`

**Symptom.** `tofu apply` on the talos root fails for every `talos_machine_configuration_apply` with
`UnattendedInstallConfig config is incompatible with v1alpha1 config (.machine.install)`.

**Check.** Talos v1.14 writes the install image and disk as a separate `UnattendedInstallConfig` document. Compare
the document kinds that `talosctl gen config` makes (in a scratch directory, with a throwaway `gen secrets`):

```
cd ~/Documents/projects/k8s/repo/orrery
W=$(mktemp -d)
.tools/bin/talosctl gen secrets -o "${W}/s.yaml" && .tools/bin/talosctl gen config orrery https://10.231.0.11:6443 --with-secrets "${W}/s.yaml" --install-disk /dev/vda --output-dir "${W}"
grep '^kind:' "${W}/controlplane.yaml" | head -5
rm -r "${W:?}"
```

*Expected:* `UnattendedInstallConfig` is among the kinds, and the file has no `machine.install` key.

**Cause.** `talos/patches/common.yaml` set the old `machine.install` field next to that document.

**Fix.** Patch the document itself (`installer.image`, `provisioning.diskSelector.match`), as `common.yaml` does now. The
same rule hit `cluster.allowSchedulingOnControlPlanes` (`is already set in v1alpha1 config`): do not patch
a field a v1.14 document already sets. A node whose apply failed stays in maintenance mode, so fix, plan again and
apply again; the nodes that did apply are `no-op` in the new plan.

## `make start` refuses: "MemAvailable is N GiB, need at least M GiB"

**Check.**

```
awk '/^MemAvailable:/ {printf "%.1f GiB\n", $2/1048576}' /proc/meminfo
scripts/preflight.sh
```

**Cause.** The pre-flight works as designed: it asks for 4 GiB plus 6 GiB for each node that has to start (so
M is 22 for all three, 16 for two, 10 for one). Running nodes already hold their memory, and the check only
runs when a node must start.

**Fix.** Close programs or stop other VMs, then run `make start` again. Set `ORRERY_MIN_FREE_GIB` lower only if
the machine really is smaller.

## "Mismatch between input and plan variable value"

**Symptom.** `tofu apply <saved plan>` fails with this message.

**Cause.** The plan stores the `image_file` it was made with. A different value now (another cache dir, a
placeholder) is rejected.

**Fix.** Apply with the same value:

```
TF_VAR_image_file="$(scripts/image.sh)" scripts/tofu.sh machines apply "${HOME}/.local/state/orrery/local/machines.tfplan"
```

If the image or its pin changed since the plan, make a new plan.

## A post-check fails

**Symptom.** `make machines-up`, `cluster-up`, `gitops-up`, `talos-secrets-export` (`certs.sh bundle`) or `machines-down` did its work and then ends with one of these lines and exit 1, or `make status` prints it under the lab report and exits 1:

- `✗ <node> is shut off, not running: make start boots it, or run make machines-up again` (or `is not defined`)
- `✗ <node> (<ip>) does not answer on the Talos port 50000: wait and run make status`
- `✗ <node> is not Ready (<status>)`, `✗ the nodes cannot be listed (kubectl get nodes)`
- `✗ <node> runs Talos <tag>, older than the pin <pin>`, `✗ <node>: its Talos version cannot be read`
- `✗ <node>: <service> is not running` or `is running but unhealthy`, `✗ <node>: services cannot be read`
- `✗ the Kubernetes API server is not answering yet, though the machines are running: it needs a few minutes after make start; wait a minute and run make status again`
- `⚠ failed pods (kept for their logs; their controllers made new ones): <namespace>/<name> ...`
- `⚠ N pod(s) not ready yet: <namespace>/<name> ...; still starting: the add-ons take up to about 10 minutes after a start`, `✗ N pod(s) neither Running and Ready nor Succeeded, M min after the newest node booted: <namespace>/<name> ...`, `✗ ... the node boot time cannot be read`, `✗ the pods cannot be listed (kubectl get pods -A)`
- `✗ the Application <name> is <sync>/<health>, not Synced/Healthy`; `⚠ no Argo CD Application can be read: make gitops-up installs Argo CD`
- `✗ the root Application synced <sha>, but <revision> of <repo> is <sha>`; `✗ the root Application's synced revision cannot be read`; `⚠ cannot read <revision> of <repo> (git ls-remote), so the synced revision <sha> is not compared`
- `✗ the node list cannot be read from <nodes file> and <hosts file>`, `✗ <nodes file> lists no node`, `✗ <node> has no address in <hosts file>`, `✗ <nodes file> has no control plane`: `make machines-up` writes both files; check `ORRERY_NODES_FILE` if you set it
- `✗ the bundle was written but does not match the talosconfig's CA`
- `✗ the lab is not fully gone` after `⚠ leftover ...` lines
- on ovh (`ORRERY_ENV=ovh`): `✗ <node> is <state>, not ACTIVE`, `✗ the servers cannot be listed (openstack server list)`
- on ovh: `✗ pool <pool>: member <member> (port 50000) is <state>, not ONLINE`, `✗ pool <pool> has no member`, `✗ the members of pool <pool> cannot be listed`, `✗ the Talos listener ports cannot be read from endpoints.json`
- on ovh: `✗ <node> has a port on Ext-Net`, `✗ the ports of <node> cannot be listed (openstack port list)`
- on ovh: `✗ <kind> <name> is left in <region>`, `✗ <n> floating IP tagged orrery=lab is left in <region>: it costs money until released`, `✗ the <things> in <region> cannot be listed ..., so they are not known to be gone`
- on ovh: `✗ the image <name> does not have hw_qemu_guest_agent=yes`, `✗ the image <name> cannot be read`

**Check.** Run `make status` first: it shows the lab, then the same health checks, and changes nothing. Then, per line:

```
scripts/virt.sh list --all                               # a VM shut off or missing
talosctl --nodes <ip> --endpoints <ip> services          # a Talos service and its last event (ovh: --endpoints is the load balancer's listener, see talos_endpoint)
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get nodes
make gitops-status                                       # the Applications and their state
make talos-secrets-check                                 # the bundle against the talosconfig
```

**Cause and fix.**
- A VM shut off or not defined, or a Talos port that stays silent after about four minutes: a VM that did not boot. `make start` boots a stopped lab; if the port stays silent, read the console (`virt-viewer --connect qemu:///system <node>`, see operate.md "The console") and see [A node has no IP](#a-node-has-no-ip-and-talosctl-gets-no-answer).
- A node NotReady or a Talos service not running: usually a boot still in progress, so wait a minute and run `make status` again. One that stays is a stuck service (see the OVH entry on `ext-qemu-guest-agent` for the usual cause); `make down` and `make up` rebuild. An older Talos on one node: run the `make talos-upgrade TO_VERSION=<pin>` the line names.
- The API server not answering yet: the VMs run but Kubernetes is still starting (a start takes a few minutes). Wait a minute and run `make status` again. If it stays, `talosctl --nodes <ip> services` shows whether `kubelet` and the control-plane services run (see [A node has no IP](#a-node-has-no-ip-and-talosctl-gets-no-answer)); the line has no age because libvirt's list does not give the VMs' start time.
- Pods not ready, `⚠`: still starting; the add-ons (Prometheus, Loki, Tempo) wait for their Longhorn volumes to attach and came up about 8 minutes after a start. The age is that of the newest node's Ready transition (a stop and start renews it). Run `make status` again in a minute.
- Failed pods, `⚠`: a pod whose phase is `Failed` (a CronJob's or Job's attempt that failed, an evicted pod) never becomes ready, and its controller has already made a new one; Kubernetes keeps it for its logs (a CronJob's `failedJobsHistoryLimit`). So it is always a `⚠`, listed apart, never a `✗`, and `make start` never waits for it. Read-only: `kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n <namespace> get pod <name> -o wide` and `... -n <namespace> logs <name>`. To clear them (the owner runs it; it deletes every Failed pod in every namespace): `kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig delete pods -A --field-selector=status.phase=Failed`.
- A negative age: a node's clock is ahead of this machine's, so its Ready time is in the future. It is treated as unreadable, a `✗` with `the node boot time cannot be read`.
- Pods not ready, `✗`: 15 minutes after the boot they should be up. `kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n <namespace> describe pod <name>` says why (a volume that will not attach: see [A Longhorn volume is degraded](#a-longhorn-volume-is-degraded); an image that will not pull; a node down). A pod that cannot be listed or a boot time that cannot be read: the API answered `/readyz` but the call failed, so run `make status` again.
- An Application OutOfSync or Degraded: Argo CD has not finished, or an add-on is broken. `make gitops-status`, then the Application's events in the Argo CD UI.
- The root Application's revision differs from the remote's: Argo CD has not synced the newest commit yet (it polls every 60 s), or it follows another revision. Wait and run `make status`; a push after `gitops-up` started also does this. The `⚠` means the laptop could not read the remote (network, or the deploy key is not usable by ssh): the comparison was skipped, nothing is wrong with the lab.
- The bundle does not match: the cluster was rebuilt and the bundle is an older one. `make talos-secrets-check` shows which; `make talos-secrets-export` writes it again from the running cluster.
- A leftover after `machines-down`: libvirt kept an object. Remove it with `scripts/virt.sh` as `make status` names it, or run `make down` again.
- ovh, a server not ACTIVE or not found: `ORRERY_ENV=ovh make status` shows the state; `openstack server show <name>` says why (a fault, or SHUTOFF after a stop). A missing server comes back with `make machines-up`. A server in ERROR: `make down`, then `make up`.
- ovh, a pool member not ONLINE: right after `machines-up` the members stay OFFLINE until Talos answers (the check waits up to `ORRERY_POOL_TRIES` reads); later, run `ORRERY_ENV=ovh make status`; one that stays means the node's Talos API does not answer (`talosctl dmesg` on it), or the allow-list drops your address (see the OVH entries on the allow-list). A pool with no member or a listener port that cannot be read: `make machines-up` creates the members and writes `endpoints.json`.
- ovh, a port on Ext-Net: the node can be reached from the internet, which the design forbids (the nodes have only their private port). Recreate the server: `make down`, then `make up`.
- ovh, something left after `machines-down`: `make down` ran again deletes it, or delete it in the OVHcloud manager; `ORRERY_ENV=ovh make ovh-check` counts the whole project. A floating IP tagged `orrery=lab` costs money until it is released (`openstack floating ip delete`, after reading its tag with `openstack floating ip list --tags orrery=lab`; never paste the address). A list that cannot be read is not a clean answer: check the credentials file and the network, then run `ORRERY_ENV=ovh make status` again.
- ovh, the image without `hw_qemu_guest_agent=yes`: [the nodes reboot about every 70 minutes](#ovh-the-nodes-reboot-about-every-70-minutes-the-api-answers-eof). `ORRERY_ENV=ovh make ovh-image` sets it and reads it back, then `make down` and `make up` recreate the servers. An image that cannot be read has not been made: run `ORRERY_ENV=ovh make ovh-image`.

## `applied, but a second plan still shows changes`, or `the second plan failed`

**Symptom.** After an apply, `tofu.sh ROOT verify` (run by `tofu.sh` itself, `machines.sh`, `certs.sh`, `ovh-firewall.sh` or `ovh-allowlist-check.sh`) prints `✗ applied, but a second plan still shows changes (<root>)` and exit 1, with one line per address (`~ update  <address>`). On the talos root the same text is a `⚠` with `; talos reports this until the timed rebuild proves its second plan clean`, and exit 0. Or `✗ the second plan failed (<root>)`, exit 1, with the plan's text.

**Cause.** The apply exited 0, but OpenTofu still wants to change the listed resources. Usual causes: a provider that normalizes a value (what it reads back is not what the configuration says), a change made outside OpenTofu between the plan and the second plan, or a resource that changes on every read. A failed second plan is a provider or API error, a lost connection, or a state that cannot be read.

**Fix.** Read the addresses (never a value is printed), then run `scripts/tofu.sh <root> plan <the same arguments>` and read what it would change. A normalized value: fix the configuration to the value the provider returns. An out-of-band change: decide whether the configuration or the resource is right, and apply again. A failed second plan: read its text, fix the cause, and run `scripts/tofu.sh <root> verify <the same arguments>` again. Nothing here is undone: the apply did run.

## `make start` ends with "the lab runs, but the add-ons are late"

**Symptom.** `make start` started the nodes and ended `⚠ the lab runs, but the add-ons are late: after 15 min pods not Ready: <namespace>/<name> ...` (or `the API server does not answer yet`, or `nodes not Ready: node/<name>`). The exit is 0: the VMs run.

**Cause.** After the nodes start, `make start` waits up to 15 minutes (`ORRERY_START_TIMEOUT_SECONDS` replaces the limit in the tests only; the `after N min` in the line is that limit) for the API server, the nodes and every Pod (Running and Ready, or Succeeded). Normally the add-ons are up in about 10 minutes; a Pod that is still not ready after 15 is stuck (a Longhorn volume that will not attach, an image that will not pull, a node that did not boot).

**Fix.** `make status` lists the same Pods (`⚠` while the boot is under 15 minutes old, `✗` after). Then `kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n <namespace> describe pod <name>` (read-only) says why; see [A Longhorn volume is degraded](#a-longhorn-volume-is-degraded) and [A post-check fails](#a-post-check-fails). `make start` itself keeps its own exit codes for real failures (a failing pre-flight or `virsh`).

## A script says "the lab is stopped (N of N nodes shut off): run make start"

**Symptom.** `✗ the lab is stopped (3 of 3 nodes shut off): run make start`, or `✗ the Kubernetes API does not answer (1 of 3 nodes shut off): run make start`, exit 2. Before this message the same stop said `run make status`. Every script that reads the cluster (`make capacity-check`, `ca-export`, `drill-check-images`, `etcd-offsite-backup`, `certs-restart`, `nodes`, `upgrade`, `gitops-down`, `gitops-status`, `writer-run`, `writer-check`) runs this guard before its first call, so a stopped lab ends at once with this line and exit 2, with no kubectl errors before it.

**Cause.** The API guard (`need_cluster`) found no answer on `/readyz` and read the lab's VM states: the nodes are shut off. Only `ORRERY_ENV=local` is read; ovh keeps the `run make status` message, and so does a lab whose VMs all run or whose state cannot be read.

**Fix.** `make start`, wait for it to finish, then run the command again. With some nodes off, `make start` boots the rest.

## "needs ORRERY_ENV=ovh" or "works on the local environment only", then "run it as: ..."

**Symptom.** `✗ ovh-check needs ORRERY_ENV=ovh (...)`, then `run it as: ORRERY_ENV=ovh make ovh-check`, then `✗ refused (exit 2, 0s)`.

**Cause.** The script belongs to the other environment. `refused` is a refusal, not a failed check; nothing ran.

**Fix.** Run the line it names (`ORRERY_ENV=ovh make ovh-check`, or `ORRERY_ENV=local ...` for a local-only script).

## You cannot see what a script runs, or `make <target> -n` prints only the recipe

**Symptom.** You want the commands a script runs, or `make <target> -n` printed the recipe and nothing else, or `make <target> -v` printed make's version.

**Cause.** `-n` after a make target is make's own flag: it prints the recipe and runs nothing, so the script never starts. The script's dry run is `DRY_RUN=1 make <target>` or `scripts/<script>.sh -n ...`. `-v` after a make target is make's own `--version` too: it prints make's version and runs nothing; with make, verbose is `V=1`.

**Fix.** Add `-v` (`scripts/<script>.sh -v ...`) or `V=1` (`V=1 make <target>` and `make <target> V=1` both work; `ORRERY_VERBOSE=1` too): every command prints, `▶` for what changes something and `▷` for a read, secrets masked, a path under the repository as `scripts/...`. Never use `bash -x`: it prints secrets. `-v` cannot be combined with `-q` (exit 2).

## A usage error shows three lines, not the whole help

**Symptom.** `writer.sh: check needs --acks-file FILE (with make: ACKS_FILE=FILE); the newest is ~/.local/state/orrery/local/drills/writer-....acks`, then the `Usage:` lines and `Run scripts/writer.sh -h for the full help.`, exit 2.

**Cause.** A required option is missing, or an argument is wrong. The message names the option and, where `make` passes it from a variable, that variable (`ACKS_FILE`, `DURATION_SECONDS`, `SNAPSHOT_FILE`, `WATCH_FILE`, `NODE`, `TO_VERSION`). `writer.sh check` also names the newest `writer-*.acks` of the environment, or says there is none yet.

**Fix.** Give the option or set the variable. For the rest of the help, run the script with `-h`.

## `~/...` "is missing (the shell did not expand ~: use $HOME)"

**Symptom.** `✗ ~/path is missing (the shell did not expand ~: use $HOME)`.

**Cause.** The shell passed a literal `~`. zsh expands `~` only at the start of a word, so `make writer-check ACKS_FILE=~/x` hands over `~/x`. The scripts expand a leading `~/` in a file or directory option themselves, so this reaches you only through a direct caller of `need_file`.

**Fix.** Write `$HOME/...` or an absolute path.

## `status.sh --check` says "libvirt could not be listed"

**Symptom.** `✗ libvirt could not be listed (virsh net-list --all)` and exit 1.

**Cause.** libvirt is unreachable (`libvirtd` stopped, no access to `qemu:///system`), or `list`, `net-list` or `pool-list` failed. Nothing was checked, so the host is not known to be clean.

**Fix.** Run the named command by hand (`scripts/virt.sh net-list --all`), fix what it prints (start `libvirtd`, check the `libvirt` group), then run `scripts/status.sh --check` again.

## `stop.sh` or `start.sh` says "virsh domstate failed"

**Symptom.** `✗ orrery-cp1: virsh domstate failed: error: failed to connect to the hypervisor` and exit 1.

**Cause.** `virsh domstate` failed for a reason other than an undefined domain (libvirt unreachable, no access to `qemu:///system`). The node's state is unknown, so the script stops instead of treating it as off. An undefined domain ("failed to get domain") still counts as off.

**Fix.** Run `scripts/virt.sh domstate <node>` by hand, fix what it prints (start `libvirtd`, check the `libvirt` group), then run the command again.

## `cluster-up` or `machines-up` says "tofu output ... failed"

**Symptom.** After `make up`, `make cluster-up` or `ORRERY_ENV=ovh make machines-up`: `tofu output talosconfig failed; <state dir>/talosconfig is unchanged` (or `kubeconfig`), or `tofu output failed; <state dir>/endpoints.json is unchanged`, with exit 1. tofu's own error is printed just above.

**Cause.** `tofu output` could not read the output from the root's state (for example the apply before it did not finish, or the state cannot be read). Read tofu's error above the line; it names the reason.

**What is left on disk.** The named file is the previous one, byte for byte, or absent: it is written to a temp file and renamed only when `tofu output` succeeded. `cluster.sh` writes `talosconfig` before `kubeconfig`, so a `kubeconfig` failure can leave a new `talosconfig` next to the old `kubeconfig`.

**Fix.** Fix the cause tofu names, then run the step again: `make cluster-up` (both files), or `ORRERY_ENV=ovh make machines-up` (`endpoints.json`).

## `image.sh builds the image for the local KVM host and needs Linux x86_64`

*Exit code 2, from `scripts/image.sh`.*

`image.sh` makes the disk image the local libvirt VMs boot, so it runs only on an x86-64 Linux host (`uname -s` is `Linux`, `uname -m` is `x86_64`). The message names what it found (for example `Darwin arm64` or `Linux aarch64`). Nothing was downloaded.

- Run `make up` on the laptop, or on a Linux x86-64 machine.
- For OVHcloud use `ORRERY_ENV=ovh`: `ovh-image.sh` uploads the image and works from any host.

## `virt.sh` refuses a command

*Exit code 2, a message starting `virt.sh:`.*

- `'agent' is not an orrery- object` (for `--mode agent`): write `--mode=agent`. A value after a space counts
  as an object.
- `'60G' is not an orrery- object`, or a refused XML file path: `virt.sh` refuses sizes and file arguments by
  design. Use direct virsh, and only for `orrery-probe-*` objects (see the recipe below).
- `option '...' is not allowed before the subcommand`: only `-c qemu:///system` may come first.
- `a subcommand is required`, or `';'` in an argument: the wrapper never opens a shell.

## The probe-VM recipe

Use a throwaway VM to test a hypothesis without touching the cluster. Names must start with `orrery-probe-`.
The cluster must be up (the base volume and `orrery-net` exist). Direct virsh is used because `virt.sh` refuses
sizes and XML files.

```
cd ~/Documents/projects/k8s/repo/orrery
BASE="orrery-talos-$(tr -d '[:space:]' < image/schematic.id)-$(tr -d '[:space:]' < image/talos-version)"
sg libvirt -c "virsh -c qemu:///system vol-create-as orrery-pool orrery-probe-disk 60G --format qcow2 --backing-vol ${BASE} --backing-vol-format qcow2"
scripts/virt.sh vol-info --pool=orrery-pool orrery-probe-disk
```

*Expected:* `Vol orrery-probe-disk created`, then its info. Write the domain XML (2 GiB, VNC on 127.0.0.1,
a virtio NIC on `orrery-net` with a spare MAC outside the three node MACs):

```
cat > "${HOME}/.local/state/orrery/local/probe.xml" <<'XML'
<domain type='kvm'>
  <name>orrery-probe-gfx</name>
  <memory unit='MiB'>2048</memory>
  <vcpu>2</vcpu>
  <os><type arch='x86_64' machine='pc'>hvm</type><boot dev='hd'/></os>
  <cpu mode='host-passthrough'/>
  <devices>
    <disk type='file' device='disk'>
      <driver name='qemu' type='qcow2'/>
      <source file='/var/lib/libvirt/images/orrery/orrery-probe-disk'/>
      <target dev='vda' bus='virtio'/>
    </disk>
    <interface type='network'>
      <mac address='52:54:00:0e:00:99'/>
      <source network='orrery-net'/>
      <model type='virtio'/>
    </interface>
    <graphics type='vnc' autoport='yes' listen='127.0.0.1'/>
    <video><model type='virtio'/></video>
  </devices>
</domain>
XML
sg libvirt -c "virsh -c qemu:///system create ${HOME}/.local/state/orrery/local/probe.xml"
```

*Expected:* `Domain 'orrery-probe-gfx' created from ...`. To test another disk type, change the `<disk>`
element; to test q35, change `machine='pc'`.

Check it after about 75 s:

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/virt.sh domstate orrery-probe-gfx
scripts/virt.sh net-dhcp-leases orrery-net
sg libvirt -c "virsh -c qemu:///system screenshot orrery-probe-gfx ${HOME}/.local/state/orrery/local/probe.png"
```

*Expected:* `running`, a lease for MAC `52:54:00:0e:00:99` (in the DHCP range, `.100` to `.199`), and a PNG
of the Talos dashboard. Then talosctl with the lease IP in place of `<ip>`:

```
.tools/bin/talosctl --talosconfig /dev/null version --insecure -n <ip> -e <ip>
```

Clean up, always:

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/virt.sh destroy orrery-probe-gfx
scripts/virt.sh vol-delete --pool=orrery-pool orrery-probe-disk
rm -f "${HOME}/.local/state/orrery/local/probe.xml" "${HOME}/.local/state/orrery/local/probe.png"
scripts/virt.sh list --all | grep probe
scripts/virt.sh vol-list --pool=orrery-pool | grep probe
```

*Expected:* the two greps print nothing (exit 1). A transient domain disappears on `destroy`.

## Reading Talos without a network

A node with no IP can still be read: use the console (`virt-viewer --connect qemu:///system orrery-cp1`) or a
screenshot (see [operate](operate.md); before re-login, wrap virt-viewer in `sg libvirt -c "..."`). Once a node has an IP but no config, `talosctl` needs `--insecure`,
`-n` and `-e`, and a null talosconfig:

```
.tools/bin/talosctl --talosconfig /dev/null version --insecure -n 10.231.0.11 -e 10.231.0.11
```

*Expected:* `Tag: v1.14.7` in the Server section. Without `--insecure`, a node in maintenance mode rejects
the request.

## Nodes stay NotReady: no CNI

**Symptom.** `kubectl get nodes` lists the nodes, but all stay `NotReady`; the CoreDNS Pods stay `Pending`;
`talosctl health` waits at `waiting for all k8s nodes to report ready`.

**Check.**

```
.tools/bin/kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" get nodes
.tools/bin/kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" get node orrery-cp2 -o jsonpath='{range .status.conditions[?(@.type=="Ready")]}{.reason}: {.message}{"\n"}{end}'
.tools/bin/kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" get pods -A
```

*Expected when this is the cause:* `KubeletNotReady: [container runtime network not ready: NetworkReady=false
reason:NetworkPluginNotReady message:Network plugin returns error: cni plugin not initialized ...]`, and
`coredns` `Pending` with no `cilium` Pods at all. The API server, etcd and the kubelets are fine: only the Pod
network is missing.

**Cause.** The cluster has no CNI: Flannel is deleted and kube-proxy is off, and Cilium is not installed. Either
you built with `TF_VAR_cilium_inline_enabled=false` (the by-hand lesson), or the control plane config lost its
`KubeInlineManifestConfig` `cilium` document.

**Fix.** On a by-hand cluster: install Cilium as the [record](../../records/addons-cilium.md) says. Otherwise
check that the document is there and that the render is current:

```
cd ~/Documents/projects/k8s/repo/orrery
make cilium-check
scripts/tofu.sh talos plan -detailed-exitcode
```

If Cilium Pods exist but are `CrashLoopBackOff`, read `kubectl -n kube-system logs ds/cilium -c cilium-agent`
before anything else.

## `talosctl validate`: "document kinds are only allowed on control plane machines: [KubeProxyConfig]"

**Symptom.** `talosctl validate --mode metal --config <worker config>` fails with
`the following document kinds are only allowed on control plane machines: [KubeProxyConfig]`.

**Check.** Which patch carries the document: `grep -n KubeProxyConfig talos/patches/*.yaml`.

**Cause.** In Talos v1.14 the cluster-wide Kubernetes settings (`KubeProxyConfig`, the inline manifest) belong
to the control plane only. A worker config has no Flannel document to delete either.

**Fix.** Keep both documents in `talos/patches/controlplane.yaml`, never in `common.yaml`. The tftest
`cni_none_and_kube_proxy_disabled` guards this. Do not add the old `cluster.network.cni` or `cluster.proxy`
fields next to the documents: v1.14 rejects the mix.

## `render-check` says the Cilium render is stale, or the GatewayClass is missing

**Symptom.** CI job `Add-ons` fails with `✗ talos/manifests/cilium.yaml is stale: N lines added, M removed`; or a
cluster built from the render has no `GatewayClass` named `cilium`.

**Check.**

```
cd ~/Documents/projects/k8s/repo/orrery
make cilium-check
.tools/bin/kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" get gatewayclass
```

*Expected when healthy:* `render-check` prints `is up to date`, and `cilium` is `ACCEPTED True`.

**Cause.** The values, the chart version or the Gateway API version changed without a re-render. A missing
GatewayClass has a different cause: the chart renders it only if it sees the Gateway API CRDs in the cluster,
which `helm template` never does (`gatewayAPI.gatewayClass.create: auto`).

**Fix.** `make cilium-render`, review the diff, commit. The values set `gatewayAPI.gatewayClass.create: "true"`
so that the render always holds the GatewayClass.


## `cilium connectivity test` hangs at "Waiting for deployment cilium-test-1/client to become ready"

**Symptom.** The test prints `Deploying ... service` and then waits for ever at `Waiting for deployment
cilium-test-1/client to become ready`.

**Check.**

```
.tools/bin/kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" -n cilium-test-1 get deploy
.tools/bin/kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" -n cilium-test-1 get events | grep FailedCreate | tail -1
```

*Expected when this is the cause:* every Deployment `0/1` with `0` Pods, and an event
`violates PodSecurity "baseline:latest": non-default capabilities (container "l7-lb" must not include "NET_RAW" ...)`.

**Cause.** Talos enforces the `baseline` Pod Security level on every namespace by default. The test Pods ask
for `NET_RAW` and similar, so the namespaces `cilium-test-1`, `cilium-test-ccnp1` and `cilium-test-ccnp2` must
be `privileged`.

**Fix.** Run the test with the namespace label (the tool puts it on all three namespaces it creates):

```
.tools/bin/cilium connectivity test --namespace kube-system --namespace-labels pod-security.kubernetes.io/enforce=privileged
```

If a test is already hanging, press Ctrl-C and clean up first:

`.tools/bin/cilium connectivity test --cleanup --namespace kube-system` (with `KUBECONFIG` set to the kubeconfig file under `~/.local/state/orrery/local`).

## A node's own traffic to a Pod on another node arrives as `world`

**Symptom.** `cilium connectivity test` fails only `host-entity-ingress/host-to-pod`, for a Pod on the *other* node
(2 of 721 actions). The same request works without a network policy. The real danger is wider: traffic that
the control plane starts toward a Pod (the API server calling an admission webhook or an aggregated API) would
arrive as `world`, and policies that select `kube-apiserver` or `remote-node` would never match.

**Check.** Put a `CiliumNetworkPolicy` with `ingress: - fromEntities: [host]` on a test Pod, `curl` it from the other
node's `host-netns` Pod, and watch the destination agent:

```
.tools/bin/kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg monitor -t drop -t policy-verdict
sysctl net.bridge.bridge-nf-call-iptables
.tools/bin/kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" get node orrery-cp2 -o jsonpath='{.spec.podCIDR}{"\n"}'
```

*Expected when this is the cause:* the sender's `cilium-dbg monitor` shows the SYN leaving with
`orig-ip 10.231.0.12` (the node), the receiver shows `remote ID world ... 10.231.0.1:<port> -> <pod>:8080 ... action deny`:
the source address became `10.231.0.1`, the libvirt bridge. `sysctl` prints `= 1`, and the node's `podCIDR` is
outside `10.231.0.0/16` (the old default `10.244.x.0/24`).

**Cause.** libvirt's NAT rule for `orrery-net` masquerades packets whose source is inside the network and whose
destination is outside it, and `br_netfilter` (`bridge-nf-call-iptables = 1`) runs that rule on frames that only
cross the bridge. A node's own packet to a Pod address (then `10.244.x.x`) matched it. Pod-to-Pod traffic did not:
its source is a Pod address. This is the lab's network, not Cilium.

**Fix.** Put the Pod CIDR inside the network. The network is `10.231.0.0/16` and the Pod CIDR `10.231.128.0/17`
(file `pod-cidr`), so libvirt sees node-to-Pod traffic as local and leaves it alone. Rebuild the cluster:
the Pod CIDR cannot change on a live cluster. Check with the `podCIDR` command above, then with a Pod that
uses the host network on `orrery-cp1` (the exact commands are in
[the record](../../records/addons-cilium.md#the-control-plane-check)); Hubble must show source identity
`kube-apiserver` and address `10.231.0.11`.

*Tried first, and why it was not enough:* `encryption.nodeEncryption: true` sent the workers' own traffic through
WireGuard, and the test passed. But Cilium excludes control plane nodes from node encryption by default
(`NodeEncryption: OptedOut`), so the API server's traffic to Pods stayed unencrypted, native-routed, and
masqueraded. It was removed.

## The `longhorn` user volume is not `ready`

**Symptom.** `talosctl get volumestatus u-longhorn` shows a phase other than `ready` (for example `waiting`,
or no `u-longhorn` line at all) on a node.

**Check.**

```
.tools/bin/talosctl --talosconfig "${HOME}/.local/state/orrery/local/talosconfig" -n 10.231.0.11 get disks
.tools/bin/talosctl --talosconfig "${HOME}/.local/state/orrery/local/talosconfig" -n 10.231.0.11 get volumestatus u-longhorn -o yaml
scripts/virt.sh dumpxml orrery-cp2 | grep -A3 "dev='vdb'"
```

*Expected when healthy:* `get disks` lists `vda` (the install disk) and `vdb` (43 GB); the volume is `ready` at
`/dev/vdb1`; `dumpxml` shows `<target dev='vdb' bus='virtio'/>`.

**Likely causes.** The domain has no second disk (the machines root was not applied: run the machines plan, it should
say `No changes`), or the selector `disk.dev_path == "/dev/vdb" && !system_disk` in `talos/patches/*.yaml`
matches nothing because the disk is not `vdb`. Do not widen the selector to "any other disk": the installed disk
must stay out of reach. A node built before the data disk existed needs a rebuild (`make down`, `make up`).

## A Longhorn volume is degraded

**Symptom.** `kubectl ... get volumes.longhorn.io` shows ROBUSTNESS `degraded` (fewer healthy replicas than the 2 wanted),
or `faulted`, for longer than a few minutes after a node start.

**Check.**

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n longhorn-system get volumes.longhorn.io,replicas.longhorn.io,nodes.longhorn.io
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n longhorn-system describe volumes.longhorn.io <volume>
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n longhorn-system get pods -o wide
```

**Likely causes.** A node is off or NotReady (`kubectl get nodes`; `make start`), so one replica is on a node that is
away; Longhorn rebuilds it when the node returns. With 2 replicas, a lost node leaves a rebuild target only while a third node is schedulable; with two nodes left that is the case, with one it is not, and the volume stays `degraded` until a node is back, by design. A disk is full or not schedulable
(next entry). The instance-manager Pod on a node is not Running.

**Fix.** Bring the missing node back (`make start`, or rebuild it with the machines plan), then wait: the replica
rebuilds by itself. Do not delete replicas by hand while the other one is the only good copy.

## A Longhorn disk is not schedulable

**Symptom.** `nodes.longhorn.io` shows a node with scheduling `false`, or a new volume stays `detached` with a
scheduling error in `describe`.

**Check.**

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n longhorn-system get nodes.longhorn.io <node> -o jsonpath='{range .status.diskStatus.*.conditions[*]}{.type}={.status} {.reason}{"\n"}{end}'
.tools/bin/talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n <node-ip> mounts | grep /var/mnt/longhorn
.tools/bin/talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n <node-ip> get volumestatus u-longhorn
```

*Expected when healthy:* `Ready=True` and `Schedulable=True`; a `/var/mnt/longhorn` line in `mounts`; the user volume
`ready`.

**Likely causes.** The user volume is not `ready` or not mounted (see
[the `longhorn` user volume is not `ready`](#the-longhorn-user-volume-is-not-ready)); the disk is over its
storage-minimal-available percentage; the data path in `gitops/values/longhorn.yaml` differs from the mount.

**Fix.** Repair the volume first, then wait a minute: Longhorn re-checks the disk by itself. For a full disk, delete
unused volumes and PVCs.

## `longhorn-system` stuck Terminating after `gitops-down`

**Symptom.** `make gitops-down` stops at `kubectl delete namespace longhorn-system` and, after `ORRERY_GITOPS_TIMEOUT_SECONDS`, prints
the diagnostics and `namespace longhorn-system did not finish deleting`.

**Check.**

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get namespace longhorn-system -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.message}{"\n"}{end}'
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep longhorn
```

*Recognise it by:* `NamespaceDeletionContentFailure=True` with `failed calling webhook "validator.longhorn.io"`
`... service "longhorn-admission-webhook" not found`, and the two Longhorn webhook configurations still present.
Longhorn's manager and webhook Service are gone but the webhook (failure policy `Fail`) still blocks deletes of
Longhorn's objects, which hold the finalizer `longhorn.io`.

**Cause.** The uninstall Job did not run: the `longhorn` Application lacked `pre-delete-finalizer.argocd.argoproj.io`
when root was deleted (see [the record](../../records/addons-longhorn.md)). `gitops-down` now refuses in that case,
so this means the check was bypassed.

**Fix.** *In the lab:* `make down`; the cluster is thrown away.

*Elsewhere, while Longhorn's manager still runs:* do not touch finalizers. Fix the Application's finalizers (next entry)
and let the uninstall Job run; that is the clean way, and the Job removes the webhooks and objects itself.

*Elsewhere, when the manager is gone and the namespace is Terminating* (the state above). The uninstall Job cannot be
started now: the namespace refuses new objects while Terminating, and the chart's ServiceAccount and RBAC went with the
manager. This procedure is derived from the state of the first failed run; **it was not exercised live**. Run it from the
repository root; each line is one command.

1. Delete the two Longhorn webhook configurations, which block every delete of a Longhorn object:

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig delete validatingwebhookconfiguration longhorn-webhook-validator
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig delete mutatingwebhookconfiguration longhorn-webhook-mutator
```

2. List the Longhorn objects that still hold the finalizer `longhorn.io`:

```
for r in $(kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig api-resources --namespaced --verbs=list -o name | grep '\.longhorn\.io$'); do kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n longhorn-system get "$r" -o jsonpath='{range .items[?(@.metadata.finalizers)]}{.kind}/{.metadata.name} {.metadata.finalizers}{"\n"}{end}'; done
```

The first failed run showed `BackupTarget/default`, `EngineImage/ei-...` and one `Node/<node>` per node, each with
`["longhorn.io"]`. If the list shows another finalizer name, stop and find out what it is before going on.

3. Remove `longhorn.io` from them, one command per kind (the first failed run: three kinds):

```
for o in $(kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n longhorn-system get backuptargets.longhorn.io -o name); do kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n longhorn-system patch "$o" --type=json -p '[{"op":"remove","path":"/metadata/finalizers"}]'; done
for o in $(kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n longhorn-system get engineimages.longhorn.io -o name); do kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n longhorn-system patch "$o" --type=json -p '[{"op":"remove","path":"/metadata/finalizers"}]'; done
for o in $(kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n longhorn-system get nodes.longhorn.io -o name); do kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n longhorn-system patch "$o" --type=json -p '[{"op":"remove","path":"/metadata/finalizers"}]'; done
```

This is acceptable only here: the finalizer exists so that Longhorn's manager can clean up before the object goes, and
that manager is gone, so nothing will ever process it. While the manager runs, removing it skips that cleanup.

4. Wait for the namespace to go (it ends with `NotFound`):

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get namespace longhorn-system
```

5. Delete the `*.longhorn.io` CRDs (the chart keeps them):

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get crd -o name | grep '\.longhorn\.io$' | xargs kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig delete
```

6. The replica data stays on each node's data path, `/var/mnt/longhorn`, and must be wiped before the disk is reused
by a new Longhorn. `talosctl wipe disk` does not apply (it refuses a disk used as a volume), and no other wipe command
for a mounted user volume is confirmed here, so none is given. The data disk's layout is in
[build, the data disk](build.md#7-the-data-disk-one-per-node-for-longhorn) and
[the data disk record](../../records/data-disk.md); in the lab the disks go away with `make down`.

## Root is `OutOfSync` right after an app gains a pre-delete finalizer

**Symptom.** In the Argo CD controller log, `root` goes `Synced` to `OutOfSync` (reason `ResourceUpdated`) a moment after
the controller adds `pre-delete-finalizer.argocd.argoproj.io` to a child Application, and then the finalizers
disappear again. `gitops-down` says `Longhorn's uninstall hook is not armed`.

**Check.**

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd get applications -o custom-columns=NAME:.metadata.name,FIN:.metadata.finalizers
```

**Cause.** The controller adds the finalizers to the child; root re-applies the child's manifest and strips every
finalizer the manifest does not list.

**Fix.** The child's template lists all three finalizers (`resources-finalizer.argocd.argoproj.io`,
`pre-delete-finalizer.argocd.argoproj.io`, `pre-delete-finalizer.argocd.argoproj.io/cleanup`), as
`gitops/apps/templates/longhorn.yaml` does. Any add-on with a Helm `pre-delete` hook needs the same. After fixing the
file, push and wait for root to sync (`make gitops-status`).

## A kubectl call fails: `Unable to connect to the server: ... Client.Timeout exceeded`

**Symptom.** A script stops with `Unable to connect to the server: net/http: request canceled (Client.Timeout exceeded while awaiting headers)`, or `context deadline exceeded`, from a `kubectl` it ran. A wait (`nodes.sh`, `upgrade.sh`, `etcd.sh`, `cluster.sh`) keeps saying "not yet" until its own timeout.

**Cause.** Every short kubectl call has a 30 s request timeout (`KC`, docs/operations/scripts.md, kubectl): the API server did not answer in time. The control plane is down or overloaded, the VPN or the load balancer is not routing, or the kubeconfig names an address that is no longer the cluster's.

**Fix.** Check the API directly: `kubectl --kubeconfig <state dir>/kubeconfig --request-timeout=60s get --raw /readyz`. If it answers slowly, wait and run the script again (the scripts that changed something resume; see its message). If it does not answer, see "`make up` stops with did not answer /readyz" below, and `talosctl health`. A verb that waits (`wait`, `rollout status`, `drain`) has no request timeout; it stops at its own `--timeout`.

## `make up` stops with "did not answer /readyz" or "not Ready"

**Symptom.** `make up` (or `make cluster-up`) ends with `the API server did not answer /readyz within 300s`,
`only N of 3 nodes registered` or `nodes not Ready`, followed by the node list and the last lines of `talosctl health`.
(Before the fix, `make up` printed `✓ the cluster is up` about 85 s before the API answered, and `kubectl` said
`connection refused` on `10.231.0.11:6443`.)

**Check.**

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get --raw /readyz
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get nodes
talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n 10.231.0.11 -e 10.231.0.11 health --wait-timeout 10s
```

**Cause.** The Talos configuration is applied before the control plane is ready; a normal boot takes about 130 s from
`tofu apply (talos)` to three Ready nodes. A timeout means a node did not boot or cannot reach the others.

**Fix.** `make cluster-up` waits for `/readyz`, then for every node of `nodes.json` to be registered and Ready, up to
`ORRERY_READY_TIMEOUT_SECONDS` seconds (default 300). A `✓ the cluster is up` therefore means usable. On a slow host, raise the
timeout and run `make cluster-up` again (tofu has nothing to change; only the wait repeats). If `talosctl health` names a
node, see "a node's logs are missing" in `debug.md` and the VM console (`virsh console`).

These timeouts (and the same for `the Talos services`, `ORRERY_SERVICES_TIMEOUT_SECONDS`) end the script with exit 124, not 1: a wait that ran out of time. The same holds for `timed out after Ns waiting until ...` in `etcd.sh`, `nodes.sh` and `upgrade.sh` (raise `ORRERY_NODE_TIMEOUT_SECONDS` or `ORRERY_UPGRADE_TIMEOUT_SECONDS`, or find what the wait is for).

## `kubectl apply` of a Pod fails: `serviceaccount "default" not found`

**Symptom.** A Pod created right after its namespace is rejected with `error looking up service account
<namespace>/default: serviceaccount "default" not found`.

**Cause.** The controller manager creates the `default` ServiceAccount a moment after the namespace exists.

**Fix.** Wait a few seconds (or `kubectl -n <namespace> get serviceaccount default`) and apply again.


## `monitoring` stays Degraded: storage class "longhorn" does not exist

**Symptom.** `make gitops-up` ends `gitops.sh: not Synced and Healthy after 1200s:` with `monitoring (Synced/Degraded)` and everything else Healthy. In `monitoring`
there is no `prometheus-...-0` Pod; `kubectl -n monitoring get prometheus` shows `RECONCILED False`.

**Check.** `kubectl -n monitoring get prometheus -o jsonpath='{.items[0].status.conditions}'` says `storage class "longhorn" does not exist`; the operator's log
(`kubectl -n monitoring logs deploy/monitoring-kube-prometheus-operator`) has the same `sync ... failed` line. `kubectl get sc` now lists `longhorn`.

**Cause.** Argo CD's `argoproj.io_Application` health check was missing. Without it every Application counts as Healthy the moment it exists, so root's
sync waves only ordered the creation of the Applications, not their start: `monitoring` synced while Longhorn was still installing, the operator synced the Prometheus
object before the `longhorn` StorageClass existed, and it does not retry once the class appears. Argo CD 3 dropped that check from its defaults.

**Fix (in the repository since `fix/wave-health`).** `gitops/values/argocd.yaml` sets `configs.cm."resource.customizations.health.argoproj.io_Application"` (the Lua from the Argo CD
documentation), and every Application has an `argocd.argoproj.io/sync-wave` annotation: `coredns` -2, `longhorn` -1, the rest 0, `monitors` 1. Root now waits for each wave to be Healthy before it creates the next.
`scripts/check/render.sh` fails when the rendered `argocd-cm` lacks the check. Measured on a fresh cluster: `longhorn` Healthy at 01:14:34, the wave-0 Applications created at 01:14:34 and 01:14:35, `monitors` created at 01:17:49 as `loki`, the last of wave 0, turned Healthy.

**On an older revision (workaround).** `kubectl -n monitoring rollout restart deploy/monitoring-kube-prometheus-operator`; the StatefulSet is created within a minute and the Application turns Healthy. Then `make gitops-up` again
(it is idempotent) ends with `✓ every Application is Synced and Healthy`.

## `make gitops-lint` passes but says `0 resource found`

**Symptom.** Every `✓` line of `make gitops-lint` ends `Summary: 0 resource found in 0 file - Valid: 0, Invalid: 0, Errors: 0, Skipped: 0`, and nothing is validated.

**Cause.** kubeconform reads only files ending `.yaml`, `.yml` or `.json`. A temp file made with a bare `mktemp` has no suffix, so kubeconform ignores it and exits 0. (Feeding it a large render on stdin is no fix: measured on the same render, stdin gave `Errors: 1` and a file path gave `Errors: 0`.)

**Fix.** The script's temp files are `mktemp --suffix=.yaml`, and `step_check` fails when kubeconform found fewer resources than the step's floor or prints no summary. The floors are `FLOOR_APPS`, `FLOOR_DIRS`, `FLOOR_RENDER` and the other `FLOOR_` names in `scripts/check/gitops-lint.sh`. After a deliberate change in the number of resources, read the real counts from the `✓` lines of `make gitops-lint` and set the floors to them.

## `make gitops-lint` fails with `failed downloading schema`

**Symptom.** Lines `... failed validation: failed downloading schema at https://raw.githubusercontent.com/...`, and the summary says `Invalid: 0` with some
`Errors`. The kinds differ from run to run.

**Cause.** The network, not the manifests: kubeconform fetches a schema for each kind and does not ask twice. The check asks again, 3 times in all.

**Fix.** Run it again; the schemas that came are in `.tools/kubeconform-cache`. On GitHub: rerun the failed job. If it is always the same kind, its
schema does not exist at that address: a new kind or a new Kubernetes version.

## `make gitops-lint` or `addons-verify` says `download failed from <url> after 3 tries`, or `not checked, the chart render failed`

**Symptom.** A line such as `addons.sh: argo-cd 10.20.2: download failed from https://argoproj.github.io/argo-helm after 3 tries`, then `✗ every chart-backed Application (locked archive, valueFiles)` and one `✗ <group>: not checked, the chart render failed (see above)` line for each check that reads the render (velero, rendered charts, memory and CPU requests, collector configs and, for ovh, `ovh: render checks`, whose other checks still run). The run fails.

**Cause.** The `helm pull` of a locked chart failed on every try (a reset connection, a DNS error, the repository down). Each pull is tried 3 times, 120 s each, with a pause of 10 s then 20 s, and a `⚠ helm pull <chart> failed (exit N), attempt 2 of 3` line per retry. The `not checked` lines are not new failures: the render the checks read does not exist, so they say so once instead of one `found nothing` line per item.

**Fix.** Read the `⚠` lines and the first `✗`: they name the chart and the repository. Check the network (`curl -sI <url>/index.yaml`), then run `make gitops-lint` again; a single dropped connection is usually retried away by itself. A chart that is gone (`not found`, `404`) is a changed `targetRevision`: see the lock and `make addons-verify`.

## A fresh build has no DNS: Argo CD cannot reach the repository

**Symptom.** `make gitops-up` stops with `✗ no ready kube-dns endpoint 120s after applying gitops/coredns`, or Argo CD's `repo-server` logs `Unable to resolve` / `no such host` for `github.com` and no Application ever syncs, on a cluster just built by `make up`.

**Cause.** Talos no longer creates CoreDNS (`KubeCoreDNSConfig` `enabled: false`), and Argo CD needs DNS to fetch the repository that holds CoreDNS. `gitops-up` breaks the loop by applying `gitops/coredns/` itself when the Deployment is missing.

**Check.**

```
K=~/.local/state/orrery/local/kubeconfig
kubectl --kubeconfig "$K" -n kube-system get deployment,pods -l k8s-app=kube-dns -o wide
kubectl --kubeconfig "$K" -n kube-system get endpointslices -l kubernetes.io/service-name=kube-dns
kubectl --kubeconfig "$K" -n kube-system describe pods -l k8s-app=kube-dns | tail -20
```

**Fix.** Pods `Pending`: the nodes are not Ready or Cilium is not up (see [Nodes stay NotReady: no CNI](#nodes-stay-notready-no-cni)); fix that and run `make gitops-up` again (it keeps what exists). Pods `ImagePullBackOff`: the nodes cannot reach `registry.k8s.io`. If the Deployment exists and is Ready, the cause is elsewhere: see the next entry.

## `make gitops-up` times out, or `gitops-down` leaves Applications

**Symptom.** `gitops.sh: not Synced and Healthy after 1200s:` followed by lines like `cilium-config (OutOfSync/Missing)`, or
`gitops-down` prints `Applications still there`.

**Check.**

```
make gitops-status
kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" -n argocd describe application <name>
kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" -n argocd logs deploy/argocd-repo-server --tail=30
```

**Likely causes.**

- `Unable to resolve` or `authentication required` in the repo-server log: the deploy key is not on the repository
  (see [setup](setup.md#5-the-argo-cd-deploy-key)), or the branch named by `REVISION` is not pushed.
- `sha256 differs from the lock` before anything is applied: the chart archive changed upstream or the lock line is
  wrong; find out why (do not edit the lock to pass).
- `app is not allowed in project` or `destination ... not permitted`: a new Application needs its namespace or source
  added to the `platform` project in `gitops/apps/templates/projects.yaml`.
- `(missing/missing)`: the Application does not exist yet, because the root has not synced; check the `root` line.
- A slow first install: Longhorn's start and the image pulls can take about 13 minutes on a fresh cluster, and the wait allows 20. If it still times out, run `make gitops-up` again (it keeps the Secrets).
- `gitops-down`: a child Application waits on its finalizer while its resources delete. Look at its events; do not
  remove the finalizer by hand unless you have checked what it would leave behind.

## `unknown UI: <name>; the names are: ...`, or `a subcommand is needed`, or `list takes no arguments`

**Symptom.** `make ui-open UI=grafan` (or `scripts/ui.sh` by hand) exits 2 with one of these lines and nothing started.

**Check.** `make ui-list` prints the valid names (grafana prometheus alertmanager argocd hubble longhorn loki tempo).

**Cause.** A misspelled name in `UI=`, a name separated by commas instead of spaces, or, when `scripts/ui.sh` runs by hand, no subcommand
(`open` or `list`), an unknown one, or extra words after `list`.

**Fix.** Spell the names as in the table of [uis.md](uis.md), separated by spaces: `make ui-open UI="grafana prometheus"`.

## `ORRERY_UI_READY_SECONDS must be a positive integer`

**Symptom.** `make ui-open` exits 2 with this line before any forward starts.

**Check.** `printenv ORRERY_UI_READY_SECONDS`.

**Cause.** The variable is set to something that is not a whole number of 1 or more (empty is fine: the default is 20).

**Fix.** `unset ORRERY_UI_READY_SECONDS`, or set it to a number such as `60` for a slow machine.

## `ss could not list the listening ports`

**Symptom.** `make ui-open` or `make ui-list` stops with `✗ ss could not list the listening ports`.

**Check.** `ss -ltnpH 'sport = :3000'` by hand: the error it prints is the cause.

**Cause.** `ss` (the `iproute2` package) is broken, or the sandbox or container you run in forbids reading the socket table.

**Fix.** Run the command in your normal terminal, or install `iproute2`. Without the port table the script cannot tell a free port from a busy one, so it does not guess.

## A UI port is in use, or a port-forward keeps restarting, or a UI never answers

**Symptom.** `make ui-open` prints one of:

- `✗ <name>: port <p> is in use by <process> (pid <n>)`
- `⚠ <name>: the port-forward stopped; restarting`, then `✗ <name>: the port-forward keeps stopping (3 restarts in 60 s)`
- `✗ <name>: never answered within 20 s; last output: ...`
- `⏳ <name>: the pod is still starting; waiting up to 10 min`, then `✗ <name>: pod/<pod> was not Ready in 10 min: kubectl -n <namespace> describe pod/<pod>`
- `✗ the kubeconfig is missing (...)`

**Check.**

```
cd ~/Documents/projects/k8s/repo/orrery
make ui-list
```

shows what holds each port. For a forward that stops or never answers, add `V=1` (`make ui-open UI=grafana V=1`) to see the kubectl command, and run
`make status` for the cluster.

**Cause and fix.**

- *In use.* Something else listens on that port (another program, or a port-forward of a different Service). Stop it, or
  give up that UI. A port-forward of the same Service, ports and kubeconfig is reused and is not an error; the kubeconfig is compared as the text of its path, so one started with a symlink or a relative path to the same file counts as in use: stop it and run `make ui-open` again.
- *Keeps restarting.* The Pod behind the Service restarts or is not Ready (`kubectl -n <namespace> get pods`), or the node is stopped. Fix the Pod
  (see [operate.md](operate.md#argo-cd-the-ui-and-the-applications) and [debug.md](debug.md)) and run `make ui-open` again.
- *Never answers.* The Service has no ready Pod yet (just after `make start` or `make gitops-up`), or the UI is slow: wait, then run again; a slower machine can set
  `ORRERY_UI_READY_SECONDS=60`. The last output line is kubectl's own (for example `unable to forward port because pod is not running`).
- *The pod is still starting* (`⏳`). Just after `make start` the Pod behind the Service is Pending (its Longhorn volume attaching, about 8 minutes). `make ui-open` waits up to 10 minutes for it (`kubectl wait`), then forwards, and does not count that against the restart limit. The `✗` after 10 minutes names the Pod: run the `kubectl ... describe` it prints (read-only), and see [A post-check fails](#a-post-check-fails) for the Pods check of `make status`.
- *The wait ends with a `✗` and a few lines of `kubectl wait`'s own output.* Those lines (the last 5 of its log) say what it saw, for example `timed out waiting for the condition`. The wait looks only at Pods that are not Failed or Succeeded; the read-only `describe` line it prints names the Pod to look at.
- *`✗ <name>: the pod is not running and the Service <svc> has no selector to wait on`.* The Service selects no Pods (it has no `spec.selector`), so there is nothing to wait for; `kubectl -n <namespace> get svc <svc> -o yaml` shows it. A hand-made Service or a chart that changed needs fixing, not waiting.
- *`✗ <name>: no pod with <selector> was Ready in 10 min`.* No non-failed Pod carries the Service's labels (the chart or Argo CD has not made it: `make gitops-status`), or the wait ended at once because kubectl found none: `kubectl -n <namespace> get pods -l <selector>`.
- *The forward stops again right after the wait.* The wait ended well but the same failure followed before the UI answered, so it counts as a restart like any other: 3 restarts in 60 s end in `✗ ... keeps stopping`. Look at the Pod (`describe`) rather than running `make ui-open` again.
- *A Pod that is Running but not Ready.* `kubectl port-forward` accepts a Running Pod, so the forward starts and the UI never answers: `✗ <name>: never answered within 20 s`. There is no `⏳` wait for it, because the forward did not fail. Check the Pod's readiness: `kubectl -n <namespace> get pods` (READY `0/1`) and `describe pod` (a failing readiness probe, a container still starting), then run `make ui-open` again.
- *No kubeconfig.* The cluster is not built or this is the wrong `ORRERY_ENV`: `make status`, then `make cluster-up`.

## A Prometheus target is down

**Symptom.** In http://127.0.0.1:9090/targets (see [operate](operate.md#monitoring-grafana-prometheus-and-alertmanager)) a
target is `DOWN`, or the alerts `TargetDown` or `KubeControllerManagerDown`, `KubeSchedulerDown`, `etcdInsufficientMembers` fire.

**Check.** The error column says what failed. Then, by job:

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n kube-system get endpoints | grep monitoring
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring get podmonitors,servicemonitors
```

**Likely causes.**

- *Controller manager or scheduler: `connection refused` on 10257 or 10259.* Talos starts them bound to 127.0.0.1. The
  binds are `extraArgs: bind-address: 0.0.0.0` in the `KubeControllerManagerConfig` and `KubeSchedulerConfig` documents
  of `talos/patches/controlplane.yaml`; a node built before they were added needs the config applied again (`make cluster-up`,
  which asks you to confirm the plan). Check what the Pod runs:
  `kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n kube-system get pod -l k8s-app=kube-controller-manager -o yaml | grep bind-address` (`--bind-address=0.0.0.0`).
- *Controller manager or scheduler: no targets at all.* The Service `monitoring-kube-prometheus-kube-controller-manager` (or
  `-kube-scheduler`) in `kube-system` has no Endpoints, because its selector (`k8s-app: kube-controller-manager`, `k8s-app: kube-scheduler`,
  in `gitops/values/monitoring.yaml`) matches no Pod. Compare with the Pod labels:
  `kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n kube-system get pods --show-labels | grep kube-`.
- *etcd: `connection refused` on 2381, or no `kube-etcd` job.* etcd is a Talos service, not a Pod. It is scraped by the static
  job `kube-etcd` (`prometheus.prometheusSpec.additionalScrapeConfigs` in `gitops/values/monitoring.yaml`), not by the chart's
  Service: see [etcd has no target under Argo CD](#etcd-has-no-target-under-argo-cd). The address must be the control plane IP in
  `nodes.json` (a bats test checks that). The listener is `cluster.etcd.extraArgs: listen-metrics-urls: http://0.0.0.0:2381` in
  `talos/patches/controlplane.yaml`. Check from the node: `talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n 10.231.0.11 get service etcd`.
- *Longhorn: `connection timed out` or `context deadline exceeded` on port 9500.* Longhorn's own NetworkPolicy: see
  [the Longhorn NetworkPolicy denies Prometheus](#the-longhorn-networkpolicy-denies-prometheus).
- *Cilium, Hubble or Longhorn missing.* The `monitors` Application did not sync; see the next entry. The Cilium ports are the
  named container ports `prometheus` and `hubble-metrics` of the agent, `prometheus` of the operator; Longhorn is the port
  `manager` of the Service `longhorn-backend`.
- *Everything is down.* Prometheus itself is not running: `kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring describe pod prometheus-monitoring-kube-prometheus-prometheus-0`
  (an unbound PVC means Longhorn is unhealthy: see [a degraded volume](#a-longhorn-volume-is-degraded)).

## An Application is stuck OutOfSync

**Symptom.** `make gitops-status` shows `OutOfSync` for an Application (the usual ones: `monitoring`, `monitors`), or
`make gitops-up` ends with `monitoring (OutOfSync/Healthy)`.

**Check.** The status says what differs and why the last sync failed:

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd get application monitoring -o yaml
```

Read `status.conditions` (the error text), `status.operationState.message` and `.syncResult.resources` (the objects that
failed), and `status.resources[]` where `status` is `OutOfSync`.

**Likely causes.**

- *`metadata.annotations: Too long` on a CRD.* The Application lost `ServerSideApply=true`
  (`spec.syncPolicy.syncOptions` in `gitops/apps/templates/monitoring.yaml`); the chart's CRDs are too large for client-side apply.
- *`monitors`: `no matches for kind "PodMonitor"`.* The CRDs come with `monitoring` and are not there yet. The Application
  retries by itself (30 s, doubling, up to 10 times); if it gave up, sync it again after `monitoring` is Healthy:
  `kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd patch application monitors --type merge -p '{"operation":{"sync":{}}}'`.
- *A field the controller or the cluster rewrites* (a webhook's `caBundle`, a defaulted field) shows as a permanent diff.
  The fix is `ignoreDifferences` for that field in the Application, with a comment saying why, not a manual edit.
- *`secret "grafana-admin" not found`, Grafana in `CreateContainerConfigError`.* External Secrets makes the Secret from OpenBao, once
  `make gitops-up` has written the value: `kubectl -n monitoring describe externalsecret grafana-admin`, then run `make gitops-up`.
- *Not allowed by the project.* `app is not allowed in project` or `destination ... not permitted`: the source repository or the
  namespace is missing from `platform` in `gitops/apps/templates/projects.yaml`.

## The `monitoring` sync loops on the `admission-create` hook Job

**Symptom.** `monitoring` stays `OutOfSync` / `Progressing`; `status.operationState.message` says `waiting for completion of hook
batch/Job/monitoring-kube-prometheus-admission-create` or `Resource batch/Job/... is missing, it might have been deleted by a
hook delete policy`; a new `admission-create` Pod appears every few minutes; there is no Prometheus Pod and no PVC.

**Cause.** The chart's admission webhook comes with a Job (a Helm pre-install hook, deleted when it succeeds). Argo CD
sometimes sees the Job as missing before it saw it finish, fails the sync and retries, so the Prometheus resources are never applied.

**Fix.** The webhook is off in `gitops/values/monitoring.yaml` (`prometheusOperator.admissionWebhooks.enabled: false`, and
`tls.enabled: false`, see the next entry). If an old stuck operation remains after the fix is on the branch:

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd patch application monitoring --type=merge -p '{"operation":null}'
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd annotate application monitoring argocd.argoproj.io/refresh=hard --overwrite
```

If it still waits (it did once, on `waiting for healthy state of /Namespace/monitoring`), `make gitops-down`, `make down` and start
again: the teardown works with a half-synced `monitoring`.

## Argo CD cannot render `monitoring`: `prometheusOperator.tls.enabled is true`

**Symptom.** `status.conditions` of `monitoring` says `Failed to load target state ... prometheusOperator.tls.enabled is true, but neither
the certgen job ... nor cert-manager ... is enabled to create the TLS secret`.

**Cause.** With the admission webhook off, nothing makes the operator's TLS Secret, and the chart refuses to render.

**Fix.** `prometheusOperator.tls.enabled: false` next to `admissionWebhooks.enabled: false` in `gitops/values/monitoring.yaml`.
`make gitops-lint` finds this before a sync (see [the render check](#the-render-check-catches-value-and-chart-mismatches)).

## A Pod is `OOMKilled` after the memory limits were set

**Symptom.** A container restarts (`CrashLoopBackOff`, or restarts rising) after the C-0271 change, in any namespace.

**Check.**

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name} {range .status.containerStatuses[*]}{.name} {.lastState.terminated.reason}{"; "}{end}{"\n"}{end}' | grep OOMKilled
```

*Expected when it is this:* a line such as `monitoring/monitoring-grafana-5d9c7b8f4-x7k2p grafana OOMKilled;`.

**Cause.** The container's limit (peak x 1.5, or x 2 for stores and caches, rounded up to 64 MiB) is below a peak the 19 h of history did not contain.

**Fix.** Measure the new peak ([operate.md](operate.md#memory-limits-how-they-were-set-and-how-to-re-measure)), set the limit to peak x 1.5 (x 2 for a store or cache) rounded up to 64 MiB, and raise the request with it if the limit would end below it. Push; Argo CD restarts the Pod. Check: no `OOMKilled` in the next hour.

## Grafana is `CrashLoopBackOff` with `OOMKilled`

**Symptom.** `kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring get pods` shows the Grafana Pod `2/3` and restarting.

**Check.**

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring get pod -l app.kubernetes.io/name=grafana -o jsonpath='{range .items[0].status.containerStatuses[*]}{.name} {.lastState.terminated.reason} {.lastState.terminated.exitCode}{"\n"}{end}'
```

*Expected when it is this:* `grafana OOMKilled 137`.

**Cause.** The chart's example limit (256Mi) is too small while Grafana 13 starts (it installs its default plugins). In the real
run the working set peaked at 391 MiB.

**Fix.** `grafana.resources` in `gitops/values/monitoring.yaml` (request 768Mi, limit 1056Mi); push, and Argo CD restarts it.

## etcd has no target under Argo CD

**Symptom.** No `kube-etcd` job in http://127.0.0.1:9090/targets, and the Service `monitoring-kube-prometheus-kube-etcd` in `kube-system`
has no endpoints. `status.conditions` of `monitoring` has `ExcludedResourceWarning Resource /Endpoints monitoring-kube-prometheus-kube-etcd is excluded in the settings`.

**Cause.** etcd is not a Pod, so the chart makes a Service plus an Endpoints object at the control plane IP. Argo CD excludes
`Endpoints` (and `EndpointSlice`) from sync by default, so the Service never gets an address.

**Fix.** The chart's etcd part is off (`kubeEtcd.enabled: false`) and a static scrape job `kube-etcd` points at `<control plane IP>:2381`
(`additionalScrapeConfigs`). Check: `kube-etcd` is `up` in the targets page.

## The Longhorn NetworkPolicy denies Prometheus

**Symptom.** The `longhorn-backend` targets are `DOWN` with `connection timed out` or `context deadline exceeded` on port 9500, while
port 9502 answers.

**Check.** Cilium says why (the agent Pod on the node of the Longhorn manager; the first line names the policy drop):

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n kube-system get pod -l k8s-app=cilium -o wide
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n kube-system exec <cilium Pod on that node> -c cilium-agent -- timeout 12 cilium-dbg monitor --type drop
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n longhorn-system get networkpolicy
```

*Expected when it is this:* `drop (Policy denied) ... 10.231.128.114 -> 10.231.129.137:9500 tcp SYN`.

**Cause.** Longhorn 1.13 ships NetworkPolicies that let only its own components reach `app=longhorn-manager`.

**Fix.** `gitops/monitors/longhorn-metrics-policy.yaml` opens port 9500 to the Prometheus Pods of namespace `monitoring` (policies add up).
Check the label of your Prometheus Pod matches (`app.kubernetes.io/name=prometheus`).

## A Longhorn PV remains after root is deleted

**Symptom.** `make gitops-down` stops after the root Application is gone with `PersistentVolumes provided by Longhorn remain after root was
deleted`, listing each PV (name, claim, phase, finalizers).

**Cause.** An Application that uses a volume (Prometheus) was not fully deleted before Longhorn's uninstall Job ran, or a PVC was
made by hand. Without Longhorn running, nothing can release the volume, and the namespaces would hang `Terminating`.
The order is: Longhorn is sync wave -1, so root's delete removes every other Application except `coredns` (wave -2) first; Prometheus's StatefulSet deletes its
PVC (`persistentVolumeClaimRetentionPolicy`).

**Fix.** Look first, then decide:

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get pv
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get pvc -A
```

Delete your own PVCs (the PV follows), wait until `get pv` shows no Longhorn PV, then run `make gitops-down` again. If Longhorn is already
gone and a PV is stuck `Released` or `Terminating`, the cluster is being torn down anyway: `make down` removes it. Do not edit finalizers
before you have read what they belong to.

## The render check catches value and chart mismatches

`make gitops-lint` renders every chart-backed Application the way Argo CD does, before anything is synced: it pulls the chart archive
named in `addons/charts.lock` (a changed archive stops it), runs `helm template` with the Application's release name, namespace and
valueFiles, and checks the result with `kubeconform -strict`. A value the chart rejects (the TLS error above) fails here as
`addons: helm template of monitoring (...) failed` with Helm's own message. What it cannot see: anything the cluster decides (policies,
Argo CD's exclusions, webhooks, memory). Run it before every push that touches `gitops/`:

```
cd ~/Documents/projects/k8s/repo/orrery
make gitops-lint
```

To see one render yourself: `scripts/addons.sh render-apps | less`.

## `helm template` of `gitops/apps` fails with `repoURL is not set`

**Cause.** The apps chart takes the repository URL from a value, because the URL has the owner's login in it and is never
committed. The root Application sets it; a plain render does not.

**Fix.** Render with a placeholder: `helm template apps gitops/apps --set repoURL=https://example.invalid/repo.git`
(this is what `make gitops-lint` does).

## `make gitops-up` fails: `Apply failed with 3 conflicts: conflicts with "argocd-server"`

**Symptom.** After `appproject.argoproj.io/platform serverside-applied`:

```
error: Apply failed with 3 conflicts: conflicts with "argocd-server" using argoproj.io/v1alpha1:
- .spec.clusterResourceWhitelist
- .spec.destinations
- .spec.sourceRepos
```

**Evidence.**

```
kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" get appproject default -n argocd --show-managed-fields -o yaml
```

*Expected when it fails:* in `managedFields`, one entry with `manager: argocd-server`, `operation: Update`, owning the spec
fields. No `orrery-gitops` entry.

**Cause.** argocd-server creates the `default` project when it starts (everything allowed: `*`) and owns its spec. The
restricted `default` in `gitops/apps/templates/projects.yaml` is a server-side apply from another manager, which
conflicts.

**Fix.** Already in the script: the AppProjects apply (and only that one) uses `--force-conflicts`, so `orrery-gitops` takes
`default` over. Run `make gitops-up` again; it is safe to repeat.

## make gitops-down times out: Applications stuck deleting with `lookup argocd-repo-server … i/o timeout`

**Symptom.** `make gitops-down` ends after 1202 s with `error: timed out waiting for the condition on applications/root`. `cnpg`, `kyverno` (with its pre-delete finalizers) and `root` are being deleted and `longhorn` is not yet; each shows `ComparisonError` or `DeletionError: error executing pre-delete hooks: failed to generate manifest … dns: A record lookup error: lookup argocd-repo-server on 10.96.0.10:53: dial udp 10.96.0.10:53: i/o timeout` (seen 2026-12-10).

**Check.**

```
K=~/.local/state/orrery/local/kubeconfig
kubectl --kubeconfig "$K" -n argocd get applications -o custom-columns=NAME:.metadata.name,DELETING:.metadata.deletionTimestamp,FINALIZERS:.metadata.finalizers
kubectl --kubeconfig "$K" -n kube-system get deploy,svc -l k8s-app=kube-dns
```

*Expected when it is this:* the Applications have a deletion timestamp, and there is no CoreDNS Deployment or Service.

**Cause.** Argo CD deletes root's children in reverse sync-wave order, and `coredns` was in wave 0, so it went with the other wave-0 Applications. Argo CD's application controller reaches its repo-server by Service name, so it needs cluster DNS to render manifests, including a PreDelete hook (Kyverno's, then Longhorn's uninstall). With CoreDNS gone, nothing could be rendered or deleted.

**Fix (if it happens again).** Bring DNS back, then run the teardown again:

```
kubectl --kubeconfig "$K" apply --server-side --field-manager=argocd-controller -f gitops/coredns/
make gitops-down
```

Measured on 2026-12-10: Kyverno was gone 20 s after DNS returned, then CNPG, Longhorn's uninstall, and root (6.5 min in all). `make gitops-down` finishes the rest: Argo CD, the namespaces, the CRDs and the checks. Prevention: `coredns` is sync wave -2, the lowest, so the cascade deletes it last, after Longhorn's wave -1 (tests/gitops.bats).

## `make gitops-down` hangs: the `root` Application is stuck deleting

**Symptom.** `gitops.sh: Applications still there after 1200s: root`, and `make gitops-status` shows `root` with `Unknown` / `Unknown`.

**Evidence.**

```
kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" -n argocd get application root -o json | jq '{deleted: .metadata.deletionTimestamp, finalizers: .metadata.finalizers, conditions: .status.conditions}'
kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" -n argocd get appproject
```

*Expected when stuck:* a `deletionTimestamp`, the finalizer `resources-finalizer.argocd.argoproj.io`, a condition
`DeletionError: error getting app project "platform": appproject.argoproj.io "platform" not found`, and no AppProject left.

**Cause.** The AppProjects are resources of the root, and the root itself is in the `platform` project. Deleting the root with
cascade deleted `platform` first, and Argo CD cannot finish deleting an Application whose project is gone. The AppProjects
carry `argocd.argoproj.io/sync-options: Delete=false` now, so the cascade keeps them, and `gitops.sh down` deletes them last.
A cluster stuck before that change needs the recovery below.

**Recovery.** Put the projects back; the root's finalizer then completes. From the repository root, with the SSH form of
the origin as the URL:

```
url="git@github.com:$(git remote get-url origin | sed -E 's#^.*github.com[:/]##; s#\.git$##').git"
.tools/bin/helm template root gitops/apps --show-only templates/projects.yaml --set-string "repoURL=${url}" --set-string targetRevision=main \
  | kubectl --kubeconfig "${HOME}/.local/state/orrery/local/kubeconfig" apply --server-side --force-conflicts --field-manager=orrery-gitops -f -
make gitops-down
```

## A PrometheusRule is not loaded: `LogPipelineSilent` is missing from Prometheus

**Symptom.** `kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring get prometheusrule log-pipeline` exists, but the rule group `log-pipeline` is not in
http://127.0.0.1:9090/rules (or `curl -s 127.0.0.1:9090/api/v1/rules` has no group of that name).

**Check.**

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring get prometheus -o jsonpath='{.items[0].spec.ruleSelector}{"\n"}'
```

*Expected when it is this:* a selector with `matchLabels: {release: monitoring}`. Our rules have no such label.

**Cause.** kube-prometheus-stack makes Prometheus select only rules that carry the Helm release label unless
`ruleSelectorNilUsesHelmValues` is false (the same switch as for the monitors). Found in the Task 6c run: the group was never loaded.

**Fix.** `prometheus.prometheusSpec.ruleSelectorNilUsesHelmValues: false` in `gitops/values/monitoring.yaml` (a bats test checks it); push.
`make check` validates the rules with promtool and has unit tests for them (`tests/rules/`), but only the live API shows that they are loaded.

## Argo CD's application controller is OOM-killed during a mass sync

**Symptom.** `kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd get pods` shows `argocd-application-controller-0` with several restarts in the first
minutes after `make gitops-up`; Applications flip between `Unknown` and `Progressing`.

**Check.**

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd get pod argocd-application-controller-0 -o jsonpath='{.status.containerStatuses[0].lastState.terminated.reason} {.status.containerStatuses[0].restartCount}{"\n"}'
curl -sG 127.0.0.1:3100/loki/api/v1/query_range --data-urlencode 'query={service_name="talos-kernel"} |= "Memory cgroup out of memory"' --data-urlencode limit=5
```

*Expected when it is this:* `OOMKilled 5`, and kernel lines `Memory cgroup out of memory: Killed process ... (argocd-applicat) ... anon-rss:517380kB`
(the second command needs the Loki port-forward from [operate.md](operate.md#logs-events-and-traces-loki-tempo-and-grafana)).

**Cause.** Ten Applications syncing at once push the controller over its 512Mi limit for a moment. Prometheus samples every 30 s and saw only
353 MiB, so the metric alone hid it; the kernel log, collected by the node agents, showed it.

**Fix.** `controller.resources` in `gitops/values/argocd.yaml`: request 450Mi, limit 1Gi. After the change: 0 restarts over the rest of the run.
It restarts by itself once Argo CD has synced the new value.

## `LogPipelineSilent` fires although the logs flow, or a collector alert never fires: metric names

**Symptom.** An alert expression returns nothing, or `LogPipelineSilent` fires for every node.

**Check.**

```
cd ~/Documents/projects/k8s/repo/orrery
curl -s 127.0.0.1:9090/api/v1/label/__name__/values | python3 -c 'import json,sys; print([n for n in json.load(sys.stdin)["data"] if n.startswith("otelcol_")])'
```

*Expected when it is this:* names such as `otelcol_receiver_accepted_log_records` and `otelcol_exporter_sent_log_records`, with no `_total`.

**Cause.** The collector (0.166) exposes counters without the `_total` suffix; documentation and older versions have it. A rule written from the
docs queries a series that does not exist (`unless on (node)` then reports every node as silent). The failure metrics
(`otelcol_exporter_send_failed_log_records`, `_spans`) exist only after the first failure, so an empty result for them is normal.

**Fix.** The names in `gitops/monitors/observability-rules.yaml` and in `tests/rules/observability-rules.test.yaml` are the live ones; read the
names from your cluster after a collector upgrade before touching a rule.

## Grafana has no "Trace in Tempo" button, or the Logs link finds nothing

**Symptom.** In Explore (Loki) a log line with a `trace_id` has no **Trace in Tempo** button; or the Tempo span's Logs button opens an empty result.

**Check.**

```
cd ~/Documents/projects/k8s/repo/orrery
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring logs deploy/monitoring-grafana -c grafana | grep -E 'provisioning.datasources|level=error'
curl -sG 127.0.0.1:3100/loki/api/v1/query_range --data-urlencode 'query={service_name="orrery-smoke"} | trace_id!=""' --data-urlencode limit=1
```

*Expected:* `inserting datasource from configuration` for Loki (`uid=loki`) and Tempo (`uid=tempo`) and no error; the Loki query returns a stream whose labels
include `trace_id` (Loki keeps it as structured metadata, not as an index label).

**Cause.** Either the data sources were not provisioned (`grafana.additionalDataSources` in `gitops/values/monitoring.yaml`; a literal `${...}` must be written
`$${...}` there or Grafana expands it itself), or the log has no `trace_id` (the app must send it in the OTLP log record, not only in the text).

**Fix.** Correct the values and push; Grafana re-reads the provisioning at start (`kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n monitoring rollout restart deployment/monitoring-grafana`).

## `make gitops-lint` fails: `unknown type: "filelog_x"` (or another component name)

**Symptom.** `make gitops-lint` ends with `✗ DaemonSet otel-agent-agent (otelcol-contrib 0.166.0) config is invalid:` and an `unknown type` line.

**Cause.** A receiver, processor or exporter name in `gitops/values/otel-agent.yaml` or `otel-cluster.yaml` does not exist in that collector
distribution. Since 0.149 the names are `file_log`, `tcp_log`, `k8s_attributes`, `k8s_objects`, `otlp_http`, `otlp_grpc` (the old ones are aliases that log a
warning). `tcp_log` exists only in the contrib distribution; the `k8s` distribution has no socket log receiver.

**Fix.** Use a name from the list printed after `valid values:`. The check runs the pinned release binary of the image's version
(`otelcol-contrib` or `otelcol-k8s`, `make tools` installs them), so the image version in the chart and the pin in `tools/pins.tsv` must agree.

## `make gitops-lint` fails: `extensions::file_storage: directory must exist`

**Symptom.** The validation says `directory must exist: stat /var/lib/otel-agent: no such file or directory`.

**Cause.** `validate` stats the checkpoint directory on the machine that runs it. On the node the hostPath (`DirectoryOrCreate`) creates it.

**Fix.** `create_directory: true` on the `file_storage` extension (already set). Do not create the directory on your own machine.

## A certificate is not Ready

**Symptom.** The alert `CertificateExpiringSoon` or `ClusterIssuerNotReady` fires, or `kubectl get certificate -A` shows `READY False`, or the Gateway's `https` listener has no certificate, or `make openbao-ca-reissue` stops with `the ClusterIssuer orrery-ca is not Ready`.

**Check.**

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get certificate,certificaterequest,clusterissuer -A
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n gateway-system describe certificate orrery-gateway-tls
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n cert-manager logs deploy/cert-manager --tail=30
```

**Cause and fix.**

- The issuer `orrery-ca` is not Ready. It logs in to OpenBao; `kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig describe clusterissuer orrery-ca` says why. A certificate that exists stays in use meanwhile, and cert-manager tries again by itself, at most 5 minutes apart:

  | The message holds | Cause and fix |
  |---|---|
  | `connection refused`, `no route to host`, `i/o timeout` | no active OpenBao ([its alerts](openbao.md#alerts)), or the NetworkPolicy `openbao` no longer lets cert-manager in |
  | `Code: 403`, `permission denied`, `invalid role name` | the login is missing or changed (a restored snapshot, a new store): `make openbao-ca-install` |
  | `Code: 503`, `sealed` | OpenBao is sealed: [the unseal problems](openbao.md#unseal-problems) |
  | `certificate signed by unknown authority` | OpenBao serves a certificate that the lab CA did not sign: the Certificate `openbao/openbao-tls` |

- The reissue timed out and there is no new `certificaterequest` at all: the request itself was refused. The policy `certificate-issuers` fails closed, so with Kyverno down nothing new is signed: `kubectl -n kyverno get pods`, and cert-manager's log above names the webhook. Existing certificates stay in use.
- The issuer is Ready and the signing is refused: `kubectl -n gateway-system describe certificaterequest` shows OpenBao's answer. The role or the engine changed: `make openbao-ca-install`. Then `make openbao-ca-reissue`; without it cert-manager waits an hour or more after a refusal.
- `only the namespace ... may use the issuer ...`: the policy `certificate-issuers` (`gitops/policies/`) gives each of the two issuers to one namespace. It is meant to refuse the others.
- The issuer `orrery-bootstrap-ca` is not Ready: its Secret `orrery-ca` does not exist yet (the CA Certificate is not Ready). Wait for the `gateway` Application's sync waves, or look at the controller's log.
- The first apply of an Issuer was refused (`failed calling webhook`): the cert-manager webhook had no CA bundle yet. The `gateway` Application retries; a sync after a minute fixes it.
- The CA was made again (a new install): a client that trusts the old file fails verification. Run `make ca-export` again.

## `gitops-down` fails: a webhook configuration remains

**Symptom.** The final check prints `✗ webhook configurations remain: ...` (names containing `cert-manager`, `longhorn-webhook`, `kyverno`, `cnpg`, `externalsecret-validate` or `secretstore-validate`).

**Cause.** A chart's admission webhook outlived its Service, so every later create of the resources it covers is refused.

**Fix.** Delete it by name after reading it: `kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig delete validatingwebhookconfiguration <name>` (or `mutatingwebhookconfiguration`). If the listing itself failed, the API server is unreachable: fix that first.

## The Applications `app` and `policies` are `Unknown`: `failed calling webhook`

**Symptom.** `kubectl -n argocd get applications` shows `Unknown` for `app` and `policies`; their conditions say
`ComparisonError ... failed calling webhook "ivpol.mutate.kyverno.svc-fail-finegrained-app-images"` (or `validate-policy.kyverno.svc`).

**Cause.** Kyverno's admission does not answer. Argo CD compares with a server-side dry run, which calls Kyverno's webhooks for the
app's Deployments and Job and for the policy, and they fail closed. Nothing is applied; what runs keeps running.

**Fix.** Make the admission Pods answer (`kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n kyverno get pods`). Argo CD
compares again by itself and syncs.

## An app Pod is refused

**Symptom.** Creating a Pod (or a Deployment's Pods, or `kubectl debug`) in the namespace `app` fails with `admission webhook "ivpol.validate.kyverno.svc-fail-finegrained-app-images" denied the request: Policy app-images failed: ...`. For a Deployment the message is in the ReplicaSet's events.

**Check.** Read the message after `Policy app-images`: it is one of the two rules' messages, or an error from the mutating step.

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n app describe replicaset <name>
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get imagevalidatingpolicies
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n kyverno logs deploy/kyverno-admission-controller --tail=50
```

**Cause and fix.**

- `an image outside ghcr.io/lodestar-platform/fullstack_template/ must be in the allowlist ...`: the wrong repository, or the right repository at another digest. Pin the image by digest, and add repository and digest to `allowed` in `gitops/policies/app-images.yaml` if it must run in `app`. The allowlist matches the image string exactly, as `repository@digest`.
- `... must be referenced by digest and carry a valid keyless signature ...` followed by `verification details`: a template image. The policy tries the shared signer first and then the template's own, so both are named. `no matching CertificateIdentity found, ... got "<the signer>"` is a signature from the wrong workflow or tag; `expected GithubWorkflowRepository to be ...` is the shared workflow run by another repository; `no signatures found` or `required predicate type https://sigstore.dev/cosign/sign/v1 not found` means the image is unsigned; no `@sha256:` means the tag was not rewritten (is the policy `mutateDigest` on?).
- `Policy app-images error: failed to update digest: ... MANIFEST_UNKNOWN`: from the mutating step: the tag does not exist in the registry.
- `failed calling webhook ... context deadline exceeded`: verifying took longer than the policy's 30 s (an 8.0.0 image took up to 16 s when refused, on kind). Try again; then look for slow access to ghcr.io.
- A registry or TUF error (timeouts, `dial tcp`) in the message: Kyverno cannot reach ghcr.io or the Sigstore TUF mirror from the cluster. A Rekor outage is not one of them for bundle-signed images (the proof is in the bundle).
- `failed calling webhook` on every Pod in `app`: the Kyverno admission controller is down and the policy has `failurePolicy: Fail`. Only `app` is affected. `kubectl -n kyverno get pods`, then its logs.

## The Cluster app-db is refused, or `kubectl cnpg status` shows ServiceUnavailable

**Symptom.** The `app-db` Application is OutOfSync with `admission webhook "vcluster.cnpg.io" denied the request: ... Can't use just the image sha as we can't detect upgrades`; or `kubectl cnpg status app-db -n app` prints `ServiceUnavailable` for the instances and `failed to get status by proxying to the pod`, while the Cluster is healthy.

**Cause and fix.**

- `spec.imageName` has a digest and no tag. Write `repository:tag@sha256:...` (the allowlist entry in `gitops/policies/app-images.yaml` is the same string).
- The status goes through the API server's pod proxy to port 8000, which is not a Pod: the CiliumNetworkPolicy `app-db-apiserver` must allow `kube-apiserver` to port 8000. `kubectl -n app get ciliumnetworkpolicy`.
- A client Pod cannot connect (`timeout expired`): the NetworkPolicy `app-db` admits only Pods labelled `orrery.io/db-client: "true"` (and the template's backend and migration) in `app`.
- `gitops-up` says `app-db-credentials and app-secrets in namespace app hold different database passwords`: nothing was written. Set
  `app-secrets`' `DB_PASSWORD` to the password the database has (the one in `app-db-credentials`), then run it again.

## The app is not Healthy, answers 503, or the Gateway cannot reach it

**Symptom.** `app` is Progressing; `/api/v1/health` answers 503 (`database_unreachable` or `schema_missing` at the start is normal for a minute: the database and the migration come first); `curl` through the Gateway times out; the migration Job does not complete.

**Cause and fix.**

- `kubectl -n app get pods,jobs`, then `kubectl -n app logs job/<the job named app-your-service-name-migrate-c...> -c wait-for-db` (and `-c migrate`): the Job waits for the database. `kubectl cnpg status app-db -n app --kubeconfig ~/.local/state/orrery/local/kubeconfig` must be healthy.
- A Pod missing with `denied the request` in `kubectl -n app get events`: Kyverno refused an image (see the entry on the policy `app-images`); only the images by digest of the allowlist run in `app`.
- `certificate verify failed` or `hostname ... doesn't match` in the backend log: `DB_SSLMODE: verify-full` reads the CA from `app-db-ca`; the host must be one of the server certificate's names (`app-db-rw.app.svc`). Do not weaken `DB_SSLMODE`.
- A timeout through the Gateway while the Pods are Ready: the CiliumNetworkPolicy `app-from-gateway` must exist (`kubectl -n app get ciliumnetworkpolicy`); the Gateway's Envoy is the reserved identity `ingress`, which the chart's NetworkPolicies cannot select. `make ca-export`, and the name and address in `--resolve`, are the other usual causes.
- No traces in Tempo: `app-backend-to-otlp` allows the entity `host` on 4318, and the Service `otel-agent` in `monitoring` must exist (`service.enabled` in `gitops/values/otel-agent.yaml`).
- Many 429 answers under a fast loop are the app's rate limiter, not a fault.
- The migration Job disappears after 24 h and Argo CD recreates it, running the migration again: expected until the template release with `migration.ttlSecondsAfterFinished` and `migration.jobName: checksum`.

## probe: every request fails with curl 60

**Symptom.** `make probe-run DURATION_SECONDS=N` prints `✗ HH:MM:SS 0/5 (000 ×5: curl 60 ×5)` for every second and ends with `the CA file does not match the cluster's CA (curl 60): run make ca-export`.

**Cause.** `~/.local/state/orrery/local/orrery-ca.crt` (ORRERY_ENV=ovh: `.../ovh/orrery-ca.crt`) does not hold the CA that signed the Gateway's certificate. It is from an earlier build (every install makes a new lab CA), or from before a new root or a [way back](openbao.md#way-back). `make gitops-up` now exports the CA when it ends; a file from before that change, or from a `gitops-up` that failed before its end, is stale.

**Fix.**

```
make ca-export
make probe-run DURATION_SECONDS=10
```

*Expected:* `✓ wrote 1 CA certificate (orrery OpenBao root CA (local)) to ~/.local/state/orrery/local/orrery-ca.crt`, then `✓ ... 5/5` lines.

## The probe shows ✗, or a drain blocks

**Symptom.** `make probe-run DURATION_SECONDS=N` prints `✗ HH:MM:SS 3/5 (503 ×3)` or `000`, or `kubectl drain` repeats `Cannot evict pod ... would violate the pod's disruption budget`.

**Cause and fix.**

- `000 ×N` is a timeout or no connection; the line's tail says which (`: curl 7 ×1, curl 28 ×2`): 7 connect failed (nothing answered at the address), 28 timeout (the 1 s limit), 52 empty reply, 56 receive failure (the connection broke). Look at the Gateway's address (`PROBE_ADDR`), the CA (`make ca-export`, a new one after every `gitops-up`), or a Pod of the Gateway moving. `429 ×N` is the app's rate limiter: the probe's five requests a second stay under it, so look for another client.
- `503 ×3` out of five (the `/api/v1/health` requests) means the backend reports the database unreachable: `kubectl -n app logs deploy/app-your-service-name-backend | grep Readiness`, `kubectl cnpg status app-db -n app`. After a switchover the first measurement saw 503 for 88 s although the new primary served after 4 s ([records/app-disruption.md](../../records/app-disruption.md)).
- A drain blocked on `app/app-db-N` waits for the switchover: CloudNativePG starts it when the node is cordoned; if it does not, `kubectl cnpg promote app-db <other instance> -n app`.
- A drain blocked on `longhorn-system/instance-manager-...` is Longhorn's `node-drain-policy` (`block-if-contains-last-replica`: the database volumes have one replica each). `gitops/values/longhorn.yaml` sets `allow-if-replica-is-stopped`; `kubectl -n longhorn-system get settings.longhorn.io node-drain-policy -o jsonpath='{.value}'` shows what the cluster has (a default setting applies on the first install only).

## After a drain the app answers 503 for about a minute

**Symptom.** `make probe-run` shows `✗ ... (503 ×3)` (the `/api/v1/health` requests) for much longer than the database switchover (about 7 s), and `kubectl -n app get endpoints app-db-rw` shows no address while `kubectl cnpg status app-db -n app` already shows a new primary.

**Cause and fix.** The Service selects the Pod labelled `cnpg.io/instanceRole=primary`, and only the CloudNativePG operator sets that label, with a Pod update that Kyverno's mutating webhook `ivpol.mutate.kyverno.svc-fail` (failurePolicy Fail) sees. If the operator or Kyverno's admission controller was on the drained node, the label waits for them.

- See a refused patch in the operator's log: `kubectl -n cnpg-system logs deploy/cnpg-cloudnative-pg | grep -E 'Setting primary label|while patching instance metadata'`. A line with `failed calling webhook "ivpol.mutate.kyverno.svc-fail"` and `no route to host` (or `connection refused`) is this case; the operator retries with backoff (up to about 40 s between attempts), so the label can come up to a minute after Kyverno is back.
- Check Kyverno: `kubectl -n kyverno get pods -l app.kubernetes.io/component=admission-controller -o wide` must show three Pods Ready on three different nodes; `kubectl -n kyverno get pdb` shows `kyverno-admission-controller` with `ALLOWED DISRUPTIONS 1`. And the operator: `kubectl -n cnpg-system get pods -o wide` shows two Pods, `kubectl -n cnpg-system get pdb` one PodDisruptionBudget. One Pod only means a drain (or a failed image pull on another node) took one: wait for it, or `kubectl -n kyverno describe pod`.
- Names that do not resolve for a few seconds (`000` instead of `503`, `Temporary failure in name resolution`): CoreDNS has a PodDisruptionBudget (`kubectl -n kube-system get pdb coredns`), but after a node loss two or all of its three replicas can still sit on one node.

## gitops-down fails: `webhook configurations remain: kyverno-cleanup-validating-webhook-cfg kyverno-ttl-validating-webhook-cfg`

**Symptom.** `make gitops-down` deletes everything and then ends with `✗ webhook configurations remain: validatingwebhookconfiguration.admissionregistration.k8s.io/kyverno-cleanup-validating-webhook-cfg validatingwebhookconfiguration.admissionregistration.k8s.io/kyverno-ttl-validating-webhook-cfg` and exit 1 (seen once, 2026-12-08, with the app running).

**Cause.** Kyverno's chart removes its webhook configurations in a pre-delete hook, but a controller that is still running can register them again afterwards (the cleanup controller owns these two). Once the namespace `kyverno` is gone their Service is gone too, and with `failurePolicy: Fail` an orphan would block the API calls it covers. The Kyverno uninstall documentation says to delete the leftover configurations after uninstalling ([Installation, Uninstalling Kyverno](https://kyverno.io/docs/installation/methods/#uninstalling-kyverno)); Kyverno labels all of its webhook configurations `webhook.kyverno.io/managed-by=kyverno` (confirmed live on 2026-12-08: all 10, the cleanup and ttl ones included, e.g. `kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -l webhook.kyverno.io/managed-by=kyverno -o name`). The race did not recur in the clean rerun, so `down` printed no `⚠` line.

**Fix.** `down` now deletes, after the namespaces and before its final check, every validating and mutating webhook configuration whose webhook Service namespace is one of the namespaces it just deleted, and prints `⚠ deleting the orphaned ... (created <timestamp>; ...)` for each: the timestamp shows the race. One whose Service namespace still exists is never touched. If a delete fails, the final check still fails. By hand, only on a cluster you are about to destroy: `kubectl get validatingwebhookconfigurations -l webhook.kyverno.io/managed-by=kyverno`, then `kubectl delete validatingwebhookconfiguration <name>`. `DRY_RUN=1` lists them without deleting.

## `make up NODES_FILE=` is refused: the plan replaces `libvirt_network.this`

**Symptom.** `machines.sh` prints `✗ the plan replaces or destroys libvirt_network.this while orrery-... run: stop the VMs first (make down)` and exits 1 before any apply.

**Cause.** Something changed the network's DHCP reservations (the address plan `network/hosts.json`, the subnet, the bridge). libvirt replaces the network for any such change and the running VMs lose their bridge: the first grow attempt did this and the cluster went dark (`no route to host`, 329 failed seconds, [records/0002-three-control-planes.md](../../records/0002-three-control-planes.md)).

**Fix.** Do not apply. If you meant to change the plan, `make down` first. If you only meant to add or remove a node, the nodes file must not change the plan: the reservations come from `network/hosts.json` alone, so look at what else differs (`git diff network/ machines/`).

## `kubectl` through the VIP does not answer

**Symptom.** `kubectl` against `https://10.231.0.39:6443` times out, while `https://10.231.0.11:6443` (a node's own address) answers.

**Cause.** The VIP exists only while etcd and the API server are healthy: the control planes elect its owner through etcd (Talos docs, *Virtual (shared) IP*, *Caveats*). A failover after a crash takes up to a minute; after a graceful shutdown it is almost instant. `ens3` must exist on the node: the document names it.

**Check.** `talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n 10.231.0.12 -e 10.231.0.12 get addresses | grep 10.231.0.39` on each control plane shows the holder. `talosctl` always uses the node IPs (the talosconfig's endpoints), never the VIP: it must work when the VIP does not. An old kubeconfig can still point at one node; `make cluster-up` writes the VIP.

## An etcd member is stuck after removing a node

**Symptom.** `talosctl etcd members` lists a member of a node that is gone, or `nodes.sh remove` refuses with `the etcd member orrery-cpN is unhealthy`.

**Cause.** The node was deleted or its VM removed without leaving etcd (`talosctl reset --graceful` is the step that does it), or the member's node is down.

**Fix.** Bring the node back, or, if it is gone for good and two members hold the quorum, `talosctl etcd remove-member <ID>` through a healthy control plane. Never remove a member while the other two are not both healthy.

## A node reboot causes a long outage

**Symptom.** After a reboot (or a Talos upgrade) of the node that held the database primary, `make probe-run` shows ✗ for 60 to 100 seconds, not the 5 to 10 seconds of a switchover. A bare `talosctl reboot` is the usual cause: nothing is drained first. `make nodes-reboot NODE=` and `make talos-upgrade` drain first (0 s of failures on a node without the primary, at most 10 s with it).

**Check.** `.tools/bin/talosctl --talosconfig "${HOME}/.local/state/orrery/local/talosconfig" -n <ip> get kubeletspec -o yaml | grep -A12 shutdownGracePeriod`: `shutdownGracePeriod` and `shutdownGracePeriodCriticalPods` must be `0s` and four `shutdownGracePeriodByPodPriority` tiers must be listed (0:20, 1000000000:10, 2000000000:5, 2000001000:10). During a reboot, the old primary Pod must be `Succeeded` or `Failed` before the node goes down: `kubectl -n app get pods -w`.

**Cause.** The kubelet stops Pods in groups. With the old pair (30 s, critical 10 s) Longhorn's instance manager stopped together with the database, the database's volume returned I/O errors or stalled, the primary never terminated, and the node powered off with it Running and Ready: the replica waited for the old primary's lease. The tiers in `talos/patches/kubelet.yaml` stop Longhorn after its consumers (`tests/shutdown-budget.bats` keeps the order). Other causes seen: all ready CoreDNS Pods on the rebooted node (`kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide`; the alert `CoreDNSReplicasColocated` says so after 10 minutes; fix `kubectl -n kube-system rollout restart deployment/coredns`), and the node freezing (next entry).

**Fix.** Use `make nodes-reboot NODE=<node>`. If the tiers are missing, `make up` applies `talos/patches/kubelet.yaml`. Full chain: [records/0003-upgrades.md](../../records/0003-upgrades.md).

## A node freezes under memory pressure

**Symptom.** A node stops answering for minutes (`kubectl get nodes` shows NotReady, every Pod on it fails its probes, `talosctl` times out), then recovers by itself, often after a Pod is OOM-killed (an Argo CD controller restart is typical).

**Check.** `make capacity-check`: a ✗ on "all requests fit" or a node near 100 % of its allocatable by requests. The pressure on the node: `.tools/bin/talosctl --talosconfig "${HOME}/.local/state/orrery/local/talosconfig" -n <ip> read /proc/pressure/memory` (`full avg10` above 0.10 for more than 10 s is a squeeze; the lab's normal is 0.00) and `read /proc/meminfo | grep -E 'MemAvailable|MemFree'`.

**Cause.** Memory requests that understate use (the Cilium agent asked for 0 and used 1.6 GiB; kube-apiserver asked for 512Mi and used 1.7 GiB) let the scheduler pack a node to its limit; when the page cache that holds the running binaries is squeezed, the kernel's reclaim burned about 2 of 4 cores and starved containerd, the kubelet and the Pods. Evidence: [records/0003-upgrades.md](../../records/0003-upgrades.md) and [records/0004-sizing.md](../../records/0004-sizing.md).

**Fix.** Keep requests at the p95 of the working set (the rule and the table are in [records/0003-upgrades.md](../../records/0003-upgrades.md)), the reserves in `talos/patches/kubelet.yaml` (`kubeReserved`, `systemReserved`), and run `make capacity-check` after any change. A component that cannot carry a request goes in `capacity/unrequested.tsv`. Eviction thresholds are Task 9's.

## A node runs an older Talos than the pin

**Symptom.** `make up` ends with `✗ <node> runs Talos vX, older than the pin vY (...): make talos-upgrade TO_VERSION=vY`.

**Cause.** The pinned image (`image/talos-version`) is used when a node is created; a later change of the pin does not touch a running node (`machines/main.tf` ignores it on purpose, so `make up` never replaces a disk). Nodes built with `UPGRADE_START=1` start one patch behind on purpose.

**Fix.** `make talos-upgrade TO_VERSION=<the pin>`: one node at a time, drained, the app serving. Read the version of every node: `.tools/bin/talosctl --talosconfig "${HOME}/.local/state/orrery/local/talosconfig" -n 10.231.0.11,10.231.0.12,10.231.0.13 version | grep -E 'Tag|NODE'`.

## A node is stuck unmounting EPHEMERAL during a reboot

**Symptom.** After `make nodes-reboot` or an upgrade the node never comes back; its console shows `failed to unmount "EPHEMERAL"`.

**Cause.** A `talosctl logs -k -f` stream of a static Pod (kube-apiserver) keeps the Pod's log file open in Talos's init, so the volume stays busy ([records/0003-upgrades.md](../../records/0003-upgrades.md)).

**Fix.** Reset the machine: `scripts/virt.sh reset orrery-cp<N>`. It is a power reset; check afterwards that the node is Ready and every etcd member answers (`make status`).

**Prevent.** Stream no `-k` logs across a reboot. Read kubelet and etcd with `talosctl logs kubelet` or `etcd` without `-k`, or from Loki.

## The L2 handoff fails: `the L2 lease ... is still held by <node>`

**Symptom.** `make nodes-reboot`, `make talos-upgrade` or `nodes.sh remove` stops before the drain with ✗ naming a lease `cilium-l2announce-...` still held by the node.

**Meaning.** The node was labelled `orrery.lab/maintenance`, and no other node took over the Gateway's address within `ORRERY_L2_TIMEOUT_SECONDS` (30 s). Nothing was drained. The script exits 124 (a wait ran out of time), not 1.

**Check.** The leases: `kubectl -n kube-system get leases -o custom-columns=N:.metadata.name,H:.spec.holderIdentity | grep cilium-l2announce`. The policy: `kubectl get ciliuml2announcementpolicy orrery-l2 -o yaml`; its `nodeSelector` must select the control planes and exclude only `orrery.lab/maintenance`. Another node must be Ready and run a Cilium agent.

**Fix.** Correct the policy (it is in `gitops/cilium-config/l2-policy.yaml`) and re-run. Clear a left label: `kubectl label node <node> orrery.lab/maintenance-`. Also uncordon it if the run stopped after the drain: `kubectl uncordon <node>`.

## Argo CD does not roll a changed chart

**Symptom.** After `make gitops-up` the Application is Synced but the Pods still run the old template.

**Fix.** Hard refresh it: `kubectl -n argocd annotate application <name> argocd.argoproj.io/refresh=hard --overwrite`, then wait for the rollout.

## Spread Pods pile onto one node

**Symptom.** Replicas with a hard `topologySpreadConstraints` end 2/1/0 across nodes after a rollout or restart.

**Cause.** Without `matchLabelKeys: [pod-template-hash]` the old ReplicaSet's Pods count in the skew while the new Pods are placed.

**Fix.** Every hard spread on a Deployment carries `matchLabelKeys: [pod-template-hash]` (see `gitops/values/kyverno.yaml`); sync, then check `kubectl -n <ns> get pods -o wide`.

## The Gateway stalls for seconds while a node drains (000 in the probe)

**Symptom.** `make probe-run` or the probe during `make talos-upgrade` shows runs of ✗ with `000` (slower than 1 s) for 5 to 8 seconds, a few seconds after a node returns Ready or at the start of a drain; the app Pods stay Ready and Hubble shows no drops.

**Check.** The CPU pressure of the node that serves the Gateway's address (the holder of the lease `cilium-l2announce-...`): `.tools/bin/talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n <node-ip> read /proc/pressure/cpu` (a `some` total rising by seconds per second), and, in Prometheus, `container_pressure_cpu_waiting_seconds_total{container="cilium-envoy"}`. Which container has CPU requests: `kubectl -n kube-system get ds cilium cilium-envoy -o jsonpath='{..resources}'`.

**Cause.** A drain's rescheduled Pods start on the other two nodes and saturate their CPU. `cilium-envoy` had no CPU request, so under cgroup v2 it had the minimum `cpu.weight` and got the smallest share (records/0003-upgrades.md, "The Gateway's CPU"). A priority class does not change a runtime share.

**Fix.** CPU requests on `cilium-envoy` (50m) and the agent (150m) in `addons/cilium/values.yaml`; reach a built cluster with `make up`, then `talosctl upgrade-k8s --from <current> --to <current>` (the first puts the manifest in the machine config, the second syncs it).

## A request fails with a 503 after a few milliseconds, one in thousands

**Symptom.** The probe shows a single ✗ second with `503`; Hubble shows the frontend Pod answering `/` in 2 to 34 ms; nothing in the frontend's log.

**Cause.** A keep-alive race. Next's standalone server closes idle connections after 5 s (Node's default); Cilium's Envoy keeps idle upstream connections for 60 s, reuses one just closed and answers 503 itself. About 1 in 4500 at rest.

**Check.** The header: `kubectl -n app port-forward svc/app-your-service-name-frontend 13000:3000` then `curl -sI -H 'Connection: keep-alive' localhost:13000/ | grep -i keep-alive` must say `timeout=75`.

**Fix.** `KEEP_ALIVE_TIMEOUT` above Envoy's 60 s idle timeout, in MILLISECONDS (`"75000"`; `"75"` gave `timeout=0`) in `config` of `gitops/values/app.yaml`. The template should set it itself.

## A change to the app's ConfigMap does not reach the Pods

**Symptom.** `kubectl -n app get cm app-your-service-name-config -o yaml` shows the new value, the Pods run with the old one (`kubectl -n app exec deploy/app-your-service-name-frontend -- /nodejs/bin/node -e 'console.log(process.env.NAME)'`).

**Cause.** Environment variables are read when a container starts. The chart (4.5.2 included) puts a `checksum/config` annotation, the hash of its rendered ConfigMap, on the frontend and backend Deployments, so a change made through the chart's values changes the Pod template and rolls the Pods when Argo CD syncs it. A ConfigMap changed any other way (by hand, for a test) changes no annotation, so nothing rolls, and Argo CD's self-heal reverts the edit.

**Check.** Whether the sync has reached the commit: `kubectl -n argocd get application app -o jsonpath='{.status.sync.status} {.status.sync.revision}'`. Whether the Pod template changed: `kubectl -n app get deploy app-your-service-name-frontend -o jsonpath='{.spec.template.metadata.annotations.checksum/config}'` before and after the sync.

**Fix.** Change the value in `config` of `gitops/values/app.yaml` and let Argo CD sync it (a hard refresh if it is slow: `kubectl -n argocd annotate application app argocd.argoproj.io/refresh=hard --overwrite`); the Pods roll. `kubectl -n app rollout restart deploy app-your-service-name-frontend app-your-service-name-backend` only for a value changed outside the chart.

## The Cilium agent uses about 1.5 GiB of memory

**Symptom.** `kubectl -n kube-system top pod -l k8s-app=cilium` (or `container_memory_working_set_bytes{container="cilium-agent"}`) shows 1.5 to 1.7 GiB per agent, although the agent's own process (rss) is about 150 MiB.

**Cause.** The agent's BPF maps are charged to its cgroup as kernel memory (vmalloc). `bpf-map-dynamic-size-ratio` sizes the connection-tracking, NAT, neighbour and reverse-socket maps as a share of node RAM; at 0.08 on 10 GiB nodes that was about 1.36 GiB per agent, and it grows with node RAM. Distributed LRU (`bpf-distributed-lru`) adds per-CPU copies of the LRU maps.

**Check.** The cgroup's kernel and vmalloc lines. The Pod UID and the container ID: `kubectl -n kube-system get pod <cilium pod> -o jsonpath='{.metadata.uid}'` and `kubectl -n kube-system get pod <cilium pod> -o jsonpath='{.status.containerStatuses[?(@.name=="cilium-agent")].containerID}'` (drop the `containerd://` prefix). Talos uses the cgroupfs layout, and the agent Pod is Burstable (`kubectl -n kube-system get pod <cilium pod> -o jsonpath='{.status.qosClass}'`), so the path is `/sys/fs/cgroup/kubepods/burstable/pod<UID, with its dashes>/<container ID>/memory.stat` (a Guaranteed Pod sits directly under `kubepods`, a BestEffort one under `besteffort`): `.tools/bin/talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n <node-ip> read /sys/fs/cgroup/kubepods/burstable/pod<UID>/<container ID>/memory.stat | grep -E '^(anon|file|kernel|vmalloc) '` (`talosctl ls` on the same directories shows the layout). With the old ratio the `vmalloc` line was about 1.36 GiB; with the defaults it is far smaller. The settings: `kubectl -n kube-system get cm cilium-config -o jsonpath='{.data.bpf-map-dynamic-size-ratio} {.data.bpf-distributed-lru}'`. How full the maps are: `max by (map_name) (cilium_bpf_map_pressure)` in Prometheus (the lab's was under 0.6 %); the alerts `CiliumBPFMapPressureHigh` and `CiliumCTMapInsertFailed` say when a map is nearly full.

**Fix.** The chart's default ratio (0.0025) and no distributed LRU, as `addons/cilium/values.yaml` has them; re-render with `make cilium-render` and reach a built cluster with `make up`, then `talosctl upgrade-k8s --from <current> --to <current>`. Raise the ratio, or turn distributed LRU on, only with a measured need (a map pressure near 0.9, or kernel lock contention). Changing the ratio or distributed LRU recreates the BPF maps and disrupts in-flight connections (Cilium's tuning guide), so do it with a rebuild or in a maintenance window. Then set the agent's memory request from the new p95.

## One request fails near the end of `make k8s-upgrade`

**Symptom.** `make probe-run` during `make k8s-upgrade` shows one ✗ second of 000 (a few seconds) near the end, at the kubelet step; the app Pods stay Ready.

**Cause.** Two mechanisms, the first the main one.

1. *The VIP as the node's address.* Talos moves the control-plane VIP once per node during the kubelet step. Cilium picks the lowest address of a node as its wildcard fallback address (cilium v1.20.5 `pkg/datapath/tables/node_address.go:661-703`). When the VIP was numerically below the node IPs, the node holding it got the VIP as its address and back again at the move, and each change re-initialised that node's datapath (new node addresses, "Compiled new BPF template", every endpoint reloaded). On the node that also held the Gateway's L2 lease, one request failed inside that window (curl 7, measured 2026-12-09); the exact step that drops it was not isolated. The fix is to keep the VIP above every node IP (`var.vip` in `talos/variables.tf`, checked by `tests/topology.bats`); it takes effect at the next `make up`.
2. *The lease deadline (a tolerance).* The kubelet step re-creates the static Pods (including kube-apiserver) on all nodes within seconds. The Cilium agent holding the Gateway address's L2 lease misses its renew deadline (the chart's default is 5 s) while the API server is down, drops the lease for about 3 s, and the address goes unannounced until a node (often the same one) takes it again.

**Check.** For the VIP: on the node holding the Gateway's L2 lease, `kubectl -n kube-system logs <its cilium Pod> --since-time=<RFC3339 time of the upgrade start> | grep -E 'Fallback node addresses updated|Compiled new BPF template'` names the control-plane VIP in the fallback addresses, followed by the compile. The VIP moves: `talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n <node IP> -e <node IP> logs controller-runtime | grep 'shared IP'` on each control plane. For the lease: the agent logs around the time: `kubectl -n kube-system logs <the cilium Pod of each node> --since=30m | grep -E 'Failed to renew lease|Successfully acquired lease'`, and the static Pods' start times: `kubectl -n kube-system get pods -l component=kube-apiserver -o custom-columns=N:.metadata.name,S:.status.startTime`.

**Fix.** Keep `var.vip` above every node IP (the default is; `tests/topology.bats` and the tofu test fail otherwise); a lab built before the change takes it at the next `make down` and `make up`. For the lease tolerance: `l2announcements.leaseDuration: 15s`, `leaseRenewDeadline: 10s` and `leaseRetryPeriod: 2s` in `addons/cilium/values.yaml` (the client-go defaults; a dead holder still fails over after 15 s); `make cilium-render`, then as above.

## A replaced system disk changed nothing

**Symptom.** After `tofu apply -replace='libvirt_volume.node["orrery-cp1"]'` succeeded, the node still has its old state: it is still joined and serving, not blank.

**Cause.** The new volume has the same path, so the domain plan is a no-op for the running VM, and QEMU keeps the old, unlinked disk open. The replacement takes effect only when the VM restarts.

**Check.** `scripts/virt.sh domstate orrery-cp1` says `running`, and `talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n 10.231.0.11 -e 10.231.0.11 version --insecure` is refused (the node is not in maintenance mode).

**Fix.** Power the VM off and start it again: `scripts/virt.sh destroy orrery-cp1`, then `scripts/virt.sh start orrery-cp1`. It then boots blank, in maintenance mode, and the Talos config can be applied again ([Back up and recover etcd](operate.md#back-up-and-recover-etcd)).

## Everything shows green right after an etcd recovery

**Symptom.** Minutes after `make etcd-recover`, `make gitops-status` shows every Application Synced and Healthy, then it drops to 11 or 12 of 17 and heals again.

**Cause.** The restored API serves the Application status stored in the snapshot, which was all green. Argo CD has not yet reconciled anything after the restore.

**Check.** `kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n argocd get applications -o custom-columns=N:.metadata.name,R:.status.reconciledAt,S:.status.sync.status,H:.status.health.status`: green rows whose `reconciledAt` is earlier than the end of the recovery are the snapshot's.

**Fix.** Wait until every Application's `reconciledAt` is later than the recovery's end and all are Synced and Healthy (about 6 to 7 minutes after `make etcd-recover` returns: 5 min 49 s in drill A, 6 min 34 s in drill B; Longhorn and the database heal alone). No hand step.

## `x509: certificate signed by unknown authority` in Pods after a CA rotation

**Symptom.** After a Kubernetes CA rotation, a Pod's log fills with `x509: certificate signed by unknown authority` against `10.96.0.1:443` (the API Service). Some Pods crash and heal; others (the Argo CD controller logged about 12 700 lines in 2 minutes) keep failing. The Applications go Unknown or stale.

**Cause.** A Pod reads the cluster CA when it starts and keeps it in memory. A rotation changes the CA, so every Pod started before it holds the old one.

**Check.** The count by namespace over the last 2 minutes: `for ns in $(kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get ns -o name | cut -d/ -f2); do for p in $(kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n "${ns}" get pods -o name); do kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n "${ns}" logs "${p}" --all-containers --since=2m 2>/dev/null | grep -ciE 'x509|unknown authority' | sed "s|^|${ns}/${p} |"; done; done | grep -v ' 0$'`. Nothing printed is the goal.

**Fix.** `make certs-restart SINCE=<time of the rotation, RFC3339 UTC>` ([operate](operate.md#restart-the-api-clients-after-a-ca-change)). It restarts in order: kube-system, Kyverno (the admission controller before the workloads it admits), the other owners by namespace, an operator before what it manages, the CloudNativePG Clusters last. Never delete Longhorn's instance-manager or engine-image Pods by hand: that cuts the volumes.

## A `make certs-rotate` gate says `✗`

**Symptom.** After `rotate-ca`, the rotation stops with `talos plan after the rotation is outside the gate (N to add, N to change, N to destroy); nothing was applied. Not allowed:` and a list of resources, or with `no resource changes, but outputs change`, or `applied, but a second plan still shows changes (talos)` (the rotation runs `verify --strict`, so there it is a `✗`, not the `⚠` of the other flows; see [the second plan](#applied-but-a-second-plan-still-shows-changes-or-the-second-plan-failed)).

**Cause.** The saved plan of the talos root wants more than the config applies, the bootstrap's client configuration and the kubeconfig resource. The usual cause is the provider's import default: `talos_machine_secrets` updated in place (see below).

**Check.** `make certs-check` (the rotation's CA is already in place) and `scripts/tofu.sh talos plan`: read which resources it names. Nothing was applied.

**Fix.** Do not apply by hand. If the secrets or the bootstrap are named, `make talos-secrets-import` again and re-plan. If a node config is replaced or destroyed, stop and read the plan: the rotation itself already worked, and the new configs are installed. Then `make certs-restart` if the restarts did not run.

## `rotate-ca` failed midway

**Symptom.** `✗ talosctl rotate-ca failed; nothing after it ran`, with the last output lines (keys and certificates removed).

**Cause.** A node was unreachable or restarting, or a timeout. The cluster may now accept only the new CA on some nodes.

**Check.** `talosctl --talosconfig ~/.local/state/orrery/local/talosconfig.new version` (the file written by `rotate-ca`, if it exists) and the same with `talosconfig.pre-rotate`. The one that works is the cluster's current CA.

**Fix.** If `talosconfig.new` works, `mv ~/.local/state/orrery/local/talosconfig.new ~/.local/state/orrery/local/talosconfig`, then `make certs-restart SINCE=<start of the rotation>`, `make talos-secrets-export` and `make talos-secrets-import`. If the `.pre-rotate` one works, nothing changed: run `make certs-rotate` again. **Never run `talosctl rotate-ca` by hand without redirecting its output:** it prints the old and new CA certificates and private keys on stdout. If you did, treat both CAs as exposed and rotate again.

## The talos plan shows `talos_machine_secrets` updated after an import

**Symptom.** After `make talos-secrets-import`, `scripts/tofu.sh talos plan` shows `talos_machine_secrets.this` updated in place (`talos_version` from `v1.3` to the real version, `machine_secrets` known after apply) and the bootstrap updated.

**Cause.** Provider v0.12.0's import sets `talos_version` to `"v1.3"` and leaves the secrets unknown.

**Check.** `grep -n ignore_changes talos/main.tf` should show `talos_version` on `talos_machine_secrets.this`.

**Fix.** `ignore_changes = [talos_version]` on that resource (the secrets are generated once, so the field never matters). With it, the plan after an import shows only config applies, or `No changes`. Do not apply an update of the secrets.

## `make talos-secrets-export` refuses

**Symptom.** `the bundle made from <node> is incomplete or does not match the talosconfig's CA: nothing was written (<field or reason>)`.

**Cause.** A field of the 14 is missing, or the Talos CA in the machine config differs from your talosconfig's. The second means your talosconfig is from before a rotation, or the cluster was rotated by hand.

**Check.** `make certs-check`: the Talos CA's issue date against the rotation you did. `talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n 10.231.0.11 -e 10.231.0.11 get machineconfig v1alpha1 -o yaml | yq -r .spec | grep -c '^---'` prints only the number of documents (31 on a built cluster); never remove the `grep -c`, because the output holds the CA keys.

**Fix.** A missing field: the machine config is not the cluster's (a node in maintenance mode, a blank disk): try again when the control plane is up. A CA mismatch: use the talosconfig that matches the cluster (`.pre-rotate` or `.new` files), then run `make talos-secrets-export` again. Nothing was written, and the old bundle stays.

## After a control-plane node dies, the API through the VIP is down for about a minute

**Symptom.** A control-plane node was lost without warning (a crash, a power cut, `virt.sh destroy`). `kubectl` through the kubeconfig (the VIP `10.231.0.39`) times out for 50 to 65 s, then works. The Pods and the app are not affected by this.

**Cause.** The Talos VIP is a lease in etcd with a 60 s session TTL (Talos v1.14.7 `vip.go` creates the session with no TTL, so etcd's default applies; no machine config field changes it). After a crash the survivors wait for the dead node's lease to expire. Measured: 53 s, 62.4 s and 62.4 s ([records/0007-dead-nodes.md](../../records/0007-dead-nodes.md)). A clean shutdown hands the VIP over at once.

**Check.**

```
.tools/bin/talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n 10.231.0.12 -e 10.231.0.12 get addresses | grep 10.231.0.39
```

*Expected:* no line while the VIP is down, then one line from the new holder (`ens3/10.231.0.39/32`). The same command with another survivor's IP answers at once, because the talosconfig does not use the VIP.

**Fix.** None to make, it is Talos's design. Use a surviving node's IP meanwhile: [The VIP does not answer after a node loss](operate.md#the-vip-does-not-answer-after-a-node-loss). Do not start another control-plane change until the VIP answers and `talosctl etcd members` shows three members.

## Requests to Pods on a dead node fail until it is NotReady

**Symptom.** After a node is lost, `make probe-run` shows `✗ ... (000 ×N: curl 28 ×N)` for about half the requests, and `make writer-run` shows failed seconds, for about 50 s (up to 105 s with the first settings). A node that went down cleanly does not do this.

**Cause.** Until the node is marked NotReady, its Pods stay Ready in every Service's EndpointSlice, and CoreDNS's Pod on it stays in `kube-dns`. A request or a DNS lookup that picks one times out. NotReady comes one `node-monitor-grace-period` (the 50 s default) after the controller-manager leader's takeover, which is 15 to 17 s after the loss (a new leader restarts every node's clock). Total failure for the first 17 s means the Gateway's L2 lease is moving.

**Check.**

```
K=~/.local/state/orrery/local/kubeconfig
kubectl --kubeconfig "$K" get nodes
kubectl --kubeconfig "$K" -n app get endpointslices -o wide
kubectl --kubeconfig "$K" -n kube-system get lease cilium-l2announce-gateway-system.cilium-gateway-orrery-gateway -o jsonpath='{.spec.holderIdentity}{"\n"}'
```

*Expected:* the dead node `Ready` until about 50 s after the takeover, with its Pods' addresses still listed; then `NotReady` and the addresses gone, and the failures stop 1 to 2 s later. The lease's holder is a live node.

**Fix.** Wait for NotReady; nothing is lost (every acknowledged write survived in all six drills). Do not lower `node-monitor-grace-period`: the survivors' heartbeats stalled for up to 40.7 s through KubePrism, and 30 s was tried and reverted because it would have marked healthy nodes NotReady ([records/0007-dead-nodes.md](../../records/0007-dead-nodes.md)).

## `kubectl cnpg psql` reaches the wrong cluster (it ignores `--kubeconfig`)

**Symptom.** `kubectl cnpg psql app-db -n app --kubeconfig ~/.local/state/orrery/local/kubeconfig` fails with `not found`, or opens a session on another cluster.

**Cause.** The plugin's `psql` runs a plain `kubectl exec` that does not receive `--kubeconfig`, so it uses `KUBECONFIG` or the default context in `~/.kube/config`, which this repository never uses.

**Check.** `echo "${KUBECONFIG:-unset}"` prints `unset` or another file.

**Fix.** Export the file for that command: `KUBECONFIG=~/.local/state/orrery/local/kubeconfig kubectl cnpg psql app-db -n app`. Or avoid the plugin: `kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n app exec <the primary's Pod> -c postgres -- psql -d <database> -qAt -c '<sql>'`, which is what `make writer-check` does. The scripts export `KUBECONFIG` themselves, with a test.

## Argo CD ComparisonError: minAvailable and maxUnavailable cannot be both set

**Symptom.** `kubectl -n argocd get app coredns` shows `Unknown` with a `ComparisonError`: `error calculating server side diff ... PodDisruptionBudget/coredns is invalid: spec: ... minAvailable and maxUnavailable cannot be both set`. Nothing syncs.

**Cause.** A PodDisruptionBudget `coredns` from an older client-side apply still has `minAvailable: 1`. Argo CD's server-side diff applies the new manifest (`maxUnavailable: 1`) as a patch, which does not remove the other field, and the API refuses it. This lab met it once on 2026-12-10, when CoreDNS moved to Argo CD; a fresh build has no old PDB.

**Check.**

```
K=~/.local/state/orrery/local/kubeconfig
kubectl --kubeconfig "$K" -n argocd get app coredns -o jsonpath='{.status.conditions[*].message}{"\n"}'
kubectl --kubeconfig "$K" -n kube-system get pdb coredns -o jsonpath='{.spec}{"\n"}'
```

*Expected:* the message above, and a spec with both `minAvailable` and `maxUnavailable`.

**Fix.** Remove `minAvailable` once. A `Replace=true` annotation does not help: it acts at sync, and the diff fails first.

```
kubectl --kubeconfig "$K" -n kube-system patch pdb coredns --type json -p '[{"op":"remove","path":"/spec/minAvailable"},{"op":"add","path":"/spec/maxUnavailable","value":1}]'
```

## `talosctl upgrade-k8s --dry-run` lists Pruned objects for CoreDNS

**Symptom.** The dry run (and `make k8s-upgrade`'s plan) prints six `< Pruned ...` lines: the Service `kube-dns`, the ServiceAccount, the ClusterRole, the ConfigMap, the ClusterRoleBinding and the Deployment `coredns`.

**Cause.** Talos no longer renders CoreDNS (`KubeCoreDNSConfig` `enabled: false`), but its inventory ConfigMap `kube-system/talos-bootstrap-manifests-inventory` still has a key for each object. `upgrade-k8s` deletes every inventory object it no longer renders. **Never run a real `upgrade-k8s` in this state: it deletes DNS.**

**Check.**

```
.tools/bin/talosctl --talosconfig ~/.local/state/orrery/local/talosconfig -n 10.231.0.11 -e 10.231.0.11 upgrade-k8s --from v1.36.7 --to v1.36.7 --dry-run | grep -i -E 'delete|coredns|kube-dns'
```

*Expected:* nothing printed. Any line is the problem.

**Fix.** Remove the six inventory keys once, then repeat the check. Removing the annotation or `--manifests-no-prune` does not remove the keys.

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n kube-system patch configmap talos-bootstrap-manifests-inventory --type json -p '[
 {"op":"remove","path":"/data/_system__coredns_rbac.authorization.k8s.io_ClusterRole"},
 {"op":"remove","path":"/data/_system__coredns_rbac.authorization.k8s.io_ClusterRoleBinding"},
 {"op":"remove","path":"/data/kube-system_coredns__ConfigMap"},
 {"op":"remove","path":"/data/kube-system_coredns__ServiceAccount"},
 {"op":"remove","path":"/data/kube-system_coredns_apps_Deployment"},
 {"op":"remove","path":"/data/kube-system_kube-dns__Service"}]'
```

## DNS times out after a network policy change

**Symptom.** After a NetworkPolicy was applied to a namespace, a Pod there cannot resolve names: `nslookup` ends with `;; connection timed out; no servers could be reached`, `wget` says `bad address`, an app logs `Temporary failure in name resolution`. Connections by IP address still work if the policy allows them.

**Cause.** A default-deny egress policy (`podSelector: {}`, `policyTypes: [Egress]`) also denies DNS, and has no rule to the kube-dns Pods on port 53. It is a timeout, not a refusal.

**Check.**

```
K=~/.local/state/orrery/local/kubeconfig
NS=<the namespace>; POD=<a Pod of it>
kubectl --kubeconfig "$K" -n "$NS" get networkpolicy
NODE=$(kubectl --kubeconfig "$K" -n "$NS" get pod "$POD" -o jsonpath='{.spec.nodeName}')
AGENT=$(kubectl --kubeconfig "$K" -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName="$NODE" -o name)
kubectl --kubeconfig "$K" -n kube-system exec "$AGENT" -c cilium-agent -- hubble observe --namespace "$NS" --verdict DROPPED --last 10
```

*Expected:* a policy with `Egress` and no `egress:` rule, and lines like `drill/client:41069 (ID:22900) <> kube-system/coredns-68c8769b4f-lwm9h:53 (ID:40501) policy-verdict:none EGRESS DENIED (UDP)` to each CoreDNS Pod on port 53. Use the agent of the Pod's node: `ds/cilium` picks one at random. If Hubble is off, `cilium monitor --type drop` in the same agent shows the drops.

**Fix.** Add a rule to the kube-dns Pods on port 53, UDP and TCP, in the same namespace:

```
kubectl --kubeconfig "$K" -n "$NS" apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns-egress}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}
          podSelector: {matchLabels: {k8s-app: kube-dns}}
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
EOF
kubectl --kubeconfig "$K" -n "$NS" exec "$POD" -- nslookup kubernetes.default.svc.cluster.local
```

*Expected:* the lookup answers. Measured in [records/0008-dns-policy.md](../../records/0008-dns-policy.md).

## Pod creates fail with "failing closed" and a 10 s timeout while a node is down

**Symptom.** While a node is dead (before it is NotReady), creating or updating a Pod, Deployment or Job in `app` waits 10 s and fails with `failed calling webhook "ivpol.mutate.kyverno.svc-fail" ... context deadline exceeded` (or `validator.longhorn.io` for a Longhorn object). The kube-apiserver logs `Failed calling webhook, failing closed ...`.

**Cause.** The webhook's failurePolicy is Fail, and the Service still lists the dead node's admission Pod as an endpoint until the node is NotReady (about 50 s after the controller-manager takeover). A call that picks it waits the 10 s timeout. Measured: [records/0007-dead-nodes.md](../../records/0007-dead-nodes.md), mechanism 7.

**Check.**

```
K=~/.local/state/orrery/local/kubeconfig
kubectl --kubeconfig "$K" get nodes
kubectl --kubeconfig "$K" -n kyverno get pods -l app.kubernetes.io/component=admission-controller -o wide
kubectl --kubeconfig "$K" -n kyverno get endpointslices -l kubernetes.io/service-name=kyverno-svc
```

*Expected:* one node `NotReady` or just lost, an admission Pod on it, and its address still in the EndpointSlice until NotReady.

**Fix.** Wait for NotReady and retry; nothing needs changing. Do not set Kyverno's `--webhookTimeout` lower: it is global and would also cut the image-verification calls. A line `Failed calling webhook, failing open monitor-webhooks.kyverno.svc` is harmless: that webhook has failurePolicy Ignore, sees only Kyverno's own `kyverno-health` Lease, and fires once while a Kyverno Pod is on a dead node.

## A node reports DiskPressure

**Symptom.** `kubectl describe node` shows `DiskPressure True` (`KubeletHasDiskPressure`) and the taint `node.kubernetes.io/disk-pressure:NoSchedule`; a Pod shows `Evicted` (`The node was low on resource: ephemeral-storage`); new Pods are not placed on the node, and a debug Pod there is evicted at once.

**Cause.** The kubelet's hard thresholds on the node's one filesystem: `imagefs.available` 15 % and `nodefs.available` 10 % (the numbers are in the Event: `Threshold quantity: 9007949772` is 8.4 GiB on this 56 GiB disk, so 15 % fired first). `/var` (EPHEMERAL) holds etcd, the kubelet's Pod directories (`emptyDir`, logs) and containerd's images. The kubelet evicts the Pods that use the most ephemeral storage above their request first.

**Check.**

```
K=~/.local/state/orrery/local/kubeconfig; T=~/.local/state/orrery/local/talosconfig; N=<node>; NIP=<its IP>
kubectl --kubeconfig "$K" describe node "$N" | sed -n '/^Taints/,/^Unschedulable/p;/Conditions/,/Addresses/p'
kubectl --kubeconfig "$K" get events -A --field-selector reason=Evicted
kubectl --kubeconfig "$K" get --raw /api/v1/nodes/$N/proxy/stats/summary | python3 -c 'import json,sys;f=json.load(sys.stdin)["node"]["fs"];print(f["availableBytes"]/2**30,"GiB free of",f["capacityBytes"]/2**30)'
talosctl --talosconfig "$T" -n $NIP logs kubelet | grep eviction_manager
talosctl --talosconfig "$T" -n $NIP usage /var -d1
talosctl --talosconfig "$T" -n $NIP etcd status
```

*Expected:* the condition and the taint; the Evicted Pod and its Event; free space near the threshold; `eviction_manager` lines `must evict pod(s) to reclaim` and `pod is evicted successfully`; the biggest directory under `lib` (the Pod directories) or `log`; etcd answering with its DB size.

**Fix.** Delete or fix what fills the disk (the Pod that writes, a runaway log), then wait: the condition and the taint clear 5 minutes after the free space is back, not at once. Do not delete files under `/var/lib/etcd`. etcd and the API server were not touched in the drill ([records/0012-node-pressure.md](../../records/0012-node-pressure.md)); if they are, the node's reserve (`ephemeral-storage` in `talos/patches/kubelet.yaml`) or the thresholds need a change, with a test.

## A node stalls on memory but stays Ready

**Symptom.** For tens of seconds some requests through the Gateway fail with timeouts (`000`, curl 28) and database writes fail, while `kubectl get nodes` shows every node `Ready` and `MemoryPressure False`. A Pod on one node has exit code 137.

**Cause.** A Pod that grows without a limit squeezes the node: reclaim of the page cache stalls every task on it, so Pods there miss their probes and answers, but the kubelet's own threshold (`memory.available<100Mi`) is not reached. Talos's OOM controller (`runtime.OOMController`) reads the stall (memory PSI `full` `avg10` above 5) and kills the BestEffort cgroup with the most memory. Pods on the other nodes are fine; the stalled node is `Ready`, so nothing reroutes until the kill.

**Check.**

```
K=~/.local/state/orrery/local/kubeconfig; T=~/.local/state/orrery/local/talosconfig; NIP=<the node's IP>
talosctl --talosconfig "$T" -n $NIP dmesg | grep -iE 'OOM controller|SIGKILL to cgroup|victim'
talosctl --talosconfig "$T" -n $NIP read /proc/pressure/memory
talosctl --talosconfig "$T" -n $NIP read /proc/meminfo | grep -E 'MemAvailable|^Cached'
talosctl --talosconfig "$T" -n $NIP logs kubelet | grep eviction_manager
kubectl --kubeconfig "$K" get pods -A --field-selector spec.nodeName=<node> -o wide | grep -v Running
kubectl --kubeconfig "$K" get pod <pod> -n <ns> -o jsonpath='{.status.containerStatuses[0].state}{"\n"}'
```

*Expected:* the three `[talos]` lines with the cgroup of the Pod (`.../kubepods/besteffort/pod<uid>`); `full total` (microseconds) much higher than before the event; no `eviction_manager` line; the Pod `terminated` with `exitCode: 137`. A kernel `Out of memory` line would mean the controller was too late.

**Fix.** Give the Pod a request and a limit (the app path has them; a BestEffort Pod has neither and is the first victim). Check that etcd and the API server answered meanwhile: `talosctl etcd status` on all three nodes and `kubectl get --raw /readyz` through each node. Measured in [records/0012-node-pressure.md](../../records/0012-node-pressure.md): 24 s of partial failures through the Gateway, 0 for etcd and the API.

## WAL archiving fails: the ObjectStore or its Secret is missing

**Symptom.** The alert `DatabaseWalArchivingFailing` fires (or `DatabaseBackupTooOld`); `kubectl cnpg status app-db -n app --kubeconfig ~/.local/state/orrery/local/kubeconfig`
shows continuous archiving failing or a growing WAL backlog, and `pg_wal` grows on the primary's volume. A Backup ends `failed`.

**Cause.** One of: the file `~/.config/orrery/backup-s3.env` did not exist when `make gitops-up` ran, so the ObjectStore `app-db-r2` or
the Secret `app-db-backup-s3` was never made (External Secrets, from OpenBao; `kubectl -n app describe externalsecret app-db-backup-s3`); the R2 token expired or was
revoked; the bucket was deleted; the egress policy `app-db-object-store` is missing or Cilium never saw the DNS lookup; the plugin's
Deployment is down.

**Check.**

```
K=~/.local/state/orrery/local/kubeconfig
kubectl --kubeconfig "$K" -n app get objectstores.barmancloud.cnpg.io app-db-r2
kubectl --kubeconfig "$K" -n app get secret app-db-backup-s3
kubectl --kubeconfig "$K" -n cnpg-system get pods -l app.kubernetes.io/name=plugin-barman-cloud
kubectl --kubeconfig "$K" -n app logs app-db-1 -c plugin-barman-cloud --tail=20
NODE=$(kubectl --kubeconfig "$K" -n app get pod app-db-1 -o jsonpath='{.spec.nodeName}')
AGENT=$(kubectl --kubeconfig "$K" -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName="$NODE" -o name)
kubectl --kubeconfig "$K" -n kube-system exec "$AGENT" -c cilium-agent -- hubble observe --namespace app --pod app-db-1 --verdict DROPPED --last 10
```

*Expected when healthy:* the ObjectStore and the Secret exist (never print the Secret's data), the plugin Pod is `Running`, the
sidecar log shows no `AccessDenied`, `ExpiredToken` or `no such host`, and Hubble shows no drop to port 443. `AccessDenied` or
`InvalidAccessKeyId`: the token. A drop to `:443`: the policy. `NoSuchBucket`: the bucket name in the file.

**Fix.** Missing file, ObjectStore or Secret: write `~/.config/orrery/backup-s3.env` (mode 600), then `make gitops-up` (it adds what is
missing; Argo CD is not changed). Expired token: [rotate it](operate.md#rotate-the-r2-token). The backlog drains
by itself once archiving works.


## WAL archiving fails after a rebuild: Expected empty archive

**Symptom.** After `make down` and `make up`, the alert `DatabaseWalArchivingFailing` fires and the first Backup fails. The plugin sidecar logs
`Expected empty archive`.

**Cause.** The ObjectStore `app-db-r2` pointed at a path that already held the previous build's WAL. The new `app-db` has the same server name, and
CloudNativePG and the plugin refuse a first WAL into a non-empty archive. `make gitops-up` now writes a path per build,
`s3://<bucket>/orrery/<build id>`; this happens only with an ObjectStore made by an older script.

**Check.**

```
K=~/.local/state/orrery/local/kubeconfig
kubectl --kubeconfig "$K" get namespace kube-system -o jsonpath='{.metadata.uid}' | cut -c1-8
kubectl --kubeconfig "$K" -n app get objectstores.barmancloud.cnpg.io app-db-r2 -o jsonpath='{.spec.configuration.destinationPath}'
kubectl --kubeconfig "$K" -n app exec app-db-1 -c postgres -- psql -d service_template -qAt -c "select failed_count, last_failed_wal from pg_stat_archiver"
kubectl --kubeconfig "$K" -n app logs app-db-1 -c plugin-barman-cloud --tail=20
```

*Expected when healthy:* the `destinationPath` ends in `/orrery/<the build id>`, `failed_count` stays the same between two looks, and the log has no
`Expected empty archive`.

**Fix.** `make gitops-up` writes the per-build path into the ObjectStore; archiving then starts by itself. Never set the annotation
`cnpg.io/skipEmptyWalArchiveCheck`: it would mix two builds' WAL in one archive. Never delete in the bucket: older builds' paths are for restores.


## The Cluster says it cannot proceed to reconciliation due to an error while interacting with plugins

**Symptom.** `kubectl --kubeconfig "$K" -n app get clusters.postgresql.cnpg.io app-db` shows the phase "Cluster cannot proceed to reconciliation due
to an error while interacting with plugins", and the operator log has `Error loading plugins ... connection error`. A primary that is down is
not replaced.

**Cause.** A plugin the Cluster uses (the Barman Cloud plugin) is unreachable, so the operator does not reconcile the Cluster, and so does not
fail over either. Measured on 2026-12-10 with one plugin Pod on the node that lost power: failover waited for Kubernetes to evict that Pod
(300 s), and the app was down 403 s.

**Check.**

```
K=~/.local/state/orrery/local/kubeconfig
kubectl --kubeconfig "$K" -n cnpg-system get pods -l app.kubernetes.io/name=plugin-barman-cloud -o wide
kubectl --kubeconfig "$K" -n cnpg-system logs deployment/cnpg-cloudnative-pg --tail=50
```

*Expected when healthy:* two plugin Pods `Running` on different nodes, and no `Error loading plugins` in the operator log.

**Fix.** The plugin runs two replicas on different nodes (`gitops/values/barman-cloud.yaml`) with a PodDisruptionBudget, so one down node leaves a
plugin to answer. If a node is down, the replacement Pod comes up after the eviction (about 5 minutes) and the Cluster resumes by itself. The chart
uses `Recreate`, so an upgrade of the plugin takes both Pods down briefly.

## `kubectl get backup` says NotFound or shows Longhorn's backups

**Symptom.** After you took a database backup, `kubectl -n app get backup app-db-manual-1 -w` says `NotFound`, or lists nothing or other objects, while the
backup has completed (the drill's poll timed out on a backup that had finished in 5 s).

**Cause.** Two API groups define a resource named `backups`: Longhorn's `backups.longhorn.io` and CloudNativePG's `backups.postgresql.cnpg.io`. A bare
`backup` resolves to one of them (Longhorn's, here), not to the one you mean. The same happens with other names on this cluster.

**Check.** List every resource name that more than one group defines:

```
kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig api-resources -o name | awk -F. '{c[$1]++; l[$1]=l[$1]" "$0} END{for(n in c) if(c[n]>1) print n":"l[n]}' | sort
```

*Expected* on this cluster (2026-12-10): `backups` (`backups.longhorn.io`, `backups.postgresql.cnpg.io`), `events` (`events`, `events.events.k8s.io`), `nodes` (`nodes`,
`nodes.longhorn.io`), `policyexceptions` (`policyexceptions.kyverno.io`, `policyexceptions.policies.kyverno.io`), `volumeattachments` (`volumeattachments.longhorn.io`,
`volumeattachments.storage.k8s.io`). The built-in `nodes`, `events` and `volumeattachments` win over the others, so a bare name there is the Kubernetes one.

**Fix.** Write the full name, `kubectl -n app get backups.postgresql.cnpg.io ...` (and `scheduledbackups.postgresql.cnpg.io`, `objectstores.barmancloud.cnpg.io`), in every
command and script. `tests/docs.bats` fails a runbook or record line that names a bare `backup` or `backups`.

## Longhorn refuses to delete the node of a lost machine

**Symptom.** `kubectl --kubeconfig "$K" -n longhorn-system delete nodes.longhorn.io <node>` is refused with a message such as "1 replica, 3 engine running on it", while the machine is gone and the Node shows `NotReady` or `KubernetesNodeGone`.

**Cause.** Longhorn refuses while any of three things holds (measured on 2026-12-10, [records/0009-lost-storage-node.md](../../records/0009-lost-storage-node.md)): its `allowScheduling` is true, even with 0 replicas; failed replicas are still on the node; the Kubernetes Node object still exists.

**Check.**

```
K=~/.local/state/orrery/local/kubeconfig
kubectl --kubeconfig "$K" get node <node>
kubectl --kubeconfig "$K" -n longhorn-system get replicas.longhorn.io -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeID | grep <node>
kubectl --kubeconfig "$K" -n longhorn-system get nodes.longhorn.io <node> -o jsonpath='{.spec.allowScheduling}{"\n"}'
```

*Expected when it is refused:* the Node is listed, or replicas are listed, or `true`.

**Fix.** The order that works: delete the Node, delete the node's failed Longhorn replicas (the 2-replica volumes rebuild healthy in under 30 s), patch `allowScheduling` to `false`, then delete the Longhorn node. Steps 5 and 6 of [Recover a lost node](operate.md#recover-a-lost-node-unplanned) have the commands.

## Pods with Longhorn volumes stay ContainerCreating after a node is lost (waiting for detach)

**Symptom.** After a node is lost, Pods that used a Longhorn volume on it (Prometheus, Loki, Tempo) are recreated on another node but stay `ContainerCreating`, with a `Multi-Attach` or "waiting for detach" Event. Without a fix, monitoring was down about 15 minutes.

**Cause.** The VolumeAttachments to the lost node keep `attached: true`; Kubernetes detaches them only after the attach-detach controller's 6 minute timeout (measured 08:51:56 to 08:58:00). Longhorn's `node-down-pod-deletion-policy` is `do-nothing` on purpose.

**Check.**

```
K=~/.local/state/orrery/local/kubeconfig
kubectl --kubeconfig "$K" get volumeattachments.storage.k8s.io -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,ATTACHED:.status.attached | grep <node>
kubectl --kubeconfig "$K" get pods -A | grep ContainerCreating
```

*Expected when it is stuck:* VolumeAttachments naming the lost node, attached `true`.

**Fix.** Taint the Node out of service (non-graceful node shutdown), which deletes its Pods and force-detaches the volumes within about 10 s:

```
kubectl --kubeconfig "$K" taint node <node> node.kubernetes.io/out-of-service=nodeshutdown:NoExecute --overwrite
```

**Only when the machine is confirmed powered off, never for a network partition**: a node that is merely unreachable may still be writing, and two writers on one volume corrupt it. That is why Longhorn does not do this by itself. DaemonSet Pods tolerate the taint and stay until the Node is deleted. Step 3 of [Recover a lost node](operate.md#recover-a-lost-node-unplanned).

## Sporadic failed connections or DNS timeouts after a node loss

**Symptom.** Some minutes after a node was lost and rebuilt, a client that resolves names often (the database writer) shows single failed attempts, about 1 % (4 of 5 succeed in a second), every 10 to 40 s, while the app's probe shows none.

**Cause.** CoreDNS (3 replicas, a hard hostname spread) does not rebalance when a node rejoins. If the lost node held two CoreDNS Pods, one served alone until a replacement was Ready (5 min 30 s in run 2), and afterwards the Pods can sit two on one node and none on the rejoined one. In run 2 the failures began right after the two went not-ready and lasted to the end of the run; run 3 had no CoreDNS on the cut node and no late failures. **The exact DNS failure mode is not proven**: the CoreDNS rcode and CPU-throttling series were empty for the window. It is a correlation over two runs.

**Check.** Pods per node, and how many CoreDNS Pods are Ready:

```
K=~/.local/state/orrery/local/kubeconfig
kubectl --kubeconfig "$K" -n kube-system get pods -l k8s-app=kube-dns -o wide
```

and in Prometheus (Grafana Explore, or [operate.md](operate.md#monitoring-grafana-prometheus-and-alertmanager)): `kube_pod_status_ready{namespace="kube-system",pod=~"coredns.*",condition="true"}`.

*Expected when healthy:* one CoreDNS Pod per node, three series at 1.

**Fix.** The rebalance, step 11 of [Recover a lost node](operate.md#recover-a-lost-node-unplanned): delete one Pod on the overloaded node and wait for the rollout (coredns 1/1/1 in 7 s). OPEN: `nodeTaintsPolicy: Honor` on the hard spreads, and a descheduler (RemovePodsViolatingTopologySpreadConstraint), so it happens by itself.

## A replacement Pod stays Pending after the out-of-service taint (topology spread)

**Symptom.** After the out-of-service taint, a Pod of a Deployment with a hard hostname spread (CoreDNS in run 2) stays `Pending`, and its Event says `didn't match pod topology spread constraints`, while the other nodes have room.

**Cause.** The tainted Node still counts as a spread domain until it is deleted: `nodeTaintsPolicy` defaults to `Ignore`, so the scheduler counts the Pods' domain on the dead node and a hard maxSkew 1 leaves no place.

**Check.**

```
K=~/.local/state/orrery/local/kubeconfig
kubectl --kubeconfig "$K" -n <namespace> describe pod <pending Pod> | grep -A3 Events
kubectl --kubeconfig "$K" get node <node>
```

*Expected when it applies:* the topology spread message, and the lost Node still listed.

**Fix.** Delete the Node object (step 5 of [Recover a lost node](operate.md#recover-a-lost-node-unplanned)); the replacement schedules at once. The spread then allows 2 + 1 on the survivors, so rebalance after the node returns (step 11, and [the DNS entry](#sporadic-failed-connections-or-dns-timeouts-after-a-node-loss)).

## capacity: a container's working set is over its request, but its memory in use is not

**Symptom.** `make capacity-check` prints `warning: NAMESPACE/POD CONTAINER: working set p95 W MiB is over its request R MiB, but its memory in use (RSS p95 X MiB) is not: the rest is page cache ...`. It does not fail. (A `✗ requests cover the p95 of use ... its memory in use (RSS p95) is X MiB` line is a different case: see the Fix.)

**Check.** Read the three series for one Pod from Prometheus through the API server (replace `POD`; add `[24h]` and `quantile_over_time(0.95, ...)` for the p95):

```
K=~/.local/state/orrery/local/kubeconfig
for m in container_memory_working_set_bytes container_memory_rss container_memory_cache; do
  printf '%s ' "$m"
  kubectl --kubeconfig "$K" get --raw '/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy/api/v1/query?query='"$m"'{pod="POD",container!="",container!="POD"}' | jq -r '.data.result[] | "\(.metric.container) \(.value[1] | tonumber / 1048576 | floor) MiB"'
done
```

*Expected when it is this:* the working set is about the RSS plus the cache, and the RSS is under the request.

**Cause.** The working set (`container_memory_working_set_bytes`) includes active page cache. The kernel charges that cache to the first Pod that read the file, and reclaims it under pressure. A container that read a large file once can show several times its RSS (the Grafana Pod of record 04: working set 989 MiB, RSS 261, cache 796), and a replacement Pod minutes later reads a third. Only the RSS (anonymous memory) cannot be reclaimed without swap, so the check fails on the RSS and warns on the working set. An allowance in `capacity/unrequested.tsv` is judged the same way (Longhorn's engine image: RSS 0, page cache about 30-40 MiB).

**Fix.** Nothing to raise, unless the RSS p95 is over the request. If it is (the `✗` line), set the request to 1.1 x the RSS p95, rounded up to 16 MiB, in the chart values. Prometheus is the exception: its cache is its own TSDB and an eviction costs a WAL replay, so its request covers its working set.

## OVH: the preflight says a flavor, the QoS policy, Ext-Net or the quota is missing

**Symptom.** `ORRERY_ENV=ovh make machines-up` stops at the preflight with a `✗` line: `compute flavor b3-16 is missing in REGION`, `load balancer flavor small is missing in REGION`, `QoS policy small_router is missing in REGION`, `network Ext-Net is missing in REGION`, or `free instances|cores|RAM (MB) is short: N, need M`. Two more checks have their own entries: [the security group quota](#ovh-preflight-security-group-quota-leaves-no-room) and the Octavia quota (see below).

**Check.** The same read-only calls, by hand (credentials loaded as in [teardown.md](teardown.md#a-teardown-that-failed-half-way)):

```
openstack --os-region-name UK1 flavor list -c Name -f value | grep -E 'b3-16'
openstack --os-region-name UK1 loadbalancer flavor list
openstack --os-region-name UK1 network qos policy list -c Name -f value
openstack --os-region-name UK1 network list --external -c Name -f value
openstack --os-region-name UK1 limits show --absolute
```

**Cause.** A name the region does not offer (the region in `OS_REGION_NAME` is not UK1, or the catalogue changed), a role of the OpenStack user that cannot see load balancers or QoS policies, or a quota lower than 3 instances, 12 cores and 48 GB of RAM.

**Fix.** Another region: change `OS_REGION_NAME` in the credentials file, or choose the flavor, which is a change of the `ovh/` root's variables and a new decision. A role: add the missing operator role to the user in the control panel. Quota: request an increase in the project's quota page, or free a resource (`make ovh-check` shows what the project holds). Run the preflight again: `ORRERY_ENV=ovh scripts/ovh-preflight.sh`.

## OVH: the preflight says "OpenStack authentication failed"

**Symptom.** `ovh-preflight.sh` (also run by `make up` with `ORRERY_ENV=ovh`) prints one `✗ OpenStack authentication failed (check the credentials file)` and stops; no other check runs. The credentials file itself was accepted (the line before it is a `✓`).

**Check.** Names and mode only; the token and openstack's error are never printed:

```
cut -d= -f1 ~/.config/orrery/ovh-openstack.env
ls -l ~/.config/orrery/ovh-openstack.env
```

**Cause.** The file is valid but openstack cannot get a token with it: a wrong or expired password, a user without access to the project, or a wrong `OS_AUTH_URL` or domain.

**Fix.** Recreate the OpenStack user's password in the OVHcloud control panel and rewrite the credentials file with the command of [setup.md, section 7](setup.md#7-ovhcloud-the-account-the-project-and-the-two-files-owner-once-step-7); keep `chmod 600`. Run the preflight again.

## OVH: the credentials or the owner file is refused

**Symptom.** A `✗` or an error naming a file and a key or a line number, never a value: `line N is not NAME=value`, `unknown key`, `KEY is set twice`, `KEY is missing or empty`, a mode other than 600, or `OWNER_CIDRS entry N is not an IPv4 CIDR from /24 to /32 ...` (the world and broad blocks are refused).

**Check.** Names and mode only:

```
cut -d= -f1 ~/.config/orrery/ovh-openstack.env
ls -l ~/.config/orrery/ovh-openstack.env ~/.config/orrery/ovh.env
```

**Cause.** The RC file had another key name (an older one uses `OS_TENANT_ID`, which the setup command renames), a key was left out, or the file was edited by hand.

**Fix.** Rewrite the credentials file with the command of [setup.md, section 7](setup.md#7-ovhcloud-the-account-the-project-and-the-two-files-owner-once-step-7); `chmod 600` both files; keep `ovh.env` to one line, `OWNER_CIDRS=<address>/32`.

## Velero's location is not Available

**Symptom.** `kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig -n velero get backupstoragelocations.velero.io` shows no `r2`, or its `PHASE` is `Unavailable`; or the Pod `velero` is `ContainerCreating`; or a backup is `PartiallyFailed` or `FailedValidation`.

**Cause.** One of four. (1) `scripts/gitops.sh up` has not made the location: `backup-s3.env` did not exist, or the `velero` Application was not Synced when `up` waited for its CRD (it names `backupstoragelocations.velero.io` and stops). (2) The Secret `velero-r2-credentials` is missing, so the Pod waits for its volume: `kubectl -n velero describe externalsecret velero-r2-credentials`. (3) The AWS plugin attached its default CRC32 checksum, which R2 refuses; the location's `config.checksumAlgorithm` must be the empty string (`up` sets it). (4) The key is wrong or lacks write access to the bucket.

**Check.**

```
K=~/.local/state/orrery/local/kubeconfig
kubectl --kubeconfig "${K}" -n argocd get applications.argoproj.io velero
kubectl --kubeconfig "${K}" -n velero get secrets velero-r2-credentials
kubectl --kubeconfig "${K}" -n velero get backupstoragelocations.velero.io r2 -o jsonpath='{.status.phase} {.status.message}{"\n"}'
kubectl --kubeconfig "${K}" -n velero logs deployment/velero --tail 50
```

The message and the log name the S3 error code (`XAmzContentSHA256Mismatch` or `NotImplemented`: the checksum; `InvalidAccessKeyId` or `AccessDenied`: the key). They are the provider's errors; they do not hold the key.

**Fix.** Make `~/.config/orrery/backup-s3.env` (mode 600, [build.md](build.md)) and run `make gitops-up` again once the Application `velero` is Synced: it makes the location again and writes into OpenBao the keys it lacks, and prints nothing from the file (a changed key: [rotate the R2 token](operate.md#rotate-the-r2-token)). For the checksum, `kubectl --kubeconfig "${K}" -n velero get backupstoragelocations.velero.io r2 -o jsonpath='{.spec.config}{"\n"}'` must show `"checksumAlgorithm":""`.

## etcd-offsite fails or lists nothing

**Symptom.** `make etcd-offsite-backup` ends in `✗`, or `make etcd-offsite-fetch` finds no copy after a successful run.

**Cause.** The message says which step failed, with the bucket as `<bucket>` and every value of the file masked. `backup-s3.env` is missing or has a mode other than 600 (named, no value shown); the kube-system namespace UID could not be read (the cluster is down, or `~/.local/state/orrery/local/kubeconfig` is missing: the build id comes from it); the snapshot step failed (no control plane answered etcd: [make etcd-snapshot](operate.md#back-up-and-recover-etcd)); the file lacked the age header (refused, nothing uploaded); or the client's error (`InvalidAccessKeyId`, `AccessDenied`, `NoSuchBucket`, a network error). A listing under the wrong build id shows nothing: a rebuilt cluster has a new id (`make etcd-offsite-fetch BUILD_ID=<id>` names it).

**Check.** The build id: `kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig get namespace kube-system -o jsonpath='{.metadata.uid}' | cut -c1-8`. The copies under a build id: `make etcd-offsite-fetch BUILD_ID=<id>` ([the off-site restore](operate.md#keep-etcd-off-site-and-restore-from-the-off-site-copy)).

**Fix.** Correct the named cause and run `make etcd-offsite-backup` again; it is safe to repeat (each run uploads one new copy and keeps the newest 7). The local encrypted snapshot from the failed run stays in `~/.local/state/orrery/local/etcd/`.

## OVH: x509: certificate is valid for ..., not <address>

**Symptom.** `talosctl` through the load balancer fails with `x509: certificate is valid for 10.232.0.11, 127.0.0.1, ..., not <floating IP>`, or `Unavailable ... tls: failed to verify certificate`.

**Check.** Which names the node's Talos certificate carries (the node is named by its private IP, the endpoint by its listener). The node must already have its configuration:

```
talosctl --talosconfig ~/.local/state/orrery/ovh/talosconfig -e <floating IP>:50001 -n 10.232.0.11 get machineconfig -o yaml | grep -A3 certSANs
```

*Expected:* `certSANs` holds the floating IP. Before the configuration is applied, a node in maintenance mode answers without a certificate check: use `--insecure` then.

**Cause.** The configuration was applied while `endpoints.json` held another floating IP (for example after a `make machines-down` and a new `make machines-up`: the address changed), or `machine.certSANs` is missing from `talos/patches/ovh/controlplane.yaml`.

**Fix.** Run `ORRERY_ENV=ovh make up` again: the `talos/` root renders the configuration with the current address and applies it. If the node refuses the new configuration through the old address, apply it once with `talosctl apply-config --insecure` only while the node is in maintenance mode, or rebuild with `make down` and `make up`.

## OVH: preflight, security group quota leaves no room

**Symptom.** `ORRERY_ENV=ovh make machines-up` stops at the preflight with `✗ no room for 1 security groups: limit 0, in use 1` or `✗ no room for 4 security group rules: ...`.

**Check.** The same read-only call, by hand (credentials loaded as in [teardown.md](teardown.md#a-teardown-that-failed-half-way)):

```
openstack quota show --network --usage -f json | jq '.[] | select(.Resource | startswith("security_group"))'
```

*Expected when it is this:* a `Limit` that is 0 or that is less than `In Use` plus 1 (groups) or plus 4 (rules). `-1` means unlimited.

**Cause.** The project's network quota allows no new security group. The `ovh/` root makes one group, `orrery-private`, with two rules (and the project's default group uses some rules too).

**Fix.** Ask OVHcloud to raise the quota (the open quota request), or build without the group: `ORRERY_OVH_SECURITY_GROUP_ENABLED=0 ORRERY_ENV=ovh make machines-up`. With `0`, the ports get the project's default group and the preflight prints a `⚠` line. Use the same value on every `ovh` command of that build, `make ovh-firewall` and `make machines-down` included.

The preflight also reads the Octavia quota (`openstack loadbalancer quota show <project>`). It needs 6 listeners, 6 pools, 6 health monitors and 12 members. Too few is a `✗` that names the kind. A quota it cannot read is a `⚠` and the build goes on: the apply says if it is short. Ask OVHcloud for more listeners, pools, health monitors or members if the `✗` appears.

## OVH: 403 PolicyNotAuthorized when creating the router orrery-gw

**Symptom.** `tofu apply` of the `ovh/` root fails on `openstack_networking_router_v2.this` with HTTP 403: `{"NeutronError": {"type": "PolicyNotAuthorized", "message": "(rule:create_router and (rule:create_router:external_gateway_info and (rule:create_router:external_gateway_info:network_id and rule:create_router:external_gateway_info:qos_policy_id))) is disallowed by policy"}}`.

**Check.** Credentials loaded as in [teardown.md](teardown.md#a-teardown-that-failed-half-way). Both calls only read:

```
openstack router show orrery-gw -c external_gateway_info -f json
openstack network qos policy list -c ID -c Name -f value
```

*Expected when the gateway is fine:* the router's `qos_policy_id` is the ID listed next to `small_router`.

**Cause.** OVHcloud's policy refuses a router create that sets a QoS policy on the gateway ([the open issue](https://github.com/ovh/public-cloud-roadmap/issues/1237)). The same create without a policy works, and OVHcloud then applies `small_router` (size S) by itself, as [its guide](https://docs.ovhcloud.com/en/guides/public-cloud/network-services/create-private-network-gateway) says.

**Fix.** The root sets no policy, so this 403 should not come back; run the apply again. The check `gateway_is_small` reads the policy back and warns (it never fails the apply) if the gateway got another size. In that case open the Control Panel (Public Cloud, then Gateway), where the size can be changed.

## OVH: allow-list check: a port answered under 192.0.2.1/32

**Symptom.** `make ovh-allowlist-check` prints `✗ phase 3: port N answered` and `OVHcloud does not enforce the load balancer's allow-list: do not create servers.` It exits 1. A line `✗ phase 2: port N stayed silent until the 120 s deadline (K tries)` is the other failure: the listener is silent for your own address. A just-attached floating IP takes a few seconds to route, so the check retries every port of the answer phases (2 and 4) up to `ORRERY_ALLOWLIST_SETTLE_SECONDS` seconds (default 120, `ORRERY_ALLOWLIST_PAUSE_SECONDS` s between tries, default 5); a port that answers late prints `answers (after N s)`. A line `✗ ... could not test port N from this computer (no-route)` (or `unreachable`, `other`) is not an OVHcloud fault: the cause is this computer's network (no route to the floating IP), so the check proves nothing. Fix your connection, then run it again; your real addresses were restored.

A line `✗ phase 3 is not proven: ...` means nothing is known about enforcement: read the line above it (the apply failed, or a listener did not hold `192.0.2.1/32` after the apply) and see the entry below. Only `OVHcloud does not enforce ...`, printed after the listeners were read back as holding only `192.0.2.1/32`, is a verdict.

**Check.** Your real addresses are back on the listeners (the script restores them on every way out). Confirm, and look at the listener limits:

```
ORRERY_ENV=ovh make ovh-firewall
openstack loadbalancer listener list -c name -c protocol_port -c allowed_cidrs -f value
```

*Expected:* `ovh-firewall` says `no changes`. For a port still silent at the deadline, run the masked three-round connect test and look at the listeners (`API` is the floating IP: `API=$(scripts/tofu.sh ovh output -raw api_address)`; it is sensitive, so never paste it):

```
openstack loadbalancer listener list --loadbalancer orrery-api -c protocol_port -c provisioning_status -c operating_status -f value
for p in 6443 80 443 50001 50002 50003; do timeout 8 bash -c "exec 3<>/dev/tcp/${API}/${p}" && echo "${p} connected" || echo "${p} rc=$?"; done
```

Run the loop three times. For the other failure, check that your address is the one in `~/.config/orrery/ovh.env` (`curl -4 -s https://ifconfig.me`) and that the load balancer is `ONLINE` (`openstack loadbalancer list -c name -c operating_status -f value`).

**Cause.** For phase 3: the listener's `allowed_cidrs` did not keep the other address out. That is a platform fault, not a mistake of yours. For phase 2: your address changed, or the load balancer is not ready.

**Fix.** Phase 3: do not run `make machines-up`. The servers would have no other protection. Keep the project without servers, tell OVHcloud support, and run `ORRERY_ENV=ovh make machines-down` to remove the load balancer. Phase 2: run `ORRERY_ENV=ovh make ovh-firewall` after you fix `ovh.env`, wait until the load balancer is `ONLINE`, then run the check again.

**Transient case.** A restore apply can fail on a passing network or DNS error (`OpenStack connection error, retries exhausted ... lookup ...`). The script retries the restore up to `ORRERY_ALLOWLIST_RESTORE_TRIES` times (default 3, `ORRERY_ALLOWLIST_RESTORE_PAUSE_SECONDS` s apart, default 15), printing `restore try N of 3 failed`, and the exit hook restores again on the way out. The `init` and `plan` before that apply are retried automatically since PR #94; the apply keeps the loop above. If it still prints `phase 4 is not proven: your real addresses could not be restored`, run `ORRERY_ENV=ovh make ovh-firewall`, then read the listeners back (it never prints an address; every line must say `testnet=false`):

```
ORRERY_ENV=ovh scripts/tofu.sh ovh show -json | jq -r '[.values.root_module.resources[] | select(.type=="openstack_lb_listener_v2" and .name=="api")] | .[] | "\(.index) testnet=\(.values.allowed_cidrs == ["192.0.2.1/32"])"'
```

## OVH: the allow-list check: Mismatch between input and plan variable value

**Symptom.** In phase 3, `make ovh-allowlist-check` prints `Error: Mismatch between input and plan variable value` during `tofu apply`, then `✗ phase 3 is not proven: the listeners could not be limited to 192.0.2.1/32 (tofu apply failed)`. It exits 1. (Before the fix, it went on to print a false `OVHcloud does not enforce ...`.)

**Cause.** A saved plan's apply refuses an input that differs from the plan's. The check planned with `-var owner_cidrs=...`, while `scripts/tofu.sh` always sets `TF_VAR_owner_cidrs` from the owner file, so the apply saw another value.

**Fix.** This is fixed: the TEST-NET value goes through a temporary owner file (`ORRERY_OVH_ENV_FILE`) that both the plan and the apply read, and the listeners are read back before any port is judged. Update to the current `main`, and run the check again; your real addresses were restored.

## OVH: cluster-up stops with "Invalid index" on local.host_ip

**Symptom.** `ORRERY_ENV=ovh make cluster-up` stops within seconds at `tofu apply (talos)` with three `Error: Invalid index`, one per node: `k is "orrery-cp1"` against `local.host_ip is object with 3 attributes`. Nothing was applied.

**Cause.** The talos root read the laptop's nodes file (`nodes.json`: `orrery-cp1..3`) and the ovh hosts file (`hosts.ovh.json`: `orrery-ovh-cp1..3`). The root is shared, and its `nodes_file` defaults to local's. `tofu.sh` passed the hosts file per environment, but not the nodes file.

**Check.** Do the node names of the two files match?

```
jq -r 'keys[]' nodes.ovh.json; jq -r '.[].name' network/hosts.ovh.json
```

**Fix.** This is fixed: `scripts/tofu.sh` exports `TF_VAR_nodes_file` for the environment (`nodes.ovh.json` on ovh). Run the command again. `make up NODES_FILE=<file>` still overrides it.

## OVH: cluster-up stops with "Backend configuration changed"

**Symptom.** `ORRERY_ENV=ovh make cluster-up` (or `make up`) stops at once at `tofu apply (talos)` with `Error: Backend configuration changed`, and `✗ cluster.sh failed`. Nothing was applied.

**Check.** Which data directories exist. The laptop's is `talos/.terraform/`; the ovh one has its own:

```
ls -d talos/.terraform ~/.local/state/orrery/ovh/tf-data/* 2>/dev/null
```

**Cause.** The `talos` root is shared by both environments, and one `.terraform/` holds one backend path: local's `talos.tfstate`. Initializing the same directory for the ovh state path is a backend change, and OpenTofu stops rather than guess.

**Fix.** This is fixed: under `ORRERY_ENV=ovh`, `scripts/tofu.sh` sets `TF_DATA_DIR=~/.local/state/orrery/ovh/tf-data/<root>`, so each environment keeps its own init. Run the command again. Never run `tofu init -reconfigure` or `-migrate-state` by hand in `talos/`. `-reconfigure` follows any path, including a wrong one, into an empty state, which for `talos` means new cluster secrets. `-migrate-state` would copy one environment's cluster state into the other's.

## OVH: make up stops at the preflight with 'free RAM is short' although the servers exist

**Symptom.** `ORRERY_ENV=ovh make up` (machines-up, then cluster-up) stops at the preflight with `✗ free RAM (MB) is short: 44160, need 49152`, although the three servers `orrery-ovh-cp1..3` already exist. Instances and cores can be short the same way.

**Cause.** The capacity checks asked room for every node of `nodes.ovh.json`, but the servers that exist are already in the project's quota "in use", so a rerun with the machines up could never pass. This is fixed: the checks count only the servers still missing, and the line says `need 0 (3 of 3 servers exist)`.

**Check.**

```
openstack server list --name '^orrery-ovh-' -c Name -c Status
openstack quota show --usage
openstack limits show --absolute
```

*Expected:* the servers `ACTIVE`; the compute rows of `quota show --usage` hold their in-use values. If the preflight still says short after the update, the quota is really short for the missing servers: see [the preflight entry](#ovh-the-preflight-says-a-flavor-the-qos-policy-ext-net-or-the-quota-is-missing).

**Fix.** Update to the current `main` and run `ORRERY_ENV=ovh make up` again.

## OVH: a load balancer member is OFFLINE while its node is in maintenance mode

**Symptom.** After `machines-up` and before `up` has finished, `openstack loadbalancer member list <pool>` shows `operating_status` `OFFLINE` or `ERROR` for the members of the 6443, 80 and 443 pools. The Talos pools (50001, 50002, 50003) show `ONLINE`.

**Check.**

```
openstack loadbalancer pool list -c name -c id -f value
openstack loadbalancer member list <pool id> -c name -c operating_status -f value
```

*Expected:* the Talos members `ONLINE` (a node in maintenance mode answers on port 50000); the members of 6443, 80 and 443 `OFFLINE` or `ERROR` (nothing listens there yet).

**Cause.** The health monitors are TCP checks. Port 6443 opens when the control plane starts, and ports 80 and 443 when Cilium's Gateway runs. Port 50000 opens as soon as Talos boots, so `talosctl` and `make up` can already use the listeners.

**Fix.** Nothing. Run `ORRERY_ENV=ovh make up`. The 6443 members go `ONLINE` after the bootstrap, and 80 and 443 after `make gitops-up`. If a Talos member stays `OFFLINE`, the node did not boot: look at the server's console in the control panel (`openstack console log show <server>`).

## The Talos secrets bundle of one environment overwrote the other's

**Symptom.** After an `ORRERY_ENV=ovh make cluster-up` run before this fix, `~/.config/orrery/talos-secrets.yaml.age` holds the OVHcloud cluster's bundle and `talos-secrets.yaml.age.prev` local's (a second write in either environment would have lost it). On the laptop, `make talos-secrets-import` would import the OVHcloud cluster's secrets.

**Check.** Read-only, no live call, prints no secret:

```
make talos-secrets-check
ORRERY_ENV=ovh make talos-secrets-check
```

A `✗ ... does not belong to the ... cluster` names the wrong file.

**Cause.** Both environments used one bundle path. Each environment now has its own (`local/talos-secrets.yaml.age` for local, `ovh/talos-secrets.yaml.age` for ovh).

**Fix.** Commands for the owner to run, in this order. Keep the copy of the laptop's bundle until both checks pass.

```
ORRERY_ENV=ovh scripts/certs.sh bundle      # the ovh bundle, fresh from the live cluster, to its own path
cp -p ~/.config/orrery/talos-secrets-laptop.yaml.age.keep ~/.config/orrery/talos-secrets.yaml.age
make talos-secrets-check
ORRERY_ENV=ovh make talos-secrets-check
```

Only when both say `✓`, delete `~/.config/orrery/talos-secrets-laptop.yaml.age.keep`.

## OVH: the nodes reboot about every 70 minutes; the API answers EOF

**Symptoms.**
- `kubectl` says `Unable to connect to the server: EOF` through the load balancer. The members of ports 6443, 80 and 443 and most Talos listeners are in `ERROR`.
- The serial console (`openstack console log show <server>`) shows `error running phase 9 in boot sequence ... context deadline exceeded`, then `rebooting in 10 seconds`, again and again.
- `talosctl --nodes <ip> --endpoints <node listener> services` shows `ext-qemu-guest-agent` as `Waiting` for `/dev/virtio-ports/org.qemu.guest_agent.0` to exist.

**Cause.** The image schematic has the `siderolabs/qemu-guest-agent` extension, whose service waits for the virtio channel `org.qemu.guest_agent.0`. On OpenStack, Nova adds that channel only when the Glance image has the property `hw_qemu_guest_agent=yes`. OVHcloud's own images carry it; the image `scripts/ovh-image.sh` made before this fix did not. The last boot phase (start all services) never finishes, fails after about 70 minutes, and Talos reboots. Kubernetes can show Ready in between, so `make cluster-up` passed before `check_talos_services` existed.

**Checks.**

```
openstack image show <image> -c properties        # hw_qemu_guest_agent='yes'?
talosctl --nodes <ip> --endpoints <node listener> services | grep ext-qemu-guest-agent
```

**Fix.** Run `ORRERY_ENV=ovh make ovh-image` (it sets the property on the existing image and reads it back), then recreate the servers: `ORRERY_ENV=ovh make down`, then `ORRERY_ENV=ovh make up`. Nova copies image properties when it creates a server, so setting the property on the image does not change servers that exist.

## A script says "works on the local environment only"

**Symptom.** `ORRERY_ENV=ovh make stop` (or `start`, or `scripts/virt.sh`) prints `✗ stop.sh works on the local environment only` and exits 2 (every refusal for the wrong `ORRERY_ENV` exits 2: `ovh-check.sh`, `ovh-allowlist-check.sh` and `ovh-firewall.sh` under `local` print `✗ <script> needs ORRERY_ENV=ovh`, and `tofu.sh` prints `✗ root <root> does not belong to ORRERY_ENV=<env>`; run them with the other `ORRERY_ENV`). (`status.sh` runs on ovh since T7d: it reads the OpenStack project.)

**Cause.** These three scripts talk to libvirt (`virsh` at `qemu:///system`), which the OVHcloud environment does not have. Before this check they would have run virsh against the nodes of the laptop's `nodes.json`.

**Fix.** On the laptop run them without `ORRERY_ENV=ovh` (unset it, or `ORRERY_ENV=local`). For ovh: `ORRERY_ENV=ovh make ovh-check` lists what the project still holds; `ORRERY_ENV=ovh make down` tears the cluster and servers down.

## OVH: the output shows `***`, `<id>` or `<api>` where I need the value

**Symptom.** A plan, an error or a pasted command output shows `***`, `<id>` or `<api>`. Or `scripts/redact.sh` prints `not loaded: <file> is missing`.

**Cause.** On purpose: the scripts mask the registered values (your addresses, the project, the account, the R2 keys) in what a person reads. See [Redaction](scripts.md#redaction). `not loaded` means that file was not found, so its values are not masked in that run.

**Fix.** Read the real value from the file it came from (`~/.config/orrery/ovh.env`, `ovh-openstack.env`, `backup-s3.env`; never paste it). If you need data, use a command whose stdout is data (`scripts/tofu.sh ovh output -raw NAME`, `show -json`): those are not masked. Create the missing file ([setup.md](setup.md)) and run the filter again.

## `make scripts-check` runs for minutes and memory climbs (shellcheck)

**Symptom.** `make scripts-check` (or `shellcheck -x` on one file) does not finish, and shellcheck's memory grows by gigabytes until the kernel kills processes.

**Cause.** A source cycle. `.shellcheckrc` has `source-path=SCRIPTDIR`, which resolves a `# shellcheck source=NAME` directive from the directory of the top-level script. If a library in `scripts/lib/` has the same file name as a script in `scripts/` or `scripts/check/`, the directive names that script, which sources the library again, and `shellcheck -x` follows the loop without end.

**Fix.** Find the file under a memory cap, one file at a time: `for f in scripts/*.sh scripts/lib/*.sh scripts/check/*.sh; do systemd-run --user --scope --quiet -p MemoryMax=2G -p MemorySwapMax=0 .tools/bin/shellcheck -x "$f" || echo "$f"; done` (a killed run prints the file). Rename the library so no file name in `scripts/lib/` equals one in `scripts/` or `scripts/check/` (`tests/redact.bats` checks this). Always run lint suites under such a cap.

## A bats file passes under `make scripts-check` but fails alone

**Symptom.** A test file passes in `make scripts-check` and fails (or waits for minutes) when run as `.tools/bin/bats tests/<file>.bats`.

**Cause.** `scripts/lib/common.sh` puts `.tools/bin` (the real kubectl, tofu, talosctl) ahead of `PATH` unless the exact same string is already there. A test that spells that directory differently puts the real tools before the stubs. `make scripts-check` hides it, because the Makefile exports the right spelling.

**Fix.** The `setup()` of the file must call `stub_path "${BATS_TEST_DIRNAME}/stubs"` (after `load lib/stub-path`), never set `PATH` by hand; `tests/stub-path.bats` fails on a hand-written stubs `PATH`. Stop a run that waits: a test over 60 s fails by itself (`BATS_TEST_TIMEOUT`).

## A script says `orrery never needs root`

**Symptom.** `✗ orrery never needs root; run it as your user`, exit 2, before anything runs.

**Cause.** The script ran as uid 0 (`sudo make ...`, a root shell). orrery would leave root-owned state and files under your home, which your next normal run could not write.

**Fix.** Run it as your own user. If some root-owned file is already in `~/.local/state/orrery/local` or `~/.config/orrery`, fix it once with `sudo chown -R "$USER" <path>`.

## A script refuses a secret file: missing, symlink, other owner or loose mode

**Symptom.** `✗ <file> is missing (<hint>)`, `is a symlink; point it at the real file`, `is not a regular file`, `is owned by another user (uid N); it must be yours`, or `must have mode 600 (run: chmod 600 <file>)`, exit 2. It covers the OVHcloud credentials and owner files, `backup-s3.env`, the age key, the Talos bundle, the Argo CD deploy key, the Grafana password and the state passphrase.

**Cause.** A secret file must be a regular file of yours with mode 600 or stricter. A symlink could point anywhere; another owner could have changed it; a looser mode lets other users read it. The missing case used to exit 1 (it is exit 2 now).

**Fix.** Create the file as the hint says. For the mode, run the `chmod 600` the message prints. For a symlink, copy the real file over it. For another owner, `sudo chown "$USER" <file>`. The file's content is never read by the check.

## A script says the Kubernetes API does not answer

**Symptom.** `✗ the Kubernetes API does not answer (kubeconfig ~/.local/state/orrery/local/kubeconfig); run make status`, exit 2, before the script changes anything. Shown by `gitops-down`, `gitops-status`, `nodes.sh`, `upgrade.sh` and `writer.sh`.

**Cause.** `kubectl get --raw /readyz` failed or took over 10 s: the cluster is down or still booting, the kubeconfig is stale (after a rebuild or a CA rotation), or on ovh the load balancer address changed.

**Fix.** `make status` (laptop) or `ORRERY_ENV=ovh make ovh-check` shows what is up. Start the cluster (`make start`), or fetch a fresh kubeconfig (`make cluster-up`), then run the command again.

## A script says `stopped by SIGINT`, `SIGTERM` or `SIGHUP`

**Symptom.** `✗ <script> stopped by SIGINT (exit 130, Ns)` (Ctrl-C), `SIGTERM (exit 143, Ns)` or `SIGHUP (exit 129, Ns)` (the terminal closed), then the lines of what the exit path did (a node left cordoned, the restored addresses, `log: ...`).

**Cause.** The run received that signal. It is not a failure of the script: it stopped where you stopped it, after running its exit hooks (`remove_plaintext`, `rolling::left_cordoned`, the restore of the allow-list) and removing its temporary files. A child that was running (tofu, talosctl) finished or died first; the script reacts when it is gone.

**Fix.** Read the lines after it. A node left cordoned: run what it prints (re-run the command, or uncordon). A `could not restore your addresses` line: run `make ovh-firewall` now. Otherwise run the command again. Exit 143 or 129 after `kill` or a closed terminal is the same path as 130.

## The error line names a file and line, then `command failed`

**Symptom.** `<script>: <file>:<line>: command failed (exit N): <command>` (for example `scripts/etcd.sh:119: command failed (exit 1): age-keygen -y "${KEY}"`).

**Cause.** A command failed under `set -e`. The file and line are the first frame outside `scripts/lib/`: your script's own call, not the library's inside it. For a command run through `run`, the command is the expanded argv, quoted so it can be pasted and masked like the `▶` line before it; it is never the text `"$@"`. A later `✗ <script> failed (exit N, Ns)` line closes the run (after a scrub or a `left_cordoned` hook; it is there on every errexit death).

**Fix.** Run the printed command by hand (`... 2>&1 | scripts/redact.sh` when it may print secrets), or read the run log named on the last line.

## `names: <RULE> <subject>: <why>` (`names: N violations`)

**Symptom.** `make scripts-check` ends with lines like `names: N2.7 nodes.ovh.json: an environment variant is <name>.<env>.<ext>, not -ovh before the extension`, then `names: N violations, M excepted (blocking)`, and exit 1: the gate blocks, so `make scripts-check` and the CI "Scripts" job fail. Or `tools/naming-exceptions.txt:<n>: stale exception` or `malformed`, and exit 1.

**Cause.** The names gate (`scripts/check/names.sh`, see "The names gate" in `scripts.md`) found a name that breaks `NAMING.md`. `<RULE>` is the id of `NAMING.md` (convention 2.1.0): N1 glossary, N2.4 file-name case, N2.6 sequenced docs, N2.7 and N2.8 environment variants (N2.8: "a program for one environment puts it first: ovh-<name>.sh"), N3.3, N3.4, N3.6 and N3.8 environment variables ("a duration names its unit", "a boolean name is positive"), N4.1 and N4.3 make targets and script names against the area words, N5.2, N5.3, N5.4 and N5.5 shell names ("a function is snake_case", "a global that changes is lower_snake", "no global of one or two letters"), N5.6 long options ("kebab-case"), N6.1, N6.3 and N6.6 OpenTofu ("the terraform block lives in terraform.tf"), N7.3 label prefix, N8.2 workflows, N11.4 fixtures, N17 the copy; `<subject>` is a path, `path:name` or `Makefile:target`. `names.sh --report` lists the same lines and exits 0. A `stale exception` is a line of `tools/naming-exceptions.txt` that matches no violation (the name was renamed or the glob is wrong); `malformed` is a line that is not `<RULE> <subject-glob>  # <reason>`.

**Fix.** Rename to the form `NAMING.md` gives (the section for the rule says which). An exception is right in three cases only: the name is upstream's (a tool's or chart's own, `upstream name ...`), it is a live name that moves at the next rebuild (`class D, next rebuild`), or it holds a glossary "Not" word for a different concept (the reason names the glossary row). Add `<RULE> <subject-glob>  # <reason>` to `tools/naming-exceptions.txt`, with the subject exactly as the gate prints it, its kind and its reason, never a blanket pattern. Delete a stale line; give a malformed one its reason. A name you cannot classify is not silenced: leave the violation and ask.

`names: N17 NAMING.md: NAMING.md's shared part was edited by hand; run make naming-sync` means the text between the `naming:shared` markers no longer matches the sha256 in line 1 (or line 1 is not `<!-- lodestar-naming X.Y.Z sha256=<hex> -->`). Undo the edit and run `make naming-sync` (`FROM=<file or URL>` for another source); a change to the convention is made in lodestar-platform/.github first. `naming-sync.sh` exits 2 when its source lacks the markers, and `--check` exits 1 naming both versions when the copy is behind.

## `⚠ <name> is now <name>; <name> stops working on 2027-01-15`

**Symptom.** A run prints one line like `⚠ ORRERY_ENV=laptop is now ORRERY_ENV=local; ORRERY_ENV=laptop stops working on 2027-01-15`, or the same for `ORRERY_NODES` (now `ORRERY_NODES_FILE`) or `make up NODES=<file>` (now `NODES_FILE=<file>`), or one of the environment variables of task 10c2 (for example `GITOPS_TIMEOUT`, now `ORRERY_GITOPS_TIMEOUT_SECONDS`; `OVH_SECURITY_GROUP=off`, now `ORRERY_OVH_SECURITY_GROUP_ENABLED=0`), and then carries on.

**Cause.** The name was renamed in task 10c. The old one still works, as the new one, until 2027-01-15, and says so once per run.

**Fix.** Use the new name (the table "Renamed names" in [scripts.md](scripts.md)): change your shell profile, your notes and any script of yours. After 2027-01-15 the old name is ignored.

## `✗ <name> and <name> are both set, to different values`

**Symptom.** A run stops at once, exit 2, with `✗ ORRERY_NODES and ORRERY_NODES_FILE are both set, to different values; set only ORRERY_NODES_FILE` (or `NODES and NODES_FILE` under `make`).

**Cause.** The old and the new name of one setting hold different values. orrery does not guess which you meant.

**Fix.** Unset the old one (`unset ORRERY_NODES`, or drop `NODES=` from the command) and keep the new one.

## `⚠ the local state is still in ~/.local/state/orrery` (and the bundle)

**Symptom.** Every run prints `⚠ the local state is still in ~/.local/state/orrery; make state-move moves it to ~/.local/state/orrery/local`, or `⚠ the local Talos secrets bundle is still ~/.config/orrery/talos-secrets.yaml.age; make state-move moves it to ~/.config/orrery/local/talos-secrets.yaml.age` (for ovh: `talos-secrets-ovh.yaml.age`), once per run.

**Cause.** `~/.local/state/orrery/local` does not exist yet, but local's files (`kubeconfig`, `talosconfig`, the tofu states, `logs/`, `host/`, `etcd/`, ...) are still at the root of `~/.local/state/orrery`; or the bundle is still at its old name. The scripts use the old places meanwhile, so nothing is broken.

**Fix.** Move once: [Move to the per-environment layout](operate.md#move-to-the-per-environment-layout) (`DRY_RUN=1 make state-move`, then `make state-move`). The old places stop working on 2027-01-15.

## `⚠ the local state is split between ~/.local/state/orrery and ~/.local/state/orrery/local`

**Symptom.** Every run prints `⚠ the local state is split between ~/.local/state/orrery and ~/.local/state/orrery/local; make state-move finishes the move`, and a run that changes state (`make up`, `cluster-up`, `gitops-up`, `certs-rotate`, ...) stops at once with `✗ the local state is split ...` and exit 2.

**Cause.** An earlier `make state-move` stopped between two moves (Ctrl-C, a full disk): some of local's files are in `~/.local/state/orrery/local`, the rest are still at the root. A run on half the files could plan against an empty tfstate, so only reads and the move itself are allowed.

**Fix.** Run `make state-move` again (`DRY_RUN=1 make state-move` shows what is left). It moves what is left and refuses only on a name that is in both places.

## `make state-move` stops

**Symptom.** `✗ these names are in both ~/.local/state/orrery and ~/.local/state/orrery/local: kubeconfig ...; nothing was moved`, `✗ ~/.config/orrery/<env>/talos-secrets.yaml.age exists already; ... (nothing was moved)`, or `✗ another orrery run holds the local lock` (or `the ovh lock`: the bundles of ovh move too). Exit 2 in each case.

**Cause.** A name to move is already in the new place, so a move would overwrite it (a run wrote there after a half move), or another run holds a lock.

**Fix.** Look at what the message names (names only; the script never reads a file). Keep the copy you want: move or remove the other by hand. For a lock, wait for the run, or see the entry on the lock above. Then run `make state-move` again; nothing was changed by the refused run.


## `✗ <NAME>=<value>: use 1 or 0`

**Symptom.** A run stops at once, exit 2, with one line such as `✗ DRY_RUN=2: use 1 or 0` or `✗ ORRERY_YES=maybe: use 1 or 0`, before anything changed.

**Cause.** `NAME` is a yes-or-no setting (`DRY_RUN`, `ORRERY_YES`, `ORRERY_LOG_ENABLED`, `ORRERY_OVH_SECURITY_GROUP_ENABLED`) and its value is none of the accepted ones. They are `1`, `true`, `yes` and `on` for on, and `0`, `false`, `no`, `off`, empty or unset for off, in lower case (`is_on` in [scripts.md](scripts.md)). A typo such as `ON` or `2` is refused, not guessed: a mistyped `DRY_RUN` must not run for real.

**Fix.** Write the setting as `1` or `0`: `DRY_RUN=1 make up`, or `unset NAME` for the default. `DRY_RUN=0` means off.

## `✗ <operation> is a break-glass operation`

**Symptom.** `make etcd-recover`, `make certs-rotate` or `make talos-secrets-import` stops with exit 2 and `✗ etcd-recover is a break-glass operation: ORRERY_YES=1 and -y do not answer it ... set ORRERY_BREAK_GLASS=etcd-recover`, before anything changed.

**Cause.** These three operations cannot be undone by a rebuild (etcd wiped, the CAs replaced, the talos root's machine secrets replaced). `ORRERY_YES=1` answers every ordinary confirmation but not these; each wants its own name, the name of its make target. Either there is no terminal to type it on, or `ORRERY_BREAK_GLASS` is unset or holds another name (`ORRERY_BREAK_GLASS=certs-rotate` does not answer `talos-secrets-import`).

**Fix.** On a terminal, run it and type the operation's name when asked (`etcd-recover`, `certs-rotate`, `talos-secrets-import`). Unattended, and only when you mean it: `ORRERY_BREAK_GLASS=<operation> make <operation>`. `make certs-rotate` asks twice (before the rotation and before it applies the plan); the one variable answers both. Typing anything else is exit 1 and nothing changes.

## `✗ the state changed since the plan; run the target again`

**Symptom.** `make up`, `cluster-up`, `down` or another apply stops after you confirmed, exit 1, with this line (tofu said `Saved plan is stale`).

**Cause.** `scripts/tofu.sh` plans, shows the changes, asks, then applies that saved plan. If the state changed in between (another run, a manual `tofu`, a refresh of a resource that moved), tofu refuses the old plan, and nothing was applied.

**Fix.** Run the same target again: it makes a new plan and asks again. If it repeats, look for another run (`make status`, and the lock entry above) and for a `tofu` you started by hand.

## `tofu plan failed (exit N); nothing was applied`

**Symptom.** `make up`, `cluster-up`, `down` or another apply stops before any change is listed, with the plan's own error text above this line.

**Cause.** The plan step of `scripts/tofu.sh` failed (a provider error, a missing variable, a locked state). The text is printed only now, through the redaction, because a plan's text carries values.

**Fix.** Read the error above the line and fix its cause; nothing changed, so run the target again.

## Exit 3 from `ovh-firewall.sh`: `the plan changes more than the load balancer listeners`

**Symptom.** `make ovh-firewall` prints a `✗` line per resource it would change besides the listeners, then `✗ the plan changes more than the load balancer listeners: nothing was applied`, and exits 3.

**Cause.** 3 means a policy refused the request: orrery understood it and its rules say no. `ovh-firewall` changes only the listeners' allowed addresses; a plan that also changes servers, security group rules or the network is not an address change (for example the state is empty, or `main.tf` changed since the last `make machines-up`).

**Fix.** Read the listed resources. If they are real changes you want, run `make machines-up`, which shows and asks about the whole plan. If you only changed `OWNER_CIDRS`, find why the plan has more (a changed `main.tf`, a missing state) before running `ovh-firewall` again.

## `⚠ tofu failed (exit N), attempt 2 of 3 in 10s`

**Symptom.** A line like this (the command is `tofu`, `sg`, `openstack` or `talosctl`) appears during `make machines-up`, `machines-down`, `ovh-preflight` or `ovh-check`, then the run goes on. On 2026-12-12 the same causes stopped whole runs: a DNS lookup that failed, and `connection reset by peer` during the refresh of `machines down`.

**Cause.** A read failed on the network (DNS, a connection reset, a call that hung past its timeout: exit 124). Since PR #94 `init`, `plan`, `show` and `output` of `tofu.sh`, the OpenStack reads and the `talosctl` reads in the waits are retried automatically: up to 3 tries, 10 s then 20 s apart, each with its own timeout (300, 900, 120 and 60 s). An apply, a create, a set and a delete are never retried.

**Fix.** Nothing, when the next try works. If the third try fails too, the run stops with that try's exit status and error: read it, fix the network or the credentials, and run the target again, which plans again. A flavor or image that is truly missing also takes the three tries (30 s of pauses) before it is reported.

## `curl: (28) Operation timed out` or `Operation too slow` while downloading

**Symptom.** `make image-fetch`, `make ovh-image`, `make tools` or `make addons-verify` (the pinned tool downloads and the Gateway API CRD file) stops at `downloading <file>` (or at `schematic ID from the factory`) with `curl: (28) Operation timed out after ... milliseconds`, or `curl: (28) Operation too slow. Less than 10240 bytes/sec transferred the last 60 seconds`. The `.part` file is removed.

**Cause.** curl exit 28 means a time limit ended the call. Now the schematic request gives up after 10 s to connect and 60 s in all, and the image download after 10 s to connect, 1800 s in all (30 minutes), or when it moves less than 10 KiB/s for 60 s. Before, a stalled connection waited for the operating system, for hours. The tool downloads give up after 10 s to connect and 300 s per try, and the Gateway API CRD file after 10 s to connect and 120 s per try (it tries up to 6 times). The tool downloads retry a timeout three times, 5 s apart, so a timeout you see was already tried 4 times. A dead link to the host, a captive network or a very slow line causes it.

**Fix.** Check that factory.talos.dev answers from this machine, then run the same target again: it downloads from the start and keeps a cached, verified image. On a line too slow to finish the image in 30 minutes, download over a faster line, then run the target again.

## `make tools` stops with `curl: (22) The requested URL returned error: 504` (or 502, 503, 429)

**Symptom.** `make tools`, locally or in a CI job's `Run make tools` step, prints `curl: (22) The requested URL returned error: 504` (or 502, 503, 429), then `tools.sh: download of <tool> <version> failed (curl exit 22)` and `✗ tools.sh failed (exit 22, …)`.

**Cause.** The release server (GitHub's, for most pins) answered with a server error. A tool download retries a timeout or an HTTP 408, 429, 500, 502, 503 or 504 three times, 5 s apart, so this one was already tried 4 times. A 404 is not retried: the release or the file in `tools/pins.tsv` moved. A connection reset is a different entry: see [`make tools` retries a reset download](#make-tools-retries-a-reset-download-curl-exit-35-52-or-56).

**Fix.** Run the job or the target again; a server error rarely lasts. If it fails again, open the release URL from `tools/pins.tsv` by hand (`curl -fsSIL <url>`) to see whether the release or the file moved.

## `make tools` retries a reset download (`curl exit 35`, `52` or `56`)

**Symptom.** `make tools`, locally or in a CI job's `Run make tools` step, prints `⚠ download of <tool> reset (curl exit 35), attempt 2 of 3` (or exit 52, 56) and goes on. If the third try is reset too, the run stops with `tools.sh: download of <tool> <version> failed (curl exit 56) after 3 attempts` and `✗ tools.sh failed (exit 56, …)`.

**Cause.** A connection reset during TLS (35), an empty reply (52) or a reset while receiving (56). curl's own `--retry` does not cover these, so `tools.sh` runs the download up to 3 times, 5 s apart; any other exit fails at once.

**Fix.** The cause is transient: run `make tools` or the CI job again. If it fails again, open the release URL from `tools/pins.tsv` by hand (`curl -fsSIL <url>`) and check the network (a proxy or a firewall that resets TLS).

## `✗ ruff: the Python files have lint findings or are not formatted`

**Symptom.** `make scripts-check` prints ruff findings (`F401 ...`, `Would reformat`/`1 file would be reformatted`) and `✗ ruff: the Python files have lint findings or are not formatted (run: make scripts-fmt)`.

**Check.**

```
.tools/bin/ruff check --no-cache scripts/*.py tests/*.py
.tools/bin/ruff format --check --no-cache scripts/*.py tests/*.py
```

*Expected:* both end clean. The first lists lint findings (rule code and line), the second the files it would reformat.

**Cause.** A Python file breaks a rule of `ruff.toml` or is not in ruff's format.

**Fix.** `make scripts-fmt` fixes what ruff can fix and formats the files; fix the rest by hand. Where a rule is wrong for one line, add `# noqa: <rule>` with the reason on the same line, never a blanket skip.

## `✗ mypy: type errors in the Python files (see above)`

**Symptom.** `make scripts-check` prints `file.py:LINE: error: ... [code]` lines and `✗ mypy: type errors in the Python files (see above)`.

**Check.**

```
.tools/bin/mypy --cache-dir=/dev/null scripts/*.py tests/*.py
```

*Expected:* `Success: no issues found in N source files` (N: the Python files in `scripts/` and `tests/`).

**Cause.** A function has no type hints, or a hint disagrees with the code (`mypy.ini` is `strict`).

**Fix.** Add or correct the hints by hand; `make scripts-fmt` cannot. A `# type: ignore[code]` needs the reason on the same line. Also here: `ruff not found; run make tools` or `mypy not found; run make tools` (exit 127) means the pinned tools are not installed: run `make tools`. `no Python files under scripts/ or tests/` (exit 2) means the files moved: the two steps refuse to check nothing.

## CI's `Scripts (shellcheck, shfmt, bats)` job is cancelled, and `CI OK` fails

**Symptom.** A CI run shows the Scripts job as cancelled (not failed) after about its time limit, with no `not ok` line in its log, and `CI OK` fails because of it.

**Check.**

```
gh run view <run id> --json jobs -q '.jobs[] | "\(.name): \(.conclusion) \(.startedAt) \(.completedAt)"'
```

*Expected:* the Scripts job ran close to its `timeout-minutes` in `.github/workflows/ci.yml`.

**Cause.** The job hit its time limit while the tests were still running. The suite grows with every change: with 1313 tests it took 8 to 10 minutes on the runner, so the old 10-minute limit cancelled a run on `main` on 2026-12-14 (PR #97). The limit is now 20 minutes.

**Fix.** Re-run the failed job (`gh run rerun <run id> --failed`). If runs come close to the limit again, raise `timeout-minutes` in a pull request. (`make scripts-check` already runs the files in parallel, `BATS_JOBS` sets how many; the 2-core runner took about 6 minutes.) A cancel that is not near the limit is a hung test: read the last lines of the job's log to find it.

## A test fails only in the parallel run

**Symptom.** `make scripts-check` shows a `not ok` that passes when its file runs alone.

**Check.**

```
make scripts-check BATS_JOBS=1
PATH="$PWD/.tools/bin:$PATH" BATS_TEST_TIMEOUT=60 .tools/bin/bats tests/<file>.bats
```

*Expected:* serial and alone, the test passes.

**Cause.** Two files at once share something: a path outside `BATS_TEST_TMPDIR` (a fixed `/tmp` name, `~/.cache`), a port, a lock, or a background process a test left running (rush then reports the file failed with `WaitDelay expired before I/O complete`: kill the process in `teardown`). Or the test measures time (a rate, an outage, a stall) and a busy machine breaks its bound.

**Fix.** Make the path private to the test, or stub `sleep` (`tests/stubs/nosleep`). Widen a time bound only with a comment that says why, and never so far that the bug would pass. A file that cannot be made safe gets `# bats file_tags=serial` after its first line: it then runs in a second, serial pass. Never delete or skip the test.

## Tests fail only with `V=1`, `ORRERY_ENV` or `DRY_RUN` set

**Symptom.** `V=1 make scripts-check`, or a bats run from a shell that exports `ORRERY_ENV=ovh`, `ORRERY_YES` or `DRY_RUN`, fails tests that pass in CI.

**Check.**

```
env | grep -E '^(ORRERY_|DRY_RUN|NO_COLOR)'
```

*Expected:* nothing, or only the variables you meant.

**Cause.** A test asserts a script's exact output, and the caller's setting changed it. `scripts/check/scripts.sh` runs bats without the run-wide settings, and `tests/setup_suite.bash` unsets every `ORRERY_*`, `DRY_RUN` and `NO_COLOR`; a test that fails anyway reads its setting before `setup_suite.bash` runs, or sets it itself.

**Fix.** Set what the test needs inside the test (`ORRERY_ENV=ovh run ...`), never rely on the caller's environment; run the file with `env -i PATH="$PATH" HOME="$HOME" ...` to confirm.

## `not confirmed (the answer was not yes); nothing was changed`

**Symptom.** A mutating run stops at its confirmation with that line (or `… was not <operation>` for a break-glass operation), exit 1.

**Cause.** The answer was not exactly `yes` (or the operation's name), for example a trailing space or a capital letter. The line does not repeat what was typed, so a secret pasted by mistake is not printed or logged.

**Fix.** Run the target again and type `yes` (or the operation's name) exactly, or set `ORRERY_YES=1` for an unattended run (not for break-glass operations).

## `make gitops-scan` fails: `is not installed`, `is not the pinned`, `kubescape gave no JSON result`, `kubescape exited N`, `kubescape read N resources` or `needs a non-empty "reason"`

**Symptom.** `make gitops-scan` ends with a `✗` line of one of these kinds. A `⚠` line (medium and low findings, or an exception due for review) is not a failure; a `✗` for a high or critical finding is the next entry.

**Cause.** `is not installed` or `is not the pinned`: `make tools` has not run since the pins `kubescape`, `kubescape-nsa`, `kubescape-mitre` or `kubescape-inputs` changed, or a file in `.tools/opt` was altered. `the chart render failed`: the chart pull needs the network (see the lines above it). `no JSON result` or `exited N`: kubescape crashed; the last lines of its log are printed and the whole log is `.tools/cache/kubescape/scan-<env>.log`. `read N resources`: the render shrank or the paths matched nothing (the floor `FLOOR_RESOURCES` in `scripts/check/gitops-scan.sh`). `needs a non-empty "reason"`: an entry of `gitops/kubescape-exceptions.json` has none.

**Fix.** `make tools`, then run again. After a deliberate change in the number of resources, set the floor to the count in the `⚠`/`✓` lines. Add a `reason` to the exception, or remove it. The scan itself makes no network call (checked under `strace -f -e trace=connect`: none); the chart pull before it does.

## `make gitops-scan`: `<env>: the chart render failed or is empty (see above)`

**Symptom.** One `✗` line per environment, no kubescape run for it.

**Cause.** `scripts/addons.sh render-apps` failed (almost always a chart pull that got no answer; the lines above name the chart) or printed nothing.

**Fix.** Run `make gitops-lint`: it shows the same render error. When the network is back, run `make gitops-scan` again.

## `make gitops-scan`: `kubescape-<name>: no pin in tools/pins.tsv` or `kubescape-<name> <version> is not installed (run make tools)`

**Symptom.** The first `✗` line, before any scan, names `kubescape-nsa`, `kubescape-mitre` or `kubescape-inputs`.

**Cause.** The row is missing from `tools/pins.tsv` (an edit removed it), or `make tools` has not installed the file since the pin was added or its version changed.

**Fix.** Restore the row (name, version, `any`, the regolibrary release URL, sha256), then `make tools`.

## `make gitops-scan`: `kubescape-inputs: no settings.postureControlInputs object in the pinned file`

**Symptom.** A `✗` line before any scan.

**Cause.** The pinned `default_config_inputs` of the regolibrary release has no `settings.postureControlInputs` object (a release changed its layout, or the pin points at another asset). The scan derives `controls-inputs.json` from that object.

**Fix.** Download the asset the pin names and look at its keys; use the release's file that holds the controls' inputs, or adapt the `jq` in `artifacts()` of `scripts/check/gitops-scan.sh` and its test.

## `make gitops-scan`: `gitops/kubescape-exceptions.json is missing` or `must be a JSON array and every entry needs a non-empty "reason" and a "reviewBy" date`

**Symptom.** A `✗` line before any scan.

**Cause.** The file was deleted, is not valid JSON, is not an array, or an entry has no `reason` or no `reviewBy` (YYYY-MM-DD).

**Fix.** Restore the file (an empty array is valid), or give every entry a `reason` saying why the finding is accepted and a `reviewBy` date.

## `make gitops-scan`: a new binding to a built-in role (`<env>: <kind> <ns>/<name> is bound to <role>, a role the render does not define, by <binding>, and is not in gitops/builtin-role-bindings.json`)

**Symptom.** A `✗` line naming the role, the subject (ServiceAccount `namespace/name`, or a User or Group) and the binding.

**Cause.** A chart (new, or a new version) binds a subject to a ClusterRole that the render does not define: a built-in one such as `cluster-admin`, `admin`, `edit`, `view` or `system:*`. Kubescape reads only rendered rules, so it cannot see what the grant allows (`admin` and `edit` read Secrets; `cluster-admin` does everything).

**Fix.** Read the chart's template for the binding and decide what the component needs. Either change the values so the binding goes away or is narrower, or add an entry to `gitops/builtin-role-bindings.json` with `role`, `kind`, `namespace` (ServiceAccount only), `name`, a `reason` saying what the component does with the grant, and a `reviewBy` date. An entry that no render binds any more is a `⚠` (stale): delete it. Other `✗` lines name a malformed entry (keys, empty reason, bad date) or a past `reviewBy`.

Other messages of the same check:
- `<env>: no ClusterRole or binding found in the scanned objects`: the render and the plain manifests under `gitops/` hold no ClusterRole, or no ClusterRoleBinding or RoleBinding, so the check saw nothing (a failed read, or a render that shrank). Run `make gitops-lint` and look at the render; it is never a pass.
- `<env>: the chart render holds no ClusterRole or binding`: the chart render alone has none (the plain manifests do not stand in for it). Same fix: look at the render (`scripts/addons.sh render-apps`).
- `<env>: the bindings to built-in roles could not be read from the render and the plain manifests`: `yq` failed on the render or a manifest (a malformed document). Run `yq . <file>` on the files under `gitops/` to find it.
- `<env>: could not list the manifests under <path>`: `find` failed on that path (permissions). Fix the path.
- `gitops/builtin-role-bindings.json: <role> <kind> <ns>/<name> is listed more than once`: two entries have the same role, kind, namespace and name. Delete one.
- `could not work out the date 30 days from <date>` (prefixed with `gitops/builtin-role-bindings.json` or `gitops/kubescape-exceptions.json`): `date` failed on the day it was given; under bats, check `ORRERY_TODAY`; otherwise run `date -d '<date> +30 days'` by hand.
- `gitops/builtin-role-bindings.json: could not count the bindings found`, `could not check the entries for duplicates` or `could not read the entries for the stale check`, or `<env>: could not compare the bindings with gitops/builtin-role-bindings.json`: `jq` failed on the file or on the found list. Check the file with `.tools/bin/jq . gitops/builtin-role-bindings.json`, then rerun `make gitops-scan`. If it still fails, `make tools` reinstalls the pinned jq.

## `make gitops-scan`: `<env> C-NNNN <control> (High): <kind> <namespace>/<name> has no exception`

**Symptom.** `✗` lines, one per environment, control and resource, and exit 1. The control is of high or critical severity (the `severity` field of `.tools/cache/kubescape/report-<env>.json`) and no exception covers the resource. `✗ <env>: the report could not be read for high and critical findings` is the same check failing to read the report.

**Cause.** A new manifest or chart version fails a control, or an exception names a resource that was renamed.

**Fix.** Fix the manifest or the Helm value. When the finding is accepted, add an entry to `gitops/kubescape-exceptions.json`, then run `make gitops-scan` again and check that the line is gone:

```json
{"name": "C-0057 longhorn-manager", "policyType": "postureExceptionPolicy", "actions": ["alertOnly"],
 "resources": [{"designatorType": "Attributes", "attributes": {"kind": "DaemonSet", "namespace": "longhorn-system", "name": "longhorn-manager"}}],
 "posturePolicies": [{"controlID": "C-0057"}],
 "reason": "storage needs the node disks", "reviewBy": "2027-06-16"}
```

Name the resource (kind, namespace, name; each is a regular expression, so `.*` widens it: do that only with a recorded decision) and one control; the `reviewBy` should be at most six months away (nothing enforces it). Kubescape matches each attribute as a full, case-sensitive regular expression (checked with the pinned kubescape: name `web` covered `web` only, not `web-extra` or `WEB`), so no anchors are needed. The script allows only literal letters, digits, `_`, `-` and `:` (so `system:node` is fine), a dot only written escaped (in the JSON, `"kube-root-ca\\.crt"`), exactly one control per entry, a namespace on every namespaced kind (an empty namespace means "any" to kubescape; cluster-scoped kinds such as `ClusterRole`, `Node`, `ClusterIssuer`, `ClusterPolicy`, `GatewayClass`, `CiliumClusterwideNetworkPolicy` and `VolumeSnapshotClass` need none: the `cluster_kinds` list in the script. The `✗ ... (kind X is namespaced): if X is cluster-scoped, add it to cluster_kinds in scripts/check/gitops-scan.sh` line says so when a kind is missing from it, and `✗ <env>: could not read the applied resource names (...), so the stale-exception check did not run` means `jq` failed on that environment's list, so no stale-exception `⚠` could be given: run `make gitops-scan` again, and look at `.tools/cache/kubescape/applied-<env>.txt`), and `.*` only in the C-0270 entry (DECISIONS 2026-12-16).

## `make gitops-scan`: `<env>: the report has no results ...` or `<env> C-NNNN <control>: failed with no severity ...`

**Symptom.** A `✗` line for an environment, or for one failed control, though no high finding is listed.

**Cause.** The gate fails closed. The report has no `results` (a kubescape version with another format, or a partial report), or a failed control has a severity that is not critical, high, medium or low, so the gate cannot tell whether it blocks.

**Fix.** Look at `.tools/cache/kubescape/report-<env>.json` (`jq '.results | length'`, `jq '.summaryDetails.controls["C-NNNN"].severity'`) and at `scan-<env>.log`. After a kubescape bump, adapt the gate to the new format in `scripts/check/gitops-scan.sh`; do not add an exception for this.

## `make gitops-scan`: `"<name>" must name exactly one posturePolicies[].controlID`, `needs a kind and a name`, `has a regular expression in resources[N].attributes.<key>` or `needs a namespace in resources[N].attributes`, `has a non-string value`, `has an unescaped "."` or `has resources[N].attributes keys other than kind, namespace and name`

**Symptom.** A `✗` line naming the exceptions entry, before any scan result.

**Cause.** The entry is wider than the file allows: two controls, no `kind` or `name`, a pattern such as `web.*`, a dot, or an attribute such as `labels`. Kubescape reads every attribute as a regular expression, so a pattern would cover more resources than the entry names.

**Fix.** One entry per control; name each resource by literal kind, namespace and name (letters, digits, `_`, `-`, `:`; a dot written `\\.` in the JSON so it stays a literal dot in kubescape's regular expression; every value a string). A namespaced kind needs its namespace. Only the C-0270 entry (no CPU limits, DECISIONS 2026-12-16) may use `.*`.

## `make gitops-scan`: `⚠ exception C-NNNN <kind> <namespace>/<name> ("<entry>") matches no resource in either environment`

**Symptom.** A `⚠` line, exit unchanged.

**Cause.** No report lists the entry as applied (`rules[].exception[].name`): the workload was renamed or removed, or the control now passes. The check is per entry, so an entry with several resources is flagged only when none of them matches.

**Fix.** Delete the entry, or correct the resource it names.

## `make gitops-scan`: `"<name>" is past its reviewBy <date>`, `has reviewBy <date>, which is not a date`, or `"<name>" is due for review by <date> (within 30 days)`

**Symptom.** A `✗` (past, or not a date) or a `⚠` (due within 30 days) line naming the exceptions entry.

**Cause.** The `reviewBy` of the entry has come near or gone by.

**Fix.** Look at the finding again. If it can be fixed now, fix it and delete the entry. If it still stands, move `reviewBy` at most six months on and say in the `reason` what was reviewed. The date comes from `date -u +%F`.

## `make gitops-scan`: `ORRERY_TODAY is a test seam and is refused outside the tests`

**Symptom.** Exit 2 before any scan.

**Cause.** `ORRERY_TODAY` is set in your shell.

**Fix.** `unset ORRERY_TODAY`. Only bats may set it.

## `make gitops-scan`: `<env>: the result has no NSA framework`, `... no MITRE framework` or `<env>: NSA evaluated no resource`

**Symptom.** A `✗` line after kubescape exited 0 with a JSON result.

**Cause.** The result lacks the framework (the pinned `nsa` or `mitre` file is not a framework, or kubescape skipped it), or the framework counted no passed or failed resource (the paths held no resource the controls apply to).

**Fix.** Check `.tools/cache/kubescape/scan-<env>.log` and `report-<env>.json` (`jq '.summaryDetails.frameworks[] | {name, ResourceCounters}'`). Run `make tools` to restore the artifacts. A render that shrank shows as the floor line instead.


## `make addons-scan` fails: `the renders gave N third-party images`, `talosctl gave N Talos images`, `the grype vulnerability DB could not be fetched`, `grype could not scan it` or `grype wrote no report`

**Symptom.** `make addons-scan` ends with a `✗` line of one of these kinds. A `⚠` line (findings) is not a failure.

**Cause.** `the renders gave N third-party images, at least 30 expected` or `talosctl gave N Talos images, at least 8 expected`: a source shrank (a render that lost charts, or a pattern that matched nothing); nothing is scanned. (A failing `talosctl image default` and an empty list have their own entries below.) `the grype vulnerability DB could not be fetched`: no network, or the DB listing (grype checks its own) was unreachable after three tries. `grype could not scan it`: the registry did not answer or refused the pull, the image was removed or renamed, or grype crashed; the last lines of its log are printed and the whole log is `.tools/cache/grype/scan-<image>.log`. `grype wrote no report with a matches list`: grype exited 0 but the JSON is missing, empty or has no `matches` array.

**Fix.** Network: run again. A removed image: the chart or `talos/` names a tag that is gone; bump it (`make addons-lock`). A crash: read the log, and `df -h .tools/cache/grype` (the layers are unpacked there; at least a few GB must be free). After a deliberate shrink, set `FLOOR_RENDERS` or `FLOOR_TALOS` in `scripts/check/addons-scan.sh` to a little under the count in the `✓` line.

## `make addons-scan`: `<env>: the chart render failed or is empty (see above)`

**Symptom.** One `✗` line for the environment, ending `nothing is scanned`; the run stops there, before the DB fetch and any scan.

**Cause.** `scripts/addons.sh render-apps` failed (a chart pull that got no answer; the lines above name the chart) or printed nothing.

**Fix.** Run `make gitops-lint`: it shows the same render error. When the network is back, run `make addons-scan` again.

## `make addons-scan`: `talosctl image default failed (run make tools); nothing is scanned`

**Symptom.** One `✗` line after the render lines; the run stops there, before the DB fetch and any scan. Not the same as `the image list is empty`, which means every image found was skipped.

**Cause.** `talosctl image default --k8s-version <image/kubernetes-version>` exited non-zero: `talosctl` is not the pinned one (an old binary on `PATH`, `make tools` not run since the pin changed), or `image/kubernetes-version` holds a version that this `talosctl` does not know. The command is offline.

**Fix.** `make tools`, then run `.tools/bin/talosctl image default --k8s-version "$(cat image/kubernetes-version)"` by hand: it prints the images, or says what it refuses.

## `make addons-scan`: `the image list is empty (0 images); nothing is scanned`

**Symptom.** One `✗` line; every source answered, but no image is left to scan.

**Cause.** Every reference found was skipped: the repositories under `images:` in `gitops/values/app.yaml` matched all of them (a registry or repository written as a prefix of every image), or the sources named no image at all.

**Fix.** Check `.tools/cache/grype/template-repos.txt` (the skipped repositories) and `src-*.txt` (what each source gave); correct `gitops/values/app.yaml`.

## `a kind cluster named openbao-trial exists already`, or `kind could not list its clusters`

**Symptom.** `make openbao-trial` stops at once: `✗ a kind cluster named openbao-trial exists already; nothing was touched` (or `openbao-trial-restore`), exit 2, or `kind could not list its clusters (is docker running?)`.

**Check.** `kind get clusters` and `docker ps`.

**Cause.** A run that was killed with `SIGKILL` left its cluster, another run is still going, or docker does not answer.

**Fix.** When no run is going, `kind delete cluster --name openbao-trial` (and `openbao-trial-restore`), then rerun. `the cluster openbao-trial was not deleted` at the end of a run asks for the same command.

## `openbao-trial.sh` prints `✗ <check>: <reason>`

**Symptom.** A check of the OpenBao trial fails; the reason names the step or the wrong answer. `✗ snapshot: the second cluster was not made` is kind failing on the second cluster. `<check>: not run, first-start failed` follows a failed `first-start`.

**Check.** The lines under the `✗` are the end of that check's output. Run the one check again, with `-v`: `scripts/openbao-trial.sh -v <check>`.

**Cause.** A step: an image or chart that could not be pulled, too little memory for two kind clusters, or a behaviour that differs from the trial's. A wrong answer (`allowed, want refused`): OpenBao or the chart behaves differently from the version tried.

**Fix.** For a pull or memory problem, fix it and rerun. A wrong answer is a finding: write it down before changing the check ([operate.md](operate.md#try-openbao-on-a-throwaway-cluster)).

## OpenBao: its Pods stay in `ContainerCreating`, or `gitops-up` says it has no unseal key

*Check:* `kubectl -n openbao get events | grep -i secret`. *Cause:* the Secret `openbao-unseal` (or `openbao-tls`) is missing.
*Fix:* `make openbao-key-restore`, or for a first install `make openbao-keygen`, then `make gitops-up`
([openbao.md](openbao.md#set-up)).

## OpenBao: `make openbao-keygen` refuses, or `the encrypted copy does not decrypt to the key`

`... exists: no new key is made`: a key was kept before; use `make openbao-key-restore`. `the Secret openbao/openbao-unseal exists
and ... does not`: the cluster has a key that is not kept here; find your copy of it, never delete the Secret of a store with data.
`does not decrypt`: `~/.config/orrery/backup-age.key` is not a usable age key.

## OpenBao: one replica has another `Cluster ID`

*Check:* `bao status` in each Pod. *Cause:* a replica with an empty volume set up a store of its own (its join took too long, and it
read the `initialize` block). *Fix:* only `openbao-0` can get that block now, and only when both peers answer that they hold no store. Delete the odd replica's PVC and Pod
([openbao.md](openbao.md#unseal-problems)), if the other two hold the data.

## OpenBao: a replica stays sealed after `bao operator seal`, or an OpenBao alert fires

The static seal unseals at start only: delete the Pod. Every alert has its own part in [openbao.md](openbao.md#alerts).

## OpenBao: the Prometheus target `openbao` is down after the listener came

*Cause:* the StatefulSet is `OnDelete`: a Pod older than the change has no listener on 8202, while the Application shows Healthy.
*Fix:* delete the Pods one at a time ([Change the configuration](openbao.md#change-the-configuration)).

## OpenBao: no leader, `modifications to audit devices are not allowed`

*Symptom:* after a change of the `audit` block, all replicas are unsealed and standby; the logs say
`core: read-only post-unseal setup failed: ... modifications to audit devices are not allowed: audit device stdout/ ...`.
*Cause:* the store keeps the audit device it was made with, and a replica that becomes active compares the configuration with it.
*Fix:* put the `audit "file" "stdout"` block back as it was in `gitops/values/openbao.yaml` and restart the Pods
([openbao.md](openbao.md#change-the-configuration)).

## OpenBao: clients still get the old certificate

*Check:* `kubectl -n openbao logs openbao-0 -c reload-certificate`. *Fix:* if it did not reload, delete the Pods one at a time,
checking the voters between two ([openbao.md](openbao.md#check-the-voters)).

## OpenBao: `openbao-0` stays in `Init`, `waiting for openbao-1 to answer`

*Check:* `kubectl -n openbao get pods`, and the log of the init container `first-start`. *Cause:* its volume is empty and a peer
does not answer, so it cannot know whether a store exists. *Fix:* bring that replica back
([openbao.md](openbao.md#unseal-problems)).

## OpenBao: the Job `openbao-config` fails

*Check:* `kubectl -n openbao logs job/openbao-config`. The last line says what failed.

| Message | Cause and fix |
|---|---|
| `the login as bao-config failed` (the CronJob: `bao-config-check`) | the store was made before the role existed: add it ([openbao.md](openbao.md#a-store-made-before-the-config-job)). Or no leader yet: sync the Application again |
| `... index says N names and lists another number`, `cannot read /files/...` | the ConfigMap `openbao-config-files` is not what `scripts/openbao-render.sh` wrote: render, commit, sync |
| `writing the role app-... failed` with `permission denied` | the policy `bao-config` is narrower than the files: compare it with `gitops/openbao/initialize.yaml` |
| `the role app-... reads back differently` | this OpenBao has a field, or a default, that `expect_role` in `scripts/openbao-render.sh` does not have: compare `bao read -format=json auth/kubernetes/role/app-...` with the `.expect` file, change the function, render, commit |
| `writing ... failed` otherwise | run it again (sync the Application): the job writes only what still differs |

Nothing was changed when the message says so. After `... failed; run it again`, a role can be missing until the next run: its app
keeps its Kubernetes Secret and gets no new value meanwhile.

## OpenBao: the CronJob `openbao-config-check` fails

Its log has one line per difference (`differs`, `missing`, `has no file`):
[openbao.md](openbao.md#the-weekly-comparison).

## OpenBao: the CronJob `openbao-pki-check` fails

*Check:* `kubectl -n openbao logs job/<the failed one>`. A `warning` or `critical` line under `ca_validity_period`: an intermediate or
the root ends soon ([renewal](openbao.md#status-and-renewal); an old intermediate after a renewal counts too). Another error: is a
replica active?

## `openbao-ca.sh` stops

`there is no intermediate in use: make openbao-ca-install` (from `make openbao-ca-status`): the root exists and OpenBao has no
intermediate yet. Run the install, then the status again.

`the ClusterIssuer orrery-ca is not Ready` (from `reissue`): nothing was changed; [see above](#a-certificate-is-not-ready).
`no new certificate after 120s` (also when OpenBao is down but the issuer still shows `True`), or `the certificate could not be made`: the Gateway keeps the old one. Read
`kubectl -n gateway-system describe certificaterequest`, repair the cause, and run it again. `signed by ..., not by ...`: the
certificate came from another CA than the issuer names; run it again, then look at who changed the issuer.

`there is no root CA on this computer` (from `make gitops-up`): the Gateway's certificate comes from OpenBao under that root. Bring
your copies back, or on a new lab make one with `make openbao-ca-keygen`. Nothing was applied.

`... is missing: make openbao-ca-keygen`: put your copy of the certificate back, or create a root. `put back your copy of ...; if
there never was one, a create was cut off`: exactly one of the two root files is there; do what it says (`gitops-up` with the key
alone stops before it applies anything). `a new intermediate is needed and the root key is not here`: put the key and
`backup-age.key` back and run the command it names. `is not the key of`: the two files are from different roots. `OpenBao's request is not the
one asked for`: nothing was signed; look at the audit log for who changed the engine. `cannot decrypt`: `backup-age.key` is not the
key the root was made with. A run that stopped half way: run `make openbao-ca-install` again.

## `the generated files are not up to date: run scripts/openbao-render.sh`

`gitops/openbao/projects.yaml` or `scripts/openbao-apply.sh` changed and `gitops/openbao/generated/` did not. Run the script and commit
both. `... give the same name`: two entries lead to one policy name (service `a-b` with environment `c`, and service `a` with `b-c`);
rename one.

## `openbao.sh`: `no port-forward to openbao/openbao-active`, or `cannot read the ConfigMap openbao/openbao-ca`

*Check:* `kubectl -n openbao get pods` and `kubectl -n openbao get endpoints openbao-active`. *Cause:* no replica is active (sealed, or
no leader), or `make gitops-up` has not published the CA. *Fix:* [openbao.md](openbao.md#unseal-problems); then `make gitops-up`.

## `openbao.sh`: `auth/kubernetes/login: OpenBao answered 403`

*Cause:* the Kubernetes login is broken: the auth method or the role `bao-admin` changed, or the token review fails. *Fix:*
[break glass](openbao.md#break-glass).

## OpenBao: a root token may be left

`openbao.sh` says `the token is NOT revoked` when OpenBao did not refuse the token after the revocation, tried twice (the second time
through a new port-forward), and `a root token may exist that nobody holds` when the answer to the recovery key was lost. An
administrator's token ends by itself within an hour. **A root token does not end.** The same applies after a run that was killed
(`kill -9`, a power cut) during `recover`, which revokes nothing.

Log in (`make openbao-login`; when the login is broken, `make openbao-recover`), then in that shell:

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
podbao() { { printf '%s\n' "$BAO_TOKEN"; cat; } | kubectl -n openbao exec -i openbao-0 -c openbao -- sh -c 'read -r BAO_TOKEN; export BAO_TOKEN; exec bao "$@"' sh "$@"; }
mine=$(podbao token lookup -format=json </dev/null | jq -r .data.accessor)
for a in $(podbao list -format=json auth/token/accessors </dev/null | jq -r '.[]'); do
  podbao token lookup -format=json -accessor "$a" </dev/null | jq -r --arg mine "$mine" 'select((.data.policies | index("root")) and .data.accessor != $mine) | "\(.data.accessor) made \(.data.creation_time)"'
done
```

*Expected:* no line. Each line is a root token that is not yours: revoke it, and run the search again.

```
podbao token revoke -accessor ACCESSOR </dev/null
```

`exit` then revokes your own.

## `openbao.sh`: `the value is not text`, or `too long to type`

*Cause:* a NUL byte or bytes that are not UTF-8; or a line near the terminal's limit. *Fix:* encode binary data with `base64`; give a
long value by standard input ([openbao.md](openbao.md#write-a-secret)).

## `openbao.sh`: `changed in between`

Somebody, or another run, wrote the path after the question. Nothing was written. Look at the version (`scripts/openbao.sh list PATH`)
and run it again.

## `openbao.sh`: `generate-root is closed`, or the recovery key is refused

`closed`: the listener refuses generate-root without a login, as it should; open it first ([break glass](openbao.md#break-glass),
step 1). `refused the kept recovery key`: the file belongs to another store, one made before a rebuild.

## `make openbao-recovery-keygen` refuses

`exists: no second recovery key is made`: it was made before; nothing to do. `has a recovery key and ... is missing`: put your copy of
the file back; a new key needs the old one. `holds a key this OpenBao does not use`: the file is from an earlier store or a stopped
run; move it away and run it again.

## `make gitops-up` is green, but the new thing is not there

**Symptom.** `Argo CD is up and every Application is Synced and Healthy`, but, for example, `kubectl -n openbao get cronjobs` has no
`openbao-snapshot`, and the output has no line about its Secret. **Cause.** The pull request is not merged, or this folder is behind:
Argo CD follows `main` on GitHub, and the script is the one in this folder. Both agree with each other, only without the change.

```
git switch main
git pull
git log -1 --oneline
```

**Fix.** The last line must name the change (`(#146)` for the snapshots). If it does not, merge the pull request, pull again and rerun
`make gitops-up`; running it before did no harm.

## OpenBao: the Job `openbao-snapshot` fails

**Symptom.** `OpenBaoSnapshotMissing` or `KubeJobFailed`; `kubectl -n openbao logs job/<name> -c take` (or `-c upload`) ends with a
line that starts `openbao-snapshot:`.

| Line | Cause and fix |
|---|---|
| `without the Secret openbao-snapshot-s3 ...` | no upload file when `gitops-up` ran: make `~/.config/orrery/openbao-snapshot-s3.env`, run `make gitops-up` |
| `the login as bao-snapshot failed` | OpenBao sealed or without a leader (the job retries for about 10 minutes); or the role is missing: sync `openbao`, and on a store made before the snapshots [update bao-config](openbao.md#a-store-made-before-the-config-job) |
| `OpenBao gave no whole snapshot`, `the snapshot is cut off or unreadable` | the leader changed or went away during the copy; nothing was uploaded. The next try takes a new one |
| `could not download age`, `does not have the pinned SHA-256` | the Pod cannot reach github.com, or the pin and the release differ: check the NetworkPolicy `openbao-snapshot`; never change the SHA-256 without checking the release |
| `the upload of ... was refused: HTTP 403 AccessDenied` | the key is valid but may not write to this bucket; on the first setup it was the read-only key. [Test both keys](openbao.md#test-the-two-keys), correct the file, run `make gitops-up` |
| `... HTTP 403 SignatureDoesNotMatch` (also from `make openbao-restore-fetch`) | the key ID and the secret are not of the same token: the same test and fix |
| `... HTTP 000` | the endpoint does not answer: DNS, the NetworkPolicy, or a wrong `S3_ENDPOINT` |
| `... exists already: an object is never overwritten` | two runs in the same second: nothing to do |
| `has the size ... in the store` | the upload was cut: the next run uploads a new object |
| `No space left on device` | the snapshot outgrew the memory volume: raise `sizeLimit` of `work` and the memory limits in `gitops/openbao/snapshot.yaml` |

## `make gitops-up`: `names the same bucket at the same endpoint as ...`, or `has no value for ...`

**Symptom.** `up` stops before anything is applied. **Cause.** `openbao-snapshot-s3.env` names the database backups' bucket, or one of
the two bucket files is empty or half filled. **Fix.** Give OpenBao [a bucket of its own](openbao.md#set-up-the-bucket), with all four
lines; then `make gitops-up` again. `scripts/redact.sh` stops on a half-filled file too.

## OpenBao: `make openbao-rehearsal` or `make openbao-canary` stops

**Symptom.** A line of `openbao-rehearsal.sh`. Unless it says `kept the cluster` or `was not deleted`, the throwaway cluster is gone again; the lab is not touched by a rehearsal.

| Message | Cause and fix |
|---|---|
| `... is missing (...)`, `... has mode ...` | one of the four files; put your copy back with `chmod 600`, or for the hash run `make openbao-canary` and take [a snapshot](openbao.md#snapshot-now) |
| `a kind cluster named openbao-rehearsal exists already` | a run with `--keep`, or one that was killed: `kind delete cluster --name openbao-rehearsal` |
| `another rehearsal is running` | a rehearsal of any environment uses the same cluster name: let it finish |
| `the rehearsal needs 3 GiB of available memory` | stop something (`free -g`); nothing was made |
| `the snapshot cannot be fetched` | the lines above are those of `make openbao-restore-fetch`; with copies of several clusters add `BUILD_ID=` |
| `the three replicas were not up after 5 minutes` | an image or the chart could not be pulled, or the kept unseal key is not the store's: run `scripts/openbao-rehearsal.sh run --keep` and look at the Pods |
| `cannot read platform/rehearsal/canary from the restored store` | the snapshot holds no canary: take one after `make openbao-canary`, then run again |
| `has another SHA-256 than the kept one` | the snapshot is older than the last `make openbao-canary`: take a new one and run again. If it is newer, treat it as a failed restore |
| `the canary was not written` | the lines above are those of `scripts/openbao.sh put`; run `make openbao-canary` again |
| `the cluster openbao-rehearsal was not deleted` | it holds the unseal key and the restored values: run `kind delete cluster --name openbao-rehearsal` |

## OpenBao: a replica does not join after a restore (`tls: unrecognized name`)

**Symptom.** After a restore one replica stays `HA Mode standby` with `HA Cluster n/a`, its Pod Ready; the leader's log says
`failed to heartbeat to ... error="remote error: tls: unrecognized name"`.

**Cause.** The replica that took the snapshot keeps the new store's Raft keys in memory and the restored, old ones on disk. It was
restarted alone before all three had restarted together (the restore script does that; this happens when it stopped before).

**Fix.** Restart all three together (the store is away for about half a minute):
`kubectl -n openbao delete pod -l app.kubernetes.io/name=openbao,component=server`.
*Check:* [the voters](openbao.md#check-the-voters).

## `openbao-restore.sh` stops

| Message | Cause and fix |
|---|---|
| `copies of N clusters: name one with --build-id` | pick the lost cluster's id; a new cluster's copies hold its empty store |
| `no snapshot under <bucket>/openbao/` | the wrong bucket or id; the job never ran |
| `the listing failed`, `the download failed` | the restore file's endpoint, bucket or key |
| `age could not decrypt` | another `backup-age.key` than the one the copy was encrypted to |
| `a restore replaces all of the store` | meant: run again with the `--replace` it prints ([restore over](openbao.md#restore-over-an-existing-store)) |
| `--replace ... does not name the cluster of this kubeconfig` | give the argument it prints: `<cluster name>/<build id>`; or the kubeconfig is another cluster's |
| `is not as expected, so it is not taken for empty` | an engine `apps/` or `platform/` is missing or not version 2: see why, then `--replace` |
| `cannot list ...`, `cannot read the list of ...`, `cannot read the store's mounts` | an unreadable answer is not an empty store: check [the voters](openbao.md#check-the-voters) and run it again |
| `still knows the token of before the restore` | the restore is not proven; nothing was restarted. Log in and compare a value. If the old data is there, run the restore again; if the snapshot's, restart all three together |
| `cannot look at a token`, `cannot read the list of tokens` | the data is restored and restarted; log in and check for a root token ([a root token may be left](#openbao-a-root-token-may-be-left)) |
| `is in the future by its name` | a wrong clock, or a copy someone else wrote: pick another with `SNAPSHOT_NAME`, and look at the bucket |
| `differ by ... hours`, `the newest copy is ... hours old` | warnings: check the CronJob `openbao-snapshot` and the bucket before you restore that copy |
| `openbao.sh ended with exit ... right after the restore` | the data is restored and checked; the old token could not be proven revoked, and it no longer exists. Look at the message above it |
| `this store has another unseal key` | [a different unseal key](openbao.md#a-different-unseal-key) |
| `no answer from OpenBao: the store may or may not be replaced` | log in and look at the values before anything else; then run the restore again |
| `a replica is sealed or does not answer`, `a replica is behind after the restore, or does not say` | [Unseal problems](openbao.md#unseal-problems). Do not restart one replica alone; restart all three together |
| `the data is restored, but the checks after it failed` | log in and check [the voters](openbao.md#check-the-voters) and the tokens; the data is there |

## OpenBao: an ExternalSecret is not ready

**Symptom.** `kubectl get externalsecrets -A` shows `SecretSyncedError`, or the alert `ExternalSecretNotReady` fires.

**Look.** `kubectl -n NAMESPACE describe externalsecret NAME` and `describe secretstore NAME`.

- `Code: 403` at the login: the namespace has no role, or the store names another one (`gitops/openbao/projects.yaml`).
- `Code: 403` at the read: the path is not the role's own (`platform/<name>/`, or `apps/<service>/<env>/`).
- `serviceaccounts "external-secrets" is forbidden`: the Role `external-secrets-token` or its binding is missing in the namespace.
- `Secret does not exist`: nobody wrote the value ([Write a secret](openbao.md#write-a-secret)).
- a timeout: OpenBao is sealed or away, or a NetworkPolicy blocks 8200.

The Secret written before stays with its old value until the next good sync.

## Argo CD shows `RepeatedResourceWarning` on `monitoring` or `velero`

**Symptom.** The Application `monitoring` or `velero` carries conditions like `Resource /ServiceAccount/velero/external-secrets appeared 2 times among application resources.` and the same for the SecretStore `openbao`.

**Check.**

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
APP=monitoring   # or velero
kubectl -n argocd get application "${APP}" \
  -o jsonpath='{.status.sync.status}{"\n"}{range .status.conditions[*]}{.type}{": "}{.message}{"\n"}{end}'
```

*Expected:* `Synced` and the two warnings, no error condition.

**Cause.** Between the two pull requests of the switch to the chart `secret-store`, two sources hold the same object. Argo CD applies the last source's.

**Fix.** Nothing while the switch is in progress; the second pull request ends it ([openbao.md](openbao.md#two-stores-come-from-a-chart)). The warning for any other object, or after that, means two sources define it: remove one.

## `secret-store: ...` in `make gitops-lint`

**Symptom.** `gitops-lint.sh` fails a line starting `secret-store:` (a store's role or path, OpenBao's CA, or a ServiceAccount's token).

**Check.**

```
cat gitops/values/monitoring-secret-store.yaml gitops/values/velero-secret-store.yaml
scripts/addons.sh render-apps | grep -B3 -A30 '^kind: SecretStore'
```

**Cause.** A values file or a new chart version changes what namespace `monitoring` or `velero` gets.

**Fix.** Put the value back in the namespace's `*-secret-store.yaml`; after a chart update read the chart's `values.yaml` for renamed keys.

## No alert message comes on Telegram

**Symptom.** An alert shows in Alertmanager, or you [tested](alerts.md#test-it), and the bot writes nothing.

**Check.**

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
kubectl -n monitoring get externalsecret alertmanager-telegram
kubectl -n monitoring exec alertmanager-monitoring-kube-prometheus-alertmanager-0 -c alertmanager -- ls /etc/alertmanager/telegram
kubectl -n monitoring logs alertmanager-monitoring-kube-prometheus-alertmanager-0 -c alertmanager --tail=200 | grep telegram
```

*Expected:* `SecretSynced` and `True`; the files `bot-token` and `chat-id`; no log line. The log never holds the token.

**Cause and fix**, by what you see:

- No line and no message: the alert is not due. A warning waits 30 minutes, then at most one message a day; `info` is never sent
  ([the table](alerts.md#alerts-on-telegram)).
- The ExternalSecret not `True`, or `could not read /etc/alertmanager/telegram/bot-token`: the values are not in OpenBao.
  [Turn it on](alerts.md#turn-it-on).
- `Unauthorized` or `Not Found`: the token is wrong or revoked ([change the token](alerts.md#change-the-token)).
- `chat not found` or `bot was blocked by the user`: the number is wrong, or you did not press **Start** in the bot's chat
  ([make the bot](alerts.md#make-the-bot-owner-once), steps 2 and 4).
- `i/o timeout`, `context deadline exceeded` or a DNS error: the lab has no way to `api.telegram.org`. Check the laptop's
  network, then `kubectl -n monitoring get cnp alertmanager-egress`, and in `make ui-open UI=hubble` the dropped flows of
  `monitoring`.

- `template: no such template "orrery.runbooks"`, once, right after the first merge of the alerts: harmless. The message's text and the address of
  the runbooks come from two Applications, and the first was synced half a minute before the second (2026-12-30). Later messages
  go out. When it keeps coming, the root Application is not synced: `make status`.

**After the first `make gitops-up` with the bot's values** the bot writes `AlertmanagerClusterFailedToSendAlerts`: the messages that failed while
the token was missing. It ends by itself.

## The memory requests do not fit with one node down

**Symptom.** The alert `MemoryDoesNotFitWithOneNodeDown` fires. While the three nodes run, nothing is wrong. When one fails, some Pods stay
`Pending` until it is back.

**Check.** Read-only:

```
cd ~/Documents/projects/k8s/repo/orrery
make capacity-check
```

*Expected:* three `✓ all requests fit with orrery-cpN down` lines, each with the sum of the requests and the room. With the alert, one or more say `✗`.
The alert reads the same numbers from Prometheus, without the requests of init containers.

**Fix.** Lower the requests that the check's warnings call far above the use, or give the nodes more memory
([the rule](operate.md#capacity-do-the-requests-fit-with-one-node-down)). A new application may be what no longer fits.

**`KubeMemoryOvercommit`,** the chart's own alert, is off. It also counts the lost node's own DaemonSet and static Pods, which go with their
node: on 2026-12-30 it fired (21,913 MiB of requests, room for 19,112) while 18,855 MiB at most had to fit.

## Every ready CoreDNS Pod is on one node

**Symptom.** The alert `CoreDNSReplicasColocated` fires: that node going down takes cluster DNS with it. CoreDNS has three
replicas with a hard spread over the nodes, but the spread counts only when a Pod is scheduled: after a node loss they can sit
together, and nothing moves them back.

**Fix.**

```
export KUBECONFIG=$HOME/.local/state/orrery/local/kubeconfig
kubectl -n kube-system rollout restart deployment/coredns
kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide
```

*Expected:* one CoreDNS Pod on each node that is up.

## `deletion-guard: this object is protected`

**Symptom.** A delete, a prune of Argo CD or a label change is refused with `denied request: deletion-guard: this object is
protected; to delete it, an approver approves it first`, or one of the other messages that start with `deletion-guard:`. A
namespace or an Application can stay in `Terminating` for the same reason.

**Check.** Read-only:

```
K=$HOME/.local/state/orrery/local/kubeconfig
kubectl --kubeconfig $K get namespaces,applications,appprojects,persistentvolumeclaims -A -l lodestar-platform.github.io/protected
```

**Cause.** The object carries the label of the [deletion guard](deletion-guard.md), or it is Kyverno's admission controller.

**`make gitops-up` stops with `to remove or change the label` on a CRD.** The checkout, or `REVISION=`, does not have the
guard's commit. Nothing is deleted and the guard stays; Argo CD's other objects may already be those of the old checkout, and
what comes after in `up` was not run. Merge `main` into the branch and run `make gitops-up` again from that current checkout:
it repairs it.

**Fix.** If the deletion is meant, [approve it](deletion-guard.md#delete-a-protected-object) (`make approve-delete`). If the
approval is refused with `only an approver may set`, your user name is not in `gitops/values/deletion-guard.yaml`
(`kubectl --kubeconfig $K auth whoami`). If nothing else helps, [remove the guard](deletion-guard.md#emergency-removal).
