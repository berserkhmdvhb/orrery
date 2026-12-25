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

Not tried: the running lab, the NetworkPolicies, Argo CD's sync, the alert, and a `gitops-up` on an empty cluster.

## Time taken

`create` under 1 s, `install` 1 s, a second `install` 1 s, `status` under 1 s. OpenBao's three replicas were ready about 75 s after
`helm install`.

## What to remember

- Without a tuned mount a certificate lives 32 days at most, whatever the role says.
- A role's `max_ttl` needs `not_after_bound: forbid` beside it.
- The audience of a ClusterIssuer's token is `vault://<issuer name>`.
- A name constraint protects the client even when the signer is misconfigured.
