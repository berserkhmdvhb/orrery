# Setup (once per workstation)

The whole path in order, with these steps in their place: [end-to-end.md](end-to-end.md).

## 1. libvirt and the libvirt group

```
cd ~/Documents/projects/k8s/repo/orrery
id -nG
scripts/virt.sh list --all
```

*Expected:* `libvirt` appears in the group list, and `virt.sh list --all` prints a table (it may be empty
apart from other VMs). If you were added to the group in this login session, the scripts still work: they use
`sg libvirt -c` on their own. Log in again to make it permanent.

## 2. A console viewer (optional)

(owner, once)

```
sudo apt install virt-viewer
```

*Expected:* `virt-viewer --version` prints a version. You need it to see a node's screen.

## 3. The state passphrase

(owner, once)

```
mkdir -p -m 700 ~/.config/orrery
(umask 077; openssl rand -base64 32 > ~/.config/orrery/state-passphrase)
stat -c '%a %n' ~/.config/orrery ~/.config/orrery/state-passphrase
```

*Expected:* `700 .../orrery` and `600 .../state-passphrase`.

Back the file up somewhere safe, outside this machine. It encrypts the OpenTofu state and plans. If you lose
it, the state cannot be read and you must delete the VMs by hand. Never print the file or copy it into the
repository.

## 4. The tools and the checks

```
cd ~/Documents/projects/k8s/repo/orrery
make tools
make check
echo $?
```

*Expected:* `make tools` installs the pinned tools into `.tools/bin` and verifies each sha256. `make check`
ends with exit code 0 and gitleaks reports no leaks. The links in `.tools/bin` are relative (`../opt/<tool>-<version>/...`), so they hold
if the repository or a worktree is moved or removed; running `make tools` again replaces any old absolute link.

Kubernetes is pinned to v1.36.7 (`image/kubernetes-version` and the `kubectl` pin, which must agree;
`scripts/check/versions.sh` also checks the range Talos v1.14 supports, 1.33 to 1.37). It is 1.36, not
1.37, because Cilium 1.20, the newest stable Cilium, is tested on Kubernetes 1.33 to 1.36 only. Moving to 1.37
waits for a stable Cilium that lists it, and is done in exercise 3, the Kubernetes minor upgrade.

**System prerequisite: openssl.** `make certs` and the certificate scripts call the system `openssl` (it is not pinned, like bash and curl): `openssl version` must print a version. `kubectl-cnpg`, which `make certs-restart` uses for the database, is not a system package: it comes from the pinned tools (`make tools`).

Step 4 adds four tools to the pins: `helm`, `yq`, `cilium` (the Cilium CLI) and `kubeconform`. Check them:

```
.tools/bin/helm version --short
.tools/bin/yq --version
.tools/bin/cilium version --client
.tools/bin/kubeconform -v
```

*Expected:* each prints the version in `tools/pins.tsv`.

Step 5 adds three more: `cosign` (verifies the signatures of the app template's chart and images), `kyverno` (the Kyverno
CLI) and `kubectl-cnpg` (the CloudNativePG plugin). Check them:

```
.tools/bin/cosign version
.tools/bin/kyverno version
.tools/bin/kubectl-cnpg version
```

*Expected:* each prints the version in `tools/pins.tsv`.

Chart archives are pinned by sha256 in `addons/charts.lock`, one line each:
`<repo-url> <chart> <version> <sha256>`. After you add or bump a chart reference (`addons/cilium/Chart.yaml`,
`gitops/apps/templates/*.yaml`), pull it and record it, then check:

```
make addons-lock
make addons-verify
```

*Expected:* `addons-lock` prints `locked <chart> <version>` for each new chart and never changes an existing
line. `addons-verify` prints `all chart references match the lock` (or `no chart references` while there are
none). A mismatch exits 1 naming the chart: the chart was re-published, or the line is wrong. Do not edit the
lock to make it pass; find out why the archive changed. Both need network access.

## 5. The Argo CD deploy key

Argo CD reads this private repository with a read-only deploy key. The key pair lives in `~/.config/orrery/`
(never in the repository, never printed):

```
cd ~/Documents/projects/k8s/repo/orrery
make gitops-keygen
stat -c '%a %n' ~/.config/orrery/argocd-deploy-key
```

*Expected:* `wrote ~/.config/orrery/argocd-deploy-key (mode 600) and ….pub` and `600 …/argocd-deploy-key`. It refuses
to overwrite an existing key. Then add the public key to the repository.

(owner, once) Run this from the clone, so `gh` finds the repository itself. Deploy keys are read-only unless you
ask for `--allow-write`, which you must not:

```
gh repo deploy-key add ~/.config/orrery/argocd-deploy-key.pub --title orrery-argocd
gh repo deploy-key list
```

*Expected:* the list has `orrery-argocd`, and no write access. Back the private key up with the passphrase; if
it is lost, run `gh repo deploy-key delete`, remove both files and make a new one.

## 6. Memory and the pre-flight

The pre-flight needs 4 GiB of headroom plus the memory of the nodes about to start (11 GiB for each of the three control planes, from
`nodes.json`), rounded up: 37 GiB for all three, 15 GiB for one. It reads `MemAvailable`. With no names it counts the nodes of the nodes file that
are not already running (`make up NODES=<file>` adding a fourth node to a running cluster needs only 4 + 11 GiB). Run it alone at any
time (no names means every node not yet running; or name nodes):

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/preflight.sh
scripts/preflight.sh orrery-cp2
echo $?
```

*Expected:* no output and exit 0. On failure it prints one `preflight:` line per problem (low memory,
`10.231.0.0/16` already routed by something other than `orrery-br0`, or no libvirt access) and exits 1.

`ORRERY_MIN_FREE_GIB`, when set, replaces the computed floor. On a smaller machine, lower it knowingly:

```
ORRERY_MIN_FREE_GIB=16 scripts/preflight.sh
```
