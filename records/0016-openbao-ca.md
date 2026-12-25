# 16. OpenBao as a certificate authority

## Goal

Keep the lab CA's root off the cluster: a root on this computer signs an intermediate whose key OpenBao makes and keeps, and
cert-manager gets certificates through a login that can only sign. Tried on a throwaway kind cluster with made-up values:
cert-manager 1.21.3, OpenBao 2.7.4 from `gitops/values/openbao.yaml` and `gitops/openbao/`.

## Commands

What the owner runs ([openbao.md](../docs/operations/openbao.md#the-certificate-authority)):

```
make openbao-ca-keygen
make openbao-ca-install
make openbao-ca-status
make ca-export
```

## Expected

```
✓ made the root CA: ~/.config/orrery/local/openbao-ca-root.crt and its encrypted key ...; copy both off this computer
✓ OpenBao signs for orrery.test (7 written now)
✓ OpenBao signs for orrery.test: nothing to write
✓ the intermediate has over 120 days left
```

## What happened

The kind run differed from the lab: one node, no NetworkPolicy, no Argo CD (manifests applied by hand), a `longhorn-single` class
of kind's provisioner.

- A ClusterIssuer of type Vault named `orrery-ca` (made for the test) signed the Gateway's certificate. Its Secret held the leaf and
  the intermediate in `tls.crt` and the root in `ca.crt`, and verified against the root. So `set-signed` is given the intermediate
  and the root together.
- cert-manager's token logged in with the audience `vault://orrery-ca`. The audiences `openbao`, `vault://trial-other` and the
  default one were refused. cert-manager did not try to revoke its token.
- Refused: `example.com`, an IP address, `not_after`, and with the login's token every other path tried, `pki/issue` and
  `sign-verbatim` among them. 91 days gave a certificate of 90, with a warning ([findings.md](findings.md)).
- An e-mail name (`x@orrery.test`, `x@a.orrery.test`) was signed through the role, with any `cn_validations`; with `hostname` only,
  not as a common name. The CA certificates now constrain mailbox names too, so it does not verify ([findings.md](findings.md)).
- With the root key moved away, `install` wrote nothing and succeeded, and `status` worked.
- The name constraints hold by themselves: through a role that allows any name (made for this check, then removed), OpenBao signed
  `example.com` and `10.0.0.1`, and `openssl verify` rejected both (`permitted subtree violation`, `excluded subtree violation`).
- `bao pki health-check` needs no login for the validity of the issuers, so the weekly check has no role. Without an engine it exits
  1 (`permission denied`), which the Job takes as "nothing yet".
- After `install --renew`, `status` listed the old intermediate beside the new one.

Not tried then: the running lab, the NetworkPolicies, Argo CD's sync, the alert, and a `gitops-up` on an empty cluster.

### The switch: the Gateway's certificate from OpenBao

A second kind cluster, 2026-12-25: Cilium with the Gateway API and the repository's own policies, Argo CD 3.6.3 following a copy of
this repository, `make gitops-up` from nothing. Left out or made smaller: Longhorn, Loki, Tempo, the collectors, the image policy,
the backups to R2; one node, other addresses.

- **An empty cluster in one go:** `gitops-up` ended green. The Gateway and its Certificate were applied while the issuer could not
  log in yet; the application `gateway` was `Degraded` and its sync finished. `install` ended at 14:36:03, and by 14:36:38 the issuer
  was Ready and HTTPS answered with OpenBao's certificate. Nothing had to be pushed on by hand for it.
- The first attempt stood still: see [findings.md](findings.md), "OpenBao waited for a certificate that its own sync had failed to
  make".
- **The merge on a running cluster:** the issuer was Ready through OpenBao within 5 s of Argo CD's sync, the certificate in use and
  `openbao-tls` did not change, and only Argo CD's own Pods restarted (its settings changed).
- **`reissue`:** 1 to 2 s, twice in a row. A probe that connected all the time with the exported CA file saw the old certificate, then
  the new one, and no refusal.
- **The way back:** issuer to the lab CA through git, `ca-export` (two CAs), `reissue`: signed by the lab CA, no refusal.
- **OpenBao at 0 replicas:** the issuer stayed `True` for over a minute, until something made cert-manager look again. A `reissue`
  timed out, the Secret did not change, and the Gateway served on. With the issuer `False`, `reissue` refused at once.
  `ClusterIssuerNotReady` fired after 15 minutes. With OpenBao back, the issuer was `True` and the waiting request signed after
  about 4 minutes, with nothing done by hand.
- **A role missing in OpenBao:** without the signing role, `reissue` stopped with `unknown role`; without the login role, the issuer
  went `False` with `invalid role name`. The old certificate stayed in use, and `make openbao-ca-install` wrote each one again.
- **Who reaches OpenBao on 8200:** Pods labelled as cert-manager's controller, in its namespace. Refused: the labels of its webhook and
  cainjector, the controller's label in another namespace, and `gateway-system`. The cluster ports 8201 and 8202 refused the
  controller too.
- **The policy `certificate-issuers`** refused `orrery-ca` from `default` and `app`, and `orrery-bootstrap-ca` from `gateway-system`.

Not tried: the running lab with several nodes, its L2 addresses and a real browser.

## Time taken

`create` under 1 s, `install` 1 s, a second `install` 1 s, `status` under 1 s. OpenBao's three replicas were ready about 75 s after
`helm install`.

## What to remember

- Without a tuned mount a certificate lives 32 days at most, whatever the role says.
- A role's `max_ttl` needs `not_after_bound: forbid` beside it.
- The audience of a ClusterIssuer's token is `vault://<issuer name>`.
- A name constraint protects the client even when the signer is misconfigured.
- cert-manager does not make a certificate again because its issuer changed; it has to be asked (`make openbao-ca-reissue`).
- A Ready ClusterIssuer says that the login worked when cert-manager last looked, not that it works now.
