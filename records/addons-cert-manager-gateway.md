# cert-manager, a lab CA and the HTTPS Gateway, installed by Argo CD

Talos v1.14.7, Kubernetes v1.36.7, cert-manager v1.21.3, Cilium 1.20.5 (Gateway API v1.6.3, standard channel), Argo CD v3.6.3.

## Goal

HTTPS for apps in the lab, with a certificate your browser or curl can verify: cert-manager issues a lab CA, the CA signs a
certificate for `*.orrery.test`, and one Gateway on a fixed address (`10.231.0.210`) terminates TLS and sends plain HTTP to https. The
template app attaches its route to this Gateway in a later task.

What is installed, and why (the files):

- `gitops/apps/templates/cert-manager.yaml` (wave 0) and `gitops/values/cert-manager.yaml`: the OCI chart `quay.io/jetstack/charts`; CRDs from the
  chart (the chart's `keep` policy leaves them on delete, so `gitops-down` sweeps `cert-manager.io` and `acme.cert-manager.io`); the
  `startupapicheck` hook Job off (Argo CD would loop on it); one replica each of the controller, webhook and cainjector (a **lab difference**:
  production runs 2 or 3); namespace labelled `restricted`; a ServiceMonitor (Prometheus selects every monitor, no label needed).
- `gitops/apps/templates/gateway.yaml` (wave 1: it needs cert-manager's CRDs and webhook) and `gitops/gateway/`:
  - `ca.yaml`: ClusterIssuer `orrery-selfsigned` signs the CA Certificate `orrery-ca` (isCA, ECDSA P-256, 10 years, Secret `orrery-ca` in `cert-manager`); ClusterIssuer `orrery-ca` uses it. Argo CD sync waves inside the Application order the three.
  - `gateway.yaml`: Namespace `gateway-system`; Certificate `orrery-gateway-tls` (`*.orrery.test`, `orrery.test`, issuer `orrery-ca`, 90 days, renew 30 days before); Gateway `orrery-gateway` (class `cilium`, listeners `https` 443 Terminate and `http` 80, routes allowed only from `app` and `gateway-system`); HTTPRoute `https-redirect` (301 to https). The certificate is explicit: no cert-manager Gateway annotation, no feature gate.
- Static address: `spec.addresses` (`type: IPAddress`), the mechanism of Cilium's Gateway API documentation (`Documentation/network/servicemesh/gateway-api/addresses.rst`, v1.20; it works with LB-IPAM). It worked on the first run: the fallback (the `io.cilium/lb-ipam-ips` annotation under `spec.infrastructure`) was not needed.
- Nothing outside the computer: `10.231.0.210` is in `orrery-pool` (`.200`-`.239`) and is announced only by the `orrery-l2` policy on the nodes' `ens*` NIC; each node has one NIC, on `orrery-net` (bridge `orrery-br0`), so only that bridge sees it.
- `scripts/ca.sh export` (`make ca-export`): writes the public certificate to `~/.local/state/orrery/orrery-ca.crt` (mode 644; the directory orrery already uses for its generated files, outside the repository), through a temporary file and a rename. It reads the Secret key `ca.crt` (it held the CA on the real run; `tls.crt` is the fallback) and never `tls.key`.
- `gitops/monitors/cert-manager-rules.yaml` and `tests/rules/cert-manager-rules.test.yaml`: `CertificateExpiringSoon` (under 14 days left, or not Ready for 15 minutes) with promtool unit tests.
- `scripts/gitops.sh`: namespaces, CRD groups, and the final webhook check (`WEBHOOK_RE='cert-manager|longhorn-webhook'`).
- `scripts/addons.sh render-apps`: an OCI source has no scheme in an Application and `oci://` in the lock; the lookup now adds it.

## Commands

All from the repository root, on branch `feat/gateway` (pushed first: Argo CD reads the branch from GitHub).

```
make check
make gitops-lint
make up
make gitops-up REVISION=feat/gateway
make ca-export
curl --cacert ~/.local/state/orrery/orrery-ca.crt --resolve x.orrery.test:443:10.231.0.210 -sS -o /dev/null -w '%{http_code}\n' https://x.orrery.test/
curl -sS -o /dev/null -w '%{http_code} %{redirect_url}\n' --resolve x.orrery.test:80:10.231.0.210 http://x.orrery.test/
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n gateway-system get gateway,svc,certificate
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name
ORRERY_YES=1 make gitops-down
ORRERY_YES=1 bash -c 'yes yes | make down'
scripts/status.sh --check
```

## Expected

- `make gitops-lint`: 13 resources (apps), 20 (directories), 305 (rendered Applications, 47 of them CRDs that kubeconform skips).
- `gitops-up`: every Application Synced and Healthy (12 with root). The OCI chart needed **no** repository declaration in Argo CD: it pulled `quay.io/jetstack/charts` as an unregistered OCI source (the template chart in Task 5 is OCI too; the same applies).
- Gateway: `status.addresses` `[{"type":"IPAddress","value":"10.231.0.210"}]`, conditions `Accepted=True Programmed=True`. Cilium made the Service `cilium-gateway-orrery-gateway` (LoadBalancer, external IP `10.231.0.210`, ports `80:30655/TCP,443:32664/TCP`). Both Certificates `READY True`.
- `make ca-export`: `✓ wrote the CA certificate ...`; the https curl prints `404`, the http curl prints `301 https://x.orrery.test:443/`.
- Webhook configurations after `gitops-up`: `cert-manager-webhook` (validating and mutating), `longhorn-webhook-validator`, `longhorn-webhook-mutator`. The Prometheus targets of cert-manager (controller, webhook, cainjector) are `up`.
- Working sets (kubelet summary API, one sample after the sync): controller 25 Mi, webhook 12 Mi, cainjector 54 Mi; requests 32 / 16 / 68 Mi, limits 64 / 48 / 128 Mi. Node memory with everything running: cp1 37.5 %, w1 35.0 %, w2 30.5 %.
- `gitops-down`: `✓ no CRD of longhorn.io, monitoring.coreos.com, cert-manager.io, acme.cert-manager.io or argoproj.io remains` and `✓ no webhook configuration matching cert-manager|longhorn-webhook remains`. Then `make down` and `scripts/status.sh --check`: `✓ no orrery- domains`, `✓ no orrery- leftovers`.

## What happened

- `make up` took 129 s; `gitops-up` 290 s, every Application Synced and Healthy; `gitops-down` took 190 s and both final checks printed ✓.
- Found by `gitops-lint`, fixed in Phase 1: `render-apps` could not find an OCI source's lock line.
- Found live: Longhorn's two webhook configurations are in the same list, so `WEBHOOK_RE` covers them too.
- The first `kubectl get` from a one-line shell function failed in zsh (function over an alias); a small script did it.

## Time taken

`make up` 129 s; `gitops-up` 290 s; `gitops-down` 190 s.

## What to remember

- The CA is new on every install: run `make ca-export` after each `gitops-up`, and expect a client with the old file to fail verification.
- A Gateway with no route answers 404 over valid TLS; that is the proof the listener, the certificate and the address work.
- Charts that keep their CRDs need `gitops-down` to sweep them by group, and a webhook configuration left behind refuses later creates: the final check lists both.
- One replica of each cert-manager component is a lab choice, not the production default advice.
