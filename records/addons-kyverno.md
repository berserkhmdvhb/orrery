# Kyverno and an image policy: the namespace `app` admits only signed or allowlisted images

Talos v1.14.7, Kubernetes v1.36.7, Kyverno chart 3.10.0 (app v1.20.0), cosign v3.1.6, Argo CD v3.6.3.

## Goal

In the namespace `app`, a Pod is admitted only when each of its images is either (1) from `ghcr.io/lodestar-platform/fullstack_template/`
with a keyless signature from the template's `reusable-build.yml` on a release tag, or (2) a third-party image on a short allowlist, by
repository and pinned digest. The policy covers `app` and nothing else, so a Kyverno outage never blocks Pods elsewhere. The app itself comes in a later task.

What is installed, and why (the files):

- `gitops/apps/templates/kyverno.yaml` (wave 0) and `gitops/values/kyverno.yaml`: the chart; two admission controllers with a PodDisruptionBudget of `minAvailable 1` and the chart's preferred anti-affinity, one replica of each other controller (a **lab difference**: production runs
  three admission controllers and two of each other one; the admission controller is the only one in a request path, and a drain that took the single replica blocked the database's primary label for 85 s: [app-disruption.md](app-disruption.md)); ServiceMonitors; the CRD-migration and legacy-policy-check hook Jobs off; the webhook-cleanup
  pre-delete hook left on, so the Application declares Argo CD's three finalizers (as Longhorn's does); namespace `restricted` (the chart's pods and hook Jobs comply).
- `gitops/apps/templates/policies.yaml` (wave 1: it needs Kyverno's CRDs and webhooks) and `gitops/policies/`: `namespace-app.yaml` (PSA `restricted` on enforce, audit and warn) and `app-images.yaml`.
- `gitops/policies/tests/`: `kyverno test` cases that need no network (run by `make gitops-lint`, floor 4).

## Which API, and why (the signature format)

The template images are signed as **Sigstore bundles v0.3 stored as OCI referrers** (cosign v3's default): `cosign tree` lists a referrer of type
`https://sigstore.dev/cosign/sign/v1`, the manifest's `artifactType` is `application/vnd.dev.sigstore.bundle.v0.3+json`, and the classic
`sha256-<digest>.sig` tag does not exist (404). Kyverno 3.10.0 serves `ImageValidatingPolicy` at `policies.kyverno.io/v1` (GA), and that
API verified the bundle live (below), so `ClusterPolicy` with `verifyImages` was not used. Docs for this version:
<https://kyverno.io/docs/policy-types/image-validating-policy/> (v1.20.0).

Decisions in `app-images.yaml`:

- Two validations (one policy, so `kyverno test` reports one result per Pod): rule 1 needs `@sha256:` in each template image and `verifyImageSignatures` to pass; rule 2 needs every other image in the allowlist.
- Allowlist: the CEL variable `allowed` in the policy file (repository, digest, reason), not a ConfigMap read with `resource.Get`: one reviewable file, testable with no cluster, no extra RBAC, no read that can fail on the admission path. It starts with the chart's database client image (`postgres@sha256:f2f98726...`); CloudNativePG's images come with the database task.
- Webhook scope: `matchConstraints.namespaceSelector` on `kubernetes.io/metadata.name: app`, rules for `pods` and `pods/ephemeralcontainers` (CREATE, UPDATE). Init and ephemeral containers are checked too.
- `matchImageReferences: "*"`: with only the template glob a busybox Pod is skipped and passes. So `mutateDigest` resolves the tag of every image in `app`.
- `evaluation.background.enabled: false`: with background scanning the policy is not Ready (Argo CD shows `policies` Degraded) because the reports controller cannot list the subresource `pods/ephemeralcontainers`.
- `failurePolicy: Fail`, `validationActions: [Deny]`.

## Commands

On branch `feat/policies` (pushed first: Argo CD reads the branch from GitHub).

```
make check
make gitops-lint
make up
make gitops-up REVISION=feat/policies
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig get imagevalidatingpolicies
```

An admitted Pod (the backend by tag; the spec meets `restricted`), then the refusals:

```
cat <<'EOS' | kubectl --kubeconfig ~/.local/state/orrery/kubeconfig apply -f -
apiVersion: v1
kind: Pod
metadata: {name: t-admit, namespace: app}
spec:
  securityContext: {runAsNonRoot: true, runAsUser: 10001, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: c
      image: ghcr.io/lodestar-platform/fullstack_template/backend:4.5.2-prod-3fbb869
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
EOS
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n app get pod t-admit -o jsonpath='{.spec.containers[0].image}{"\n"}'
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n app run t-bb --image=busybox --restart=Never
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n app debug t-admit --image=busybox:1.37 --profile=restricted -- true
kubectl --kubeconfig ~/.local/state/orrery/kubeconfig -n app delete pod t-admit
ORRERY_YES=1 make gitops-down
ORRERY_YES=1 bash -c 'yes yes | make down'
scripts/status.sh --check
```

(`kubectl run` of busybox is refused by the policy before the Pod Security check; the real message is under Expected.)

## Expected

- `make gitops-lint`: 15 resources (apps), 22 (directories, now with `gitops/policies/*.yaml`), 385 (rendered Applications, 69 of them CRDs kubeconform skips), 4 kyverno tests passed.
- `gitops-up`: every Application Synced and Healthy once the policy is admission-only (with background scanning on, `policies` stayed Degraded: `RBACPermissionsGranted False ... pods/ephemeralcontainers`).
- The admitted Pod's image after admission: `ghcr.io/lodestar-platform/fullstack_template/backend:4.5.2-prod-3fbb869@sha256:ee72e2e70bcba86ff35bbed97953459df3891ce11bbe3d06f30321ac4737ddc3`: the signature (a bundle) verified and the digest was added.
- busybox: `admission webhook "ivpol.validate.kyverno.svc-fail" denied the request: Policy app-images failed: an image outside ghcr.io/lodestar-platform/fullstack_template/ must be in the allowlist of the policy app-images, by repository and digest`.
- `kubectl debug` with busybox:1.37: the same refusal (the ephemeral container is checked), and the Pod `t-admit` kept running.
- `ghcr.io/lodestar-platform/fullstack_template/backend:0.0.0-unsigned` (a tag that does not exist): refused earlier, by the mutating step: `admission webhook "ivpol.mutate.kyverno.svc-fail" denied the request: Policy app-images error: failed to update digest: failed to resolve digest for image ...:0.0.0-unsigned: ... MANIFEST_UNKNOWN: manifest unknown`. So this image never reaches the signature rule.
- A signed image whose identity does not match (a throwaway copy of the policy with `subjectRegExp: ^https://github\.com/someone-else/.*$`, in a throwaway namespace): `... attestor "template": failed to verify cosign signatures: no matching attestations: failed to verify certificate identity: no matching CertificateIdentity found, last error: expected SAN value to match regex "^https://github\.com/someone-else/.*$", got "https://github.com/lodestar-platform/fullstack_template/.github/workflows/reusable-build.yml@refs/tags/v4.5.2"`.
- The digest rule (a throwaway copy with `mutateDigest: false`): the backend by tag is refused with `an image of ghcr.io/lodestar-platform/fullstack_template/ must be referenced by digest and carry a valid keyless signature from reusable-build.yml of a release tag`; the same image by digest is admitted.
- **Rekor unreachable** (a throwaway copy with `ctlog.url: https://127.0.0.1:9`): the signed image by digest was **still admitted**, and a busybox Pod in the same namespace was still refused (the copy was enforced). The bundle carries its transparency-log proof, which Kyverno checks offline, so for bundle-signed images a Rekor outage does not stop admission; the `ctlog.url` is not contacted. This replaces the brief's expectation of a "clear error".
- Webhook configurations after `gitops-up` (14 in all): cert-manager-webhook (validating and mutating), longhorn-webhook-validator and -mutator, and Kyverno's `kyverno-cel-exception-`, `kyverno-cleanup-`, `kyverno-exception-`, `kyverno-global-context-`, `kyverno-policy-`, `kyverno-resource-`, `kyverno-ttl-validating-webhook-cfg` and `kyverno-policy-`, `kyverno-resource-`, `kyverno-verify-mutating-webhook-cfg`. `WEBHOOK_RE='cert-manager|longhorn-webhook|kyverno'` covers them.
- The chart renders no NetworkPolicy and its `helm.sh/hook: test` Pods were not created by Argo CD: the `kyverno` Application stayed Synced and Healthy. Egress to ghcr.io and the Sigstore TUF mirror worked (the verification succeeded).
- Working sets (kubelet summary API, one sample 8 minutes after the sync, after three verifications): admission 71 Mi, background 30 Mi, cleanup 60 Mi, reports 53 Mi; requests 96 / 40 / 80 / 68 Mi, limits 256 / 96 / 160 / 160 Mi. cert-manager: 0 restarts, no OOMKilled, working sets 26 / 13 / 58 Mi. Node memory: cp1 42 %, w1 32 %, w2 54 %.
- `gitops-down`: `✓ no CRD of longhorn.io, monitoring.coreos.com, cert-manager.io, acme.cert-manager.io, kyverno.io, policies.kyverno.io, reports.kyverno.io, wgpolicyk8s.io or argoproj.io remains` and `✓ no webhook configuration matching cert-manager|longhorn-webhook|kyverno remains`; the namespace `app` deleted without hanging.

## What happened

- `make up` took 153 s of its own cluster step; `gitops-down` took 188 s and both final checks printed ✓.
- Found live: the policy was Degraded (see Expected) once `pods/ephemeralcontainers` was in its rules; fixed with `evaluation.background.enabled: false`, verified on the live object by a patch (Argo CD's self-heal would revert it until the commit is pushed).
- Found live: the Rekor-unreachable test does not refuse, for the reason above.
- Found in Phase 1: `kyverno test` fetches the image data from ghcr.io for template images, so the "template image passes" case is live only; the "Pod in `default` is not covered" case is a bats test using `kyverno apply`.

## Time taken

`gitops-down` 188 s. (`make up` and `gitops-up` were run once, with the policy fix after.)

## What to remember

- Read the signature format first: a Sigstore bundle referrer is not a `.sig` tag, and the API you pick must verify it.
- A policy that matches only the images it verifies skips the other images; match everything and branch inside the rules.
- `images.containers` is only the containers: add init and ephemeral ones.
- The webhook scope is the namespace selector; keep it, so a Kyverno outage stays inside `app`.
- Do not count on Rekor being down to stop a bundle-signed image: the proof travels with the signature.
- The admission controller needs two replicas on two nodes: its Fail webhook sits in the path of every Pod update in `app`, including CloudNativePG's label patch after a switchover.

## The second signer (2026-12-29, tried on kind only)

Since template 6.0.0 the images and the chart are signed by the shared workflows of `lodestar-platform/pipelines`. The sections above
describe the policy before that. Read from the certificates of 8.0.0 with cosign and openssl: images by
`reusable-build-sign-attest.yml@refs/tags/v1.4.3`, the chart by `reusable-chart-release.yml@refs/tags/v1.4.3`, both with source
repository `lodestar-platform/fullstack_template` and ref `refs/tags/v8.0.0`.

- The policy accepts the old signer as before, or the shared build workflow together with `githubWorkflowRepository` (the field
  `attestors[].cosign.keyless.additionalExtensions`, which Kyverno 1.20 enforces).
- For the shared signer the policy asks for cosign's signature statement by name. `verifyImageSignatures` counts any signed bundle: it
  admitted the platform manifest inside the 8.0.0 index, which has an SBOM and no signature. The old signer is checked as before, so
  there an image with only a signed statement of that workflow still passes.
- `webhookConfiguration.timeoutSeconds: 30`. With the default 10 s the 8.0.0 images (seven bundles each) were never admitted. This
  also renames the webhooks to `ivpol.*.kyverno.svc-fail-finegrained-app-images`.
- The attestor also asks for `githubWorkflowRef: refs/tags/v8.0.0`, so a build of the template's main branch is refused, as before
  only releases passed. Kyverno compares the ref exactly, not by a pattern: each release that may run has its own attestor. To
  update, add one for the new tag (to `attestors` and to the first validation) before or with the chart; remove the old one when
  no Pod of that release is left and the way back is no longer wanted. `gitops-lint` compares the chart version with the refs.
- Not taken: reading the ref from the signed build provenance in CEL, which needs no line per release. That the value read
  can only come from the verified statement could not be shown here (no forged statement can be signed to try it).

On kind (Kubernetes 1.35.8, Kyverno 1.20.0, server-side dry runs): 8.0.0 and 4.5.2 images admitted; with the repository changed in a
copy of the policy, 8.0.0 refused and 4.5.2 admitted; an image in the template's path with nothing attached refused. A first look at an
8.0.0 image took 6 to 9 s. Not tried: the lab.
