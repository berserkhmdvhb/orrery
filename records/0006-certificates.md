# 06. Certificates, CA rotation, and a lost talosconfig

## Goal

Read the cluster's certificate dates, keep an encrypted copy of the Talos secrets (the CAs), rotate the Talos and Kubernetes CAs on the running cluster, and then make a new talosconfig from that copy after the old one is gone. Pass marks: the old talosconfig and kubeconfig are refused and the new ones work, no CA key or certificate was printed, no Pod still holds the old Kubernetes CA, a second plan of the talos root shows no changes, every Application is Synced and Healthy, etcd has three members, and the new talosconfig from the bundle works.

Two CAs sign everything. The Talos CA signs the `talosctl` client certificate and the nodes' API. The Kubernetes CA signs the API server's serving certificate and the kubeconfig's client certificate. Both last 10 years here, and the client and serving certificates last a year. A rotation replaces the CAs with new ones, so every older config stops working, and every Pod that cached the old Kubernetes CA must restart.

## Commands

From the repository root. The bundle is encrypted with age, to the key made by `make backup-keygen` (record [05](0005-etcd-recovery.md)).

```
make certs-check                                # read-only: each certificate's subject, issue date, expiry date and days left; ✗ under 30 days
make talos-secrets-export                         # write ~/.config/orrery/talos-secrets.yaml.age (mode 600) from a control plane; cluster-up runs it
make talos-secrets-import                 # put the bundle into the talos root's state (asks to confirm)
make certs-rotate                         # rotate both CAs, restart the Pods, refresh the bundle, apply the gated plan (asks to confirm)
make certs-restart SINCE=<RFC3339 UTC>    # only the restart step (asks to confirm)
make talosconfig-regain                   # a new talosconfig from the bundle; refuses when one exists (asks to confirm)
```

What each target runs (`scripts/certs.sh`; `ORRERY_YES=1` answers a confirmation; `DRY_RUN=1` prints the `▶` lines and runs none):

- **`make certs-check`** reads five certificates: the talosconfig's CA and client certificate, the kubeconfig's CA and client certificate, and the API server's serving certificate through the VIP (`openssl s_client`). It prints only a subject and dates, never a key or a body.
- **`make talos-secrets-export`** reads the machine config of the first control plane that answers (`talosctl get machineconfig v1alpha1 -o yaml`, its `.spec`), makes the secrets with `talosctl gen secrets --from-controlplane-config`, checks 14 non-empty fields and that its Talos CA equals the talosconfig's, and encrypts it with age. Plaintext exists only under `$XDG_RUNTIME_DIR` and is removed on every exit. The previous bundle becomes `.prev`. The bundle is never read from the tofu state.
- **`make talos-secrets-import`** copies the encrypted state to `talos.tfstate.pre-import`, then runs `tofu state rm` and `tofu import` of `talos_machine_secrets.this` from the decrypted bundle.
- **`make certs-rotate`**, in order:
  1. keeps `talosconfig.pre-rotate` and `kubeconfig.pre-rotate`;
  2. runs `talosctl rotate-ca --dry-run=false --talos=true --kubernetes=true --with-docs=false --with-examples=false` on all control planes, its output going to a private file (it holds the CA keys), and prints only ✓ or ✗;
  3. installs the new talosconfig and fetches the kubeconfig again;
  4. restarts the Pods that started before the rotation (the same as `certs-restart`), in the order: kube-system, Kyverno, the other owners by namespace, the CloudNativePG Clusters last;
  5. refreshes the bundle and imports it;
  6. plans the talos root to a saved plan, and a gate reads it (see Expected);
  7. inside the gate, asks to confirm and applies that exact saved plan;
  8. a second plan must say No changes.
- **`make certs-restart`** restarts every Pod that mounts a service-account token and started before `SINCE` (default: the issue date of the API server's serving certificate). It skips static Pods, Longhorn's instance-manager, engine-image and share-manager Pods, finished Job Pods and Pods with no owner.
- **`make talosconfig-regain`** decrypts the bundle, makes a talosconfig with `talosctl gen config ... --with-secrets`, checks that a control plane accepts it, and installs it with mode 600.

The drill ran the rotation with the request probe (`make probe-run`) in a second terminal, and wrote the old configs' fingerprints down first. After the rotation it tried the `.pre-rotate` configs (refused), then moved the talosconfig away and ran the regain.

The runbook: [operate](../docs/operations/operate.md#check-certificate-expiry) and [troubleshooting](../docs/operations/troubleshooting.md#x509-certificate-signed-by-unknown-authority-in-pods-after-a-ca-rotation).

## Expected

- `make certs-check`: five `✓` lines, each with `issued YYYY-MM-DD HH:MM UTC, not after YYYY-MM-DD (N days)`, and no key or certificate body.
- `make talos-secrets-export`: the bundle exists with mode 600 and starts with `age-encryption.org/v1`; no plaintext is left.
- `make certs-rotate`: exit 0 with no `✗`. The gate allows only: `talos_machine_secrets.this` unchanged; `talos_machine_bootstrap.this` unchanged or updated in `client_configuration` only; the config applies unchanged or updated; the kubeconfig resource unchanged, updated or replaced; data sources read. The drill's plan was 0 to add, 5 to change, 0 to destroy, and the apply rebooted no node. The second plan, and an independent `scripts/tofu.sh talos plan`, say `No changes`.
- A leak check on the rotate output (any run of 60 or more base64 characters) finds only public values: the age recipient and the installer image path.
- The old talosconfig fails with a TLS handshake error and the old kubeconfig with `x509: certificate signed by unknown authority`; the new ones work, and the CA fingerprints changed.
- Two counts of `x509` and `unknown authority` lines in every Pod's log of the last 2 minutes, 1 and 4 minutes after the rotation, find none.
- `make talosconfig-regain`: exit 0 in about a second, a mode 600 talosconfig, and `talosctl version` and `etcd members` work (3 members, none a learner).
- After: 17 of 17 Applications Synced and Healthy, three etcd members, no plaintext, the bundle at mode 600, `make capacity-check` still fits with any one node down.
- The probe: see below. The plan expected 0 failed seconds. That was not met.

## What happened

Times are UTC. Lab: three control planes, Talos v1.14.7, Kubernetes v1.36.7, CloudNativePG `app-db` with 2 instances.

### Run 1: NotFound on the machine config

The bundle step read `/system/state/config.yaml` with `talosctl read`. Talos 1.14 answered NotFound: that directory lists nothing. The run stopped at that step, with the cluster unchanged.

**Cause:** in Talos 1.14 the machine config is a resource, not a file. **Fix:** read the `MachineConfig` resource (`talosctl get machineconfig v1alpha1 -o yaml`, its `.spec`, which holds 31 documents). A check was added: 14 non-empty fields, and the Talos CA equal to the talosconfig's.

### Run 2: three problems after the rotation

The bundle and the rotation worked: the old configs were refused and the new ones worked. Three things were wrong.

1. **rotate-ca printed the old and new CA certificates and keys.** They reached the drill's transcript. **Fix:** its output goes to a private file, and only ✓ or ✗ is shown (a failure shows the last lines with keys, certificates and long base64 removed). Run 3 rotated the CAs again, because those keys had been exposed.
2. **The import planned an update.** The next plan of the talos root showed `talos_machine_secrets` updated in place (`talos_version` from `v1.3` to `v1.14.7`, `machine_secrets` unknown) and the bootstrap updated. **Cause:** provider v0.12.0's import sets `talos_version` to `"v1.3"`. **Fix:** `ignore_changes = [talos_version]` on the resource, and a gate that reads the saved plan and applies only the exact plan it allowed.
3. **Pods kept the old CA.** In-cluster clients logged `x509` errors against `10.96.0.1`. Some healed by crashing; the Argo CD controller logged about 12 700 lines in 2 minutes and CoreDNS kept failing. **Cause:** a Pod reads the cluster CA once, at start. **Fix:** `certs.sh restart`, called by the rotation, in the phase order above.

### Run 3: every mark met

The rotation started at 22:45:38 and ended at 22:58:04: 12 min 26 s (746 s), exit 0, no ✗. The rotation made the CAs of a third generation, so the fingerprints differ from before. The leak check found 2 matches, both public. The gate allowed 0 to add, 5 to change, 0 to destroy, the saved plan was applied (three config applies, no node rebooted: uptime 7993 s at 23:03), the second plan and an independent plan said No changes. The old talosconfig and kubeconfig were refused, the new ones worked, and the `.pre-rotate` files were deleted. The regain took 1 second. The bundle was 10520 bytes at mode 600 before and after. `app-db`'s primary was `app-db-1` before and after.

| Step | Time | Note |
|---|---|---|
| T0, rotate started | 22:45:38 | |
| First restart | 22:48:13 | 2 min 35 s after T0: rotate-ca, the new talosconfig, the kubeconfig |
| Restarts, then the saved plan | 22:48:13 to 22:57:40 | 9 min 27 s, kube-system through monitoring, then `app-db` |
| Apply and the second plan | 22:57:40 to 22:58:04 | 24 s |
| T1, rotate exit 0 | 22:58:04 | 12 min 26 s |
| Regain | 22:59:14 | 1 s |
| 17 of 17 Applications stable | 22:59:20 and 22:59:50 | 1 to 2 min after T1 |
| `x509` count 1 | 22:59:01 | T1 + 57 s: 0 in every namespace |
| `x509` count 2 | 23:02:11 | T1 + 4 min 7 s: 0 in every namespace |

Before the rotation the count was 168 lines in `argocd` and 15 in `kube-system` (leftovers of run 2) and 0 elsewhere.

**The probe was not 0 s.** The plan expected 0 failed seconds; the probe sampled 772 seconds and 41 failed. It was stopped at about 22:58:30, shortly after the apply started, so it covers the apply only partly.

| Window | Failed s | Codes | Cause |
|---|---|---|---|
| 22:45:39 to 22:45:54 | 3 | curl 28 and 7 | rotate-ca on the Talos CA |
| 22:47:54 to 22:48:58 | 6 | curl 28, 7 and 56 | the API servers restarting for the new Kubernetes CA, then the Cilium restart that began at 22:48:13; at the probe's 1 s resolution the two cannot be told apart |
| 22:57:04 to 22:57:37 | 32 | 503 (2 to 3 of 5 requests) | `app-db` restarting its primary in place |

The first two groups are 9 seconds and come from the rotation and the restarts of the API servers and Cilium. After 22:48:58, the rest of the Pod restarts, through monitoring, caused 0 failed seconds. The 32 seconds are the database: CloudNativePG's default `primaryUpdateMethod: restart` restarts the primary where it runs and promotes no replica meanwhile, so the app has no primary until it is back. `primaryUpdateMethod: switchover` should cut the 32 s; it will be measured in Task 8.

### Findings

Six entries in [findings.md](findings.md#certificates-talos-and-kubernetes-cas): the Talos 1.14 config location, `rotate-ca` printing keys, Pods keeping the old CA, the provider's import default, CloudNativePG's primary update, and the CA's validity.

One more fact: the new CAs have `notBefore` equal to the rotation time and `notAfter` 87600 h later, which is 3650 days, so leap days end it 3 days before the anniversary. The CAs they replaced were issued the same day, so the `notAfter` date did not change. `make certs-check` therefore prints the issue date: the dates alone cannot show that a same-day rotation happened.

## Time taken

- Rotation: 12 min 26 s from start to exit 0 (2 min 35 s to the first restart, 9 min 27 s of restarts, 24 s for the gate, the apply and the second plan).
- Regain: 1 s.
- Applications stable: 1 to 2 min after the rotation ended; no CA error left 4 min 7 s after.

## What to remember

- A CA rotation replaces the trust of every client. Do it with `make certs-rotate`, never `talosctl rotate-ca` by hand: it prints the CA keys.
- Pods keep the old Kubernetes CA until they restart, and the order matters: kube-system, the admission controller, operators, then what they manage. Never touch Longhorn's instance-manager or engine-image Pods.
- The encrypted bundle is how a lost talosconfig comes back. Keep the age key off this computer too.
- A rotation is not free: about 12½ minutes, 9 seconds of blips from the control plane, and 32 seconds of 503 while a 2-instance database restarts its primary.
- To prove a rotation, compare the fingerprint or the issue date. The expiry date may stay the same.
