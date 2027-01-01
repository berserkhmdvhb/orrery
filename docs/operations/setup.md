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

`make check` needs Docker for `make docs-style-check`; the first run pulls its pinned image (network).

*Expected:* `make tools` installs the pinned tools into `.tools/bin` and verifies each sha256. `make check`
ends with exit code 0 and gitleaks reports no leaks. The links in `.tools/bin` are relative (`../opt/<tool>-<version>/...`), so they hold
if the repository or a worktree is moved or removed; running `make tools` again replaces any old absolute link. `make tools` also installs `rush` (the runner `bats --jobs` uses to run the test files in parallel): `make tools` has already checked the archive's sha256 against `tools/pins.tsv`; the version shows offline with `.tools/bin/rush -h | grep -m1 '^Version:'` (`Version: 0.11.1`). Do not run `rush --version` (`-V`): it checks GitHub for a newer release. A normal run (`rush -j 2 ...`) makes no network connection. `make tools` also installs `ruff` and `mypy` (`.tools/bin/ruff --version`: `ruff 0.17.6`; `.tools/bin/mypy --version`: `mypy 2.4.1`); `make check` runs them over the Python files in `scripts/` and `tests/`, and `make scripts-fmt` fixes the lint and format findings ruff can fix. It installs `checkov` too (`.tools/bin/checkov --version`: `3.4.5`, infra's version); `make tofu-check` runs it after `tofu fmt`, `validate` and `test`, over the OpenTofu files, with no network (`--skip-download`). *Expected:* `✓ checkov 3.4.5: 4 passed, 0 failed, 0 skipped, 0 parsing errors` and `✓ 11 checks passed`. A finding is fixed or skipped inline with a reason (`# checkov:skip=CKV_X: why`); never change a resource's attributes only to quiet it, because `ovh/` is live.

*Version updates:* Dependabot (`.github/dependabot.yml`) opens one grouped pull request a week for the workflow
actions and one for the providers of `machines`, `ovh` and `talos`, each release at least 7 days old. A provider
bump changes what a plan does: `make tofu-check` passes in CI, and the root is planned on the lab before the
merge. The tools (`tools/pins.tsv`), the chart archives (`addons/charts.lock`) and the images (`image.sh`) are
updated by hand.

Kubernetes is pinned to v1.36.7 (`image/kubernetes-version` and the `kubectl` pin, which must agree;
`scripts/check/versions.sh` also checks the range Talos v1.14 supports, 1.33 to 1.37). It is 1.36, not
1.37, because Cilium 1.20, the newest stable Cilium, is tested on Kubernetes 1.33 to 1.36 only. Moving to 1.37
waits for a stable Cilium that lists it, and is done in exercise 3, the Kubernetes minor upgrade.

**System prerequisite: openssl.** `make certs-check` and the certificate scripts call the system `openssl` (it is not pinned, like bash and curl): `openssl version` must print a version. `kubectl-cnpg`, which `make certs-restart` uses for the database, is not a system package: it comes from the pinned tools (`make tools`).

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

Argo CD reads this repository with a read-only deploy key (it works the same while the repository is private or public). The key pair lives in `~/.config/orrery/`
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
are not already running (`make up NODES_FILE=<file>` adding a fourth node to a running cluster needs only 4 + 11 GiB). Run it alone at any
time (no names means every node not yet running; or name nodes):

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/preflight.sh
scripts/preflight.sh orrery-cp2
echo $?
```

*Expected:* three `✓` lines (memory, the route, libvirt), `✓ 3 checks passed` and exit 0. On failure it prints a `✗` line for each
problem (low memory, `10.231.0.0/16` already routed by something other than `orrery-br0`, or no libvirt access) and exits 1.

`ORRERY_MIN_FREE_GIB`, when set, replaces the computed floor. On a smaller machine, lower it knowingly:

```
ORRERY_MIN_FREE_GIB=16 scripts/preflight.sh
```

## 7. OVHcloud: the account, the project and the two files (owner, once; step 7)

Only for `ORRERY_ENV=ovh`. It takes 20-30 minutes and creates nothing that costs money by itself. Keep the password and both files to yourself: never paste them into a chat, an issue or a commit. The first command that uses them is the preflight (`ORRERY_ENV=ovh make machines-up` runs it, [build.md](build.md#8b-ovhcloud-the-machines-and-the-cluster-step-7)); it creates nothing.

1. **Account.** At ovhcloud.com (your country's site): **Log in**, **Create an account** with email, password, name, address and phone. Then turn on two-factor authentication (account menu, **Security**): this account can create paid resources.
2. **Project.** **Public Cloud**, **Create a project**, name it `orrery`, accept the terms, add a payment method when asked. The project is used only by orrery: `make ovh-check` counts everything the project owns.
3. **vRack.** New projects normally come with one. Check: project, **Network**, **Private Network**. If it asks for a vRack: **Bare Metal Cloud**, **Network**, **vRack**, **Order a vRack** (free), accept the terms, **Order my vRack**. Once active, open it (`pn-...`), **Attached services**, **Attach a service**, **Attach** on the `orrery` project's row, **Attach**.
4. **Quota.** Check the project's quota for the region UK1 (London). It needs at least 3 instances, 12 vCPUs and 48 GB of memory, 60 GB of volumes, 1 load balancer and 1 floating IP. The network quota needs room for 1 more security group and 4 more rules (the preflight reads it). If it has none and a quota request is still open, build with `ORRERY_OVH_SECURITY_GROUP_ENABLED=0` ([build.md](build.md#8b-ovhcloud-the-machines-and-the-cluster-step-7)). The load balancer quota (Octavia) needs 6 listeners, 6 pools, 6 health monitors and 12 members; the preflight warns when it cannot read it. If it is lower, request an increase there. (Why UK1: a new account's quota elsewhere, DE1 for example, is 6 vCPUs and 25 GB, and raising it needs at least EUR 100 of prepaid, non-refundable credit; UK1 allows 34 vCPUs and 92 GB from the start. Another region works the same way: the region in the RC file decides it.) The preflight checks instances, cores and RAM again before creating anything.
5. **OpenStack user.** Project, **Project Management**, **Users**, **Create a user**, description `orrery`.
   - Roles: click **Show role matrix** first. Pick the operator roles that cover compute, network, network security, image and volume, plus whatever covers load balancers. Not Administrator.
   - The password appears only once: **Copy**, and keep it ready for the next step.
   - On the user's row: **...**, **Download the OpenStack RC file**, region **UK1**, **Download** (for example `~/Downloads/openrc.sh`).
6. **The credentials file `~/.config/orrery/ovh-openstack.env`.** This reads the RC file's values without running it, asks for the password without showing it, and writes mode 600. Change `f=` if the download has another name.

   ```
   f=~/Downloads/openrc.sh
   (
     umask 077
     {
       grep -E '^export OS_(AUTH_URL|IDENTITY_API_VERSION|USER_DOMAIN_NAME|PROJECT_DOMAIN_NAME|USERNAME|REGION_NAME|TENANT_ID|PROJECT_ID)=' "${f}" \
         | sed -E 's/^export //; s/\$\{[A-Z_]+:-"?([^"}]*)"?\}/\1/; s/"//g; s/^OS_TENANT_ID=/OS_PROJECT_ID=/' \
         | awk -F= '!seen[$1]++'
       printf 'OpenStack password: ' >&2; read -rs p; echo >&2
       printf 'OS_PASSWORD=%s\n' "${p}"; unset p
     } > ~/.config/orrery/ovh-openstack.env
   )
   ```

   Check it without showing any value, then delete the download:

   ```
   cut -d= -f1 ~/.config/orrery/ovh-openstack.env
   ls -l ~/.config/orrery/ovh-openstack.env
   rm "${f}"
   ```

   *Expected:* mode `-rw-------` and exactly these 8 key names: `OS_AUTH_URL`, `OS_IDENTITY_API_VERSION`, `OS_USER_DOMAIN_NAME`, `OS_PROJECT_DOMAIN_NAME`, `OS_PROJECT_ID`, `OS_USERNAME`, `OS_REGION_NAME`, `OS_PASSWORD`. A missing name: see [the troubleshooting entry](troubleshooting.md#ovh-the-credentials-or-the-owner-file-is-refused).
7. **Your address file `~/.config/orrery/ovh.env`.**

   ```
   ip=$(curl -4 -s https://ifconfig.me); print -r -- "${ip}"
   (umask 077; printf 'OWNER_CIDRS=%s/32\n' "${ip}" > ~/.config/orrery/ovh.env)
   ls -l ~/.config/orrery/ovh.env
   ```

   *Expected:* the printed address is your home connection's IPv4, and the mode is `-rw-------`. If your provider changes the address later: [operate.md](operate.md#ovhcloud-your-address-changed).
8. **The spending alert.** Project, **Cost center**, **Estimate of my next invoice**, **On-demand consumption alert**, **Create an alert**: EUR 20, to your email.

Then run the preflight, which reads only (`ORRERY_ENV=ovh scripts/ovh-preflight.sh`): a `✓` per file and per check. A `✗` line is explained in [troubleshooting.md](troubleshooting.md#ovh-the-preflight-says-a-flavor-the-qos-policy-ext-net-or-the-quota-is-missing).

Checklist: account with two-factor; project `orrery` with a payment method; vRack attached; UK1 quota enough; OpenStack user with operator roles; `ovh-openstack.env` (8 keys, mode 600) and the RC download deleted; `ovh.env` (`OWNER_CIDRS`, mode 600); the EUR 20 alert.
