# Setup (once per workstation)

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
ends with exit code 0 and gitleaks reports no leaks.

## 5. Memory and the pre-flight

The nodes need 22 GiB of free memory (`MemAvailable`). Run the pre-flight alone at any time:

```
cd ~/Documents/projects/k8s/repo/orrery
scripts/preflight.sh
echo $?
```

*Expected:* no output and exit 0. On failure it prints one `preflight:` line per problem (low memory,
`10.231.0.0/24` already routed by something other than `orrery-br0`, or no libvirt access) and exits 1.

On a smaller machine, lower the floor knowingly:

```
ORRERY_MIN_FREE_GIB=16 scripts/preflight.sh
```
