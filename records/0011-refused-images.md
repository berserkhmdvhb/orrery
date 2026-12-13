# 11. The cluster refuses images it must not run

## Goal

Prove, with one command and nothing created, that the admission policy of namespace `app` (`app-images`, Kyverno's ImageValidatingPolicy) refuses the images it must and admits the template's own. Exercise 10 of step 6: `make drill-check-images`.

## Commands

```
cd ~/Documents/projects/k8s/repo/orrery
make drill-check-images
```

The script sends five server-side dry runs (`kubectl create --dry-run=server`, in namespace `app`); a dry run never pulls an image and never creates an object. The Pod meets the restricted Pod Security level, so only the image policy can refuse it.

| # | Image | Decided by |
|---|---|---|
| 1 | an unsigned public image by digest (busybox 1.37.0) | refused by the allowlist rule |
| 2 | Kyverno's own image by digest (signed by another identity) | refused by the allowlist rule; the identity rule is not reached |
| 3 | a template-path digest signed by a main-branch build (`backend` tag `0.0.0-main-e52985f`) | refused by the signature rule |
| 4 | the template's backend by tag (`backend:latest`) | admitted, and the returned object's image is pinned to `@sha256:` |
| 5 | the template's backend by the digest in its live Deployment | admitted |

`ORRERY_SIGNATURE_CASE_DIGEST=sha256:...` names another digest for case 3; set empty, the case is skipped with a printed reason.

## Expected

Five `✓` lines and `✓ 5 checks passed`. The refusals, word for word (Kyverno 1.20.0, 2026-12-10). Cases 1 and 2 (and a plain tag such as `busybox:1.37.0`):

```
Error from server: error when creating "STDIN": admission webhook "ivpol.validate.kyverno.svc-fail" denied the request: Policy app-images failed: an image outside ghcr.io/lodestar-platform/fullstack_template/ must be in the allowlist of the policy app-images, by repository and digest
```

Case 3:

```
Error from server: error when creating "STDIN": admission webhook "ivpol.validate.kyverno.svc-fail" denied the request: Policy app-images failed: an image of ghcr.io/lodestar-platform/fullstack_template/ must be referenced by digest and carry a valid keyless signature from reusable-build.yml of a release tag; verification details: image "ghcr.io/lodestar-platform/fullstack_template/backend@sha256:00314c82686b85c59a4a0ae5d491d42e33fe8fcdf493c93551871f6174c867aa", attestor "template": failed to verify cosign signatures: no matching attestations: failed to verify certificate identity: no matching CertificateIdentity found, last error: expected SAN value to match regex "^https://github\.com/lodestar-platform/fullstack_template/\.github/workflows/reusable-build\.yml@refs/tags/v[0-9]+\.[0-9]+\.[0-9]+$", got "https://github.com/lodestar-platform/fullstack_template/.github/workflows/reusable-build.yml@refs/heads/main"
```

Cases 4 and 5: the returned image is `ghcr.io/lodestar-platform/fullstack_template/backend:latest@sha256:ee72e2e70bcba86ff35bbed97953459df3891ce11bbe3d06f30321ac4737ddc3` and `...backend@sha256:ee72e2e7...`. The script matches the stable part of each message (`must be in the allowlist of the policy app-images`; `carry a valid keyless signature from reusable-build.yml of a release tag`).

## What happened

- The first version of the check had four cases and treated "signed by another identity" as one that reaches the signature rule. It does not: the policy sends every image outside `ghcr.io/lodestar-platform/fullstack_template/` to the allowlist (rule 2), and only template-path images reach the signature rule (rule 1). So Kyverno's own image and a plain tag get the allowlist's message. The check now names the rule that decided each case, and treats a refusal by the other rule as a failure.
- A case for the signature rule needs a digest in the template's path that has no valid release signature. One exists without publishing anything: the template's `0.0.0-main-*` builds are signed by `reusable-build.yml` at `refs/heads/main`, not by a release tag. Found read-only with the anonymous tags list of ghcr.io and `cosign tree` (a signature and a provenance referrer each). Kyverno's message names the identity it got. A truly unsigned image in that path (no signature at all) can only be made by publishing one to the owner's registry, which needs their approval; that was not done. A referrer manifest (the signature artifact itself) was also refused, with `no signatures found`.
- `backend:latest` is admitted: `mutateDigest` resolves the tag to a digest, then rule 1 verifies the digest's signature. The returned object's image is `backend:latest@sha256:...`, which the check asserts.
- Kyverno's image digest comes from its admission Pod's `imageID` (the Deployment spells a tag), the backend's from the live Deployment; neither is a stored value.
- Timings: the first run (four cases) 6 s; the five-case run 13 s (the signature verification calls Rekor and the registry).

## Time taken

Each live run: 6 s (four cases) and 13 s (five). The time to write the check was not measured.

## What to remember

- The allowlist is the gate for everything outside the template's path; the signature rule only ever sees the template's own images. A test of "signed by someone else" must be inside the template's path.
- A dry run is a complete test of an admission policy: the webhooks run, the image is never pulled, nothing is created.
- Read the refusal's own words: Kyverno names the rule and the identity it found, which is also the first thing to read when a legitimate image is refused.
- `make drill-check-images` needs the cluster, the network (ghcr.io, Rekor) and a healthy Kyverno admission webhook; if Kyverno is down, `app` creates are refused as well (see [07](0007-dead-nodes.md)).
