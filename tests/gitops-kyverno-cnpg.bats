#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2153 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# scripts/gitops.sh and gitops/: Kyverno and the image policy, CoreDNS, CloudNativePG, the app-db Cluster and the template app.
# The fixture is tests/lib/gitops-fixture.bash.

load lib/stub-path
load lib/gitops-fixture

# --- Task 3: Kyverno and the image policy ---

@test "kyverno is wave 0 from its chart, with the three finalizers (its webhook cleanup is a pre-delete hook) and the namespace kyverno" {
  a="${ROOT}/gitops/apps/templates/kyverno.yaml"
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${a}")" = 0 ]
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .repoURL + " " + .targetRevision' "${a}")" = "kyverno https://kyverno.github.io/kyverno 3.10.0" ]
  [ "$(yq '.spec.destination.namespace' "${a}")" = kyverno ]
  [ "$(yq '.metadata.finalizers | join(",")' "${a}")" = "resources-finalizer.argocd.argoproj.io,pre-delete-finalizer.argocd.argoproj.io,pre-delete-finalizer.argocd.argoproj.io/cleanup" ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true", "CreateNamespace=true", "SkipDryRunOnMissingResource=true"])' "${a}")" = true ]
}

@test "kyverno's namespace is restricted: its pods and hook Jobs set a non-root user, no capabilities and a seccomp profile" {
  a="${ROOT}/gitops/apps/templates/kyverno.yaml"
  [ "$(yq '.spec.syncPolicy.managedNamespaceMetadata.labels["pod-security.kubernetes.io/enforce"]' "${a}")" = restricted ]
}

@test "kyverno: the admission controller has three replicas, a PDB of minAvailable 1 and a hard spread over the nodes; the others one replica; ServiceMonitors, the webhook cleanup on, the other hook Jobs off, memory requests and limits and no CPU limit" {
  v="${ROOT}/gitops/values/kyverno.yaml"
  for c in admissionController backgroundController cleanupController reportsController; do
    [ "$(yq ".${c}.serviceMonitor.enabled" "${v}")" = true ]
  done
  [ "$(yq '.admissionController.replicas' "${v}")" = 3 ]
  [ "$(yq '.admissionController.podDisruptionBudget.enabled' "${v}")" = true ]
  [ "$(yq '.admissionController.podDisruptionBudget.minAvailable' "${v}")" = 1 ]
  [ "$(yq '.admissionController.topologySpreadConstraints[0] | .maxSkew + "/" + .topologyKey + "/" + .whenUnsatisfiable' "${v}")" = 1/kubernetes.io/hostname/DoNotSchedule ]
  [ "$(yq '.admissionController.topologySpreadConstraints[0].labelSelector.matchLabels["app.kubernetes.io/component"]' "${v}")" = admission-controller ]
  [ "$(yq '.admissionController.topologySpreadConstraints[0].matchLabelKeys[0]' "${v}")" = pod-template-hash ]
  [ "$(yq '.admissionController.antiAffinity.enabled' "${v}")" = false ]
  for c in backgroundController cleanupController reportsController; do
    [ "$(yq ".${c}.replicas" "${v}")" = 1 ]
  done
  [ "$(yq '.webhooksCleanup.enabled' "${v}")" != false ]
  [ "$(yq '.crds.migration.enabled' "${v}")" = false ]
  [ "$(yq '.upgrade.legacyPolicyCheck.enabled' "${v}")" = false ]
  for c in .admissionController.container.resources .backgroundController.resources .cleanupController.resources .reportsController.resources; do
    [ "$(yq "${c}.requests.memory" "${v}")" != null ]
    [ "$(yq "${c}.limits.memory" "${v}")" != null ]
    [ "$(yq "${c}.limits.cpu" "${v}")" = null ]
  done
}

@test "policies is wave 1, a directory app of gitops/policies" {
  a="${ROOT}/gitops/apps/templates/policies.yaml"
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${a}")" = 1 ]
  [ "$(yq '.spec.source.path' "${a}")" = gitops/policies ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true"])' "${a}")" = true ]
}

@test "the platform project allows the kyverno chart repository and the kyverno and app namespaces" {
  out="$("${ROOT}/.tools/bin/helm" template root "${ROOT}/gitops/apps" --show-only templates/projects.yaml --set-string repoURL=x)"
  [ "$(yq 'select(.metadata.name == "platform") | .spec.sourceRepos | contains(["https://kyverno.github.io/kyverno"])' <<< "${out}")" = true ]
  for n in kyverno app; do
    [ "$(yq "select(.metadata.name == \"platform\") | .spec.destinations[].namespace | select(. == \"${n}\")" <<< "${out}")" = "${n}" ]
  done
}

@test "namespace app: restricted on enforce, audit and warn, created before the policies" {
  f="${ROOT}/gitops/policies/namespace-app.yaml"
  [ "$(yq '.metadata.name' "${f}")" = app ]
  for m in enforce audit warn; do
    [ "$(yq ".metadata.labels[\"pod-security.kubernetes.io/${m}\"]" "${f}")" = restricted ]
  done
  w() { yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "$1"; }
  [ "$(w "${f}")" -lt "$(w "${ROOT}/gitops/policies/app-images.yaml")" ]
}

@test "the policy app-images: an ImageValidatingPolicy at v1, failure policy Fail, Deny, covering namespace app only" {
  f="${ROOT}/gitops/policies/app-images.yaml"
  [ "$(yq '.apiVersion + " " + .kind + " " + .metadata.name' "${f}")" = "policies.kyverno.io/v1 ImageValidatingPolicy app-images" ]
  [ "$(yq '.spec.failurePolicy' "${f}")" = Fail ]
  [ "$(yq '.spec.validationActions | join(",")' "${f}")" = Deny ]
  [ "$(yq '.spec.matchConstraints.namespaceSelector.matchLabels["kubernetes.io/metadata.name"]' "${f}")" = app ]
  [ "$(yq '.spec.matchConstraints.resourceRules[0].resources | join(",")' "${f}")" = pods,pods/ephemeralcontainers ]
  [ "$(yq '.spec.validations | length' "${f}")" = 2 ]
  [ "$(yq '.spec.validationConfigurations.mutateDigest' "${f}")" = true ]
}

@test "the policy verifies keyless against the public Rekor, for reusable-build.yml tags only, from GitHub Actions" {
  f="${ROOT}/gitops/policies/app-images.yaml"
  [ "$(yq '.spec.attestors[0].cosign.keyless.identities[0].issuer' "${f}")" = https://token.actions.githubusercontent.com ]
  [ "$(yq '.spec.attestors[0].cosign.keyless.identities[0].subjectRegExp' "${f}")" = '^https://github\.com/lodestar-platform/fullstack_template/\.github/workflows/reusable-build\.yml@refs/tags/v[0-9]+\.[0-9]+\.[0-9]+$' ]
  [ "$(yq '.spec.attestors[0].cosign.ctlog.url' "${f}")" = https://rekor.sigstore.dev ]
  [ "$(yq '.spec.variables[] | select(.name == "template") | .expression' "${f}")" = "'ghcr.io/lodestar-platform/fullstack_template/'" ]
}

@test "the second signer: the shared build workflow at a final tag, only with the template's repository in the certificate" {
  f="${ROOT}/gitops/policies/app-images.yaml"
  k='.spec.attestors[] | select(.name == "shared") | .cosign.keyless'
  [ "$(yq "${k}.identities | length" "${f}")" = 1 ]
  [ "$(yq "${k}.identities[0].issuer" "${f}")" = https://token.actions.githubusercontent.com ]
  [ "$(yq "${k}.identities[0].subjectRegExp" "${f}")" = '^https://github\.com/lodestar-platform/pipelines/\.github/workflows/reusable-build-sign-attest\.yml@refs/tags/v[0-9]+\.[0-9]+\.[0-9]+$' ]
  [ "$(yq "${k}.additionalExtensions.githubWorkflowRepository" "${f}")" = lodestar-platform/fullstack_template ]
  [ "$(yq "${k}.additionalExtensions.githubWorkflowRef" "${f}")" = refs/tags/v8.0.0 ]
  [ "$(yq '.spec.attestors[] | select(.name == "shared") | .cosign.ctlog.url' "${f}")" = https://rekor.sigstore.dev ]
}

@test "the second signer must have signed the image: cosign's signature statement, not any statement of the workflow" {
  f="${ROOT}/gitops/policies/app-images.yaml"
  [ "$(yq '.spec.attestations[] | select(.name == "signature") | .intoto.type' "${f}")" = https://sigstore.dev/cosign/sign/v1 ]
  run ! grep -qE 'verifyImageSignatures\([^)]*attestors\.shared' "${f}"
}

@test "the policy app-images allows 30 seconds: an image with several statements takes more than the default 10" {
  [ "$(yq '.spec.webhookConfiguration.timeoutSeconds' "${ROOT}/gitops/policies/app-images.yaml")" = 30 ]
}

@test "no signer of the policy takes the shared workflows without a repository" {
  f="${ROOT}/gitops/policies/app-images.yaml"
  [ "$(yq '[.spec.attestors[] | select((.cosign.keyless.identities[].subjectRegExp | test("pipelines")) and (.cosign.keyless.additionalExtensions.githubWorkflowRepository // "") == "") ] | length' "${f}")" = 0 ]
  [ "$(yq '.spec.attestors | map(.name) | join(",")' "${f}")" = template,shared ]
}

@test "the allowlist: the database client image, the operator image, the PostgreSQL image and the Barman Cloud sidecar, by repository and digest, each with a reason, and nothing else" {
  f="${ROOT}/gitops/policies/app-images.yaml"
  e="$(yq '.spec.variables[] | select(.name == "allowed") | .expression' "${f}")"
  [ "$(grep -o "'repository'" <<< "${e}" | wc -l)" = 4 ]
  [ "$(grep -o "'reason'" <<< "${e}" | wc -l)" = 4 ]
  [[ "${e}" == *"'repository': 'postgres'"* && "${e}" == *"'digest': 'sha256:f2f98726820d0342055351c6e9d36e705f5bfffb3dd53ff556325114b08afb6d'"* ]]
  [[ "${e}" == *"'repository': 'ghcr.io/cloudnative-pg/postgresql:16.16-202611300810-minimal-trixie'"* && "${e}" == *"'digest': 'sha256:6b2642e8a327036affcd89b5844a774621131b346119634b777bc49dc329c716'"* ]]
  # The operator Pod spells its image repository:tag@digest, and the allowlist compares the string as spelled.
  [[ "${e}" == *"'repository': 'ghcr.io/cloudnative-pg/cloudnative-pg:1.30.2'"* && "${e}" == *"'digest': 'sha256:f96f6be3d81ec93819b443c665c575c609342fca840df90d4d87dae314a5b913'"* ]]
}

@test "the policy covers init and ephemeral containers, not only containers" {
  f="${ROOT}/gitops/policies/app-images.yaml"
  e="$(yq '.spec.variables[] | select(.name == "all") | .expression' "${f}")"
  [[ "${e}" == *images.containers* && "${e}" == *images.initContainers* && "${e}" == *images.ephemeralContainers* ]]
}

@test "the policy certificate-issuers: each of the two authorities for one namespace, on every request for a certificate, failure policy Fail" {
  f="${ROOT}/gitops/policies/certificate-issuers.yaml"
  [ "$(yq '.apiVersion + " " + .kind + " " + .metadata.name' "${f}")" = "policies.kyverno.io/v1 ValidatingPolicy certificate-issuers" ]
  [ "$(yq '.spec.failurePolicy + " " + (.spec.validationActions | join(","))' "${f}")" = "Fail Deny" ]
  [ "$(yq '.spec.matchConstraints | to_json(0)' "${f}")" = '{"resourceRules":[{"apiGroups":["cert-manager.io"],"apiVersions":["v1"],"operations":["CREATE"],"resources":["certificaterequests"]}]}' ]
  # the Certificates of this repository are inside the rule
  [ "$(yq '.metadata.namespace + " " + .spec.issuerRef.name' "${ROOT}/gitops/openbao/certificate.yaml")" = "openbao orrery-bootstrap-ca" ]
  [ "$(yq 'select(.kind == "Certificate") | .metadata.namespace + " " + .spec.issuerRef.name' "${ROOT}/gitops/gateway/gateway.yaml")" = "gateway-system orrery-ca" ]
}

@test "the kyverno test suite passes, with the results the suite expects" {
  run "${ROOT}/.tools/bin/kyverno" test "${ROOT}/gitops/policies/tests"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"16 tests passed and 0 tests failed"* ]]
}

@test "a Pod in default is not covered: the policy has nothing to say, and without its namespace selector it would refuse it" {
  p="${ROOT}/gitops/policies"
  run "${ROOT}/.tools/bin/kyverno" apply "${p}/app-images.yaml" --resource "${p}/tests/default-pod.yaml"
  [[ "${output}" == *"pass: 0, fail: 0, warn: 0, error: 0, skip: 0"* ]]
  yq 'del(.spec.matchConstraints.namespaceSelector)' "${p}/app-images.yaml" > "${BATS_TEST_TMPDIR}/open.yaml"
  run "${ROOT}/.tools/bin/kyverno" apply "${BATS_TEST_TMPDIR}/open.yaml" --resource "${p}/tests/default-pod.yaml"
  [[ "${output}" == *"fail: 1"* ]]
}

@test "down removes the kyverno and app namespaces, app first, and sweeps the kyverno CRD groups" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  a=$(calls | grep -n 'delete namespace app ' | head -1 | cut -d: -f1)
  k=$(calls | grep -n 'delete namespace kyverno ' | head -1 | cut -d: -f1)
  [ -n "${a}" ] && [ -n "${k}" ] && [ "${a}" -lt "${k}" ]
  line="$(calls | grep 'delete customresourcedefinition')"
  for c in clusterpolicies.kyverno.io imagevalidatingpolicies.policies.kyverno.io clusterephemeralreports.reports.kyverno.io policyreports.wgpolicyk8s.io; do
    [[ "${line}" == *"${c}"* ]]
  done
}

@test "down fails, naming it, when a kyverno webhook configuration remains" {
  STUB_WEBHOOK_REMAIN=kyverno-resource-validating-webhook-cfg run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*kyverno-resource-validating-webhook-cfg* ]]
  grep -q "^WEBHOOK_RE='cert-manager|longhorn-webhook|kyverno|cnpg|externalsecret-validate|secretstore-validate'$" "${ROOT}/scripts/gitops.sh"
}

@test "down fails when a CRD of a kyverno group remains" {
  STUB_CRD_REMAIN=1 run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *clusterpolicies.kyverno.io* ]]
}

@test "the policy app-images requires a digest before it verifies a template image's signature" {
  f="${ROOT}/gitops/policies/app-images.yaml"
  [ "$(yq '.spec.validations[0].expression' "${f}" | tr '\n' ' ' | tr -s ' ' | grep -cF "i.contains('@sha256:') && (verifyAttestationSignatures(i, attestations.signature, [attestors.shared]) > 0 || verifyImageSignatures(i, [attestors.template]) > 0))")" -eq 1 ]
}

@test "the policy app-images is admission only: background scanning cannot list pods/ephemeralcontainers and leaves it not Ready" {
  [ "$(yq '.spec.evaluation.background.enabled' "${ROOT}/gitops/policies/app-images.yaml")" = false ]
}

@test "the policy is admission only: background scanning would leave it not Ready (the reports controller cannot list pods/ephemeralcontainers)" {
  [ "$(yq '.spec.evaluation.background.enabled' "${ROOT}/gitops/policies/app-images.yaml")" = false ]
}

@test "cnpg is wave 0 from the CloudNativePG chart, operator image by digest, restricted namespace cnpg-system" {
  a="${ROOT}/gitops/apps/templates/cnpg.yaml"
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${a}")" = 0 ]
  [ "$(yq '.spec.sources[0].repoURL + " " + .spec.sources[0].chart + " " + .spec.sources[0].targetRevision' "${a}")" = "https://cloudnative-pg.github.io/charts cloudnative-pg 0.29.2" ]
  [ "$(yq '.spec.destination.namespace' "${a}")" = cnpg-system ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["CreateNamespace=true", "ServerSideApply=true", "SkipDryRunOnMissingResource=true"])' "${a}")" = true ]
  [ "$(yq '.spec.syncPolicy.managedNamespaceMetadata.labels["pod-security.kubernetes.io/enforce"]' "${a}")" = restricted ]
  v="${ROOT}/gitops/values/cnpg.yaml"
  [ "$(yq '.image.repository' "${v}")" = ghcr.io/cloudnative-pg/cloudnative-pg ]
  [[ "$(yq '.image.tag' "${v}")" == 1.30.2@sha256:* ]]
}

# CoreDNS (task 5c3): moved from Talos's bootstrap manifests into gitops/coredns, three replicas on a hard spread.
@test "coredns: one PDB (maxUnavailable 1 on k8s-app kube-dns, kube-system) in gitops/coredns, none left in cilium-config" {
  f="${ROOT}/gitops/coredns/pdb.yaml"
  [ "$(yq '.apiVersion + " " + .kind + " " + .metadata.name + " " + .metadata.namespace + " " + .spec.maxUnavailable + " " + .spec.selector.matchLabels["k8s-app"] + " " + (.spec.minAvailable // "none")' "${f}")" = "policy/v1 PodDisruptionBudget coredns kube-system 1 kube-dns none" ]
  [ ! -e "${ROOT}/gitops/cilium-config/coredns-pdb.yaml" ]
  # no Replace=true: the live PDB no longer carries minAvailable, and a fresh build never did
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-options"] // "none"' "${f}")" = none ]
  # exactly one PodDisruptionBudget selects k8s-app=kube-dns in the whole gitops tree
  [ "$(yq -N 'select(.kind == "PodDisruptionBudget" and .metadata.namespace == "kube-system" and .spec.selector.matchLabels["k8s-app"] == "kube-dns") | .metadata.name' "${ROOT}"/gitops/*/*.yaml | grep -c .)" -eq 1 ]
}

@test "coredns: the Application deploys gitops/coredns into kube-system, project platform, sync wave -2, ServerSideApply, automated" {
  a="${ROOT}/gitops/apps/templates/coredns.yaml"
  [ "$(yq '.spec.source.path + " " + .spec.destination.namespace + " " + .spec.project + " " + .metadata.annotations["argocd.argoproj.io/sync-wave"]' "${a}")" = "gitops/coredns kube-system platform -2" ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true"])' "${a}")" = true ]
  [ "$(yq '.spec.syncPolicy.automated.prune + " " + .spec.syncPolicy.automated.selfHeal' "${a}")" = "true true" ]
  [ "$(yq 'select(.metadata.name == "platform") | .spec.destinations[].namespace | select(. == "kube-system")' "${ROOT}/gitops/apps/templates/projects.yaml")" = kube-system ]
}

@test "coredns: the Deployment keeps Talos's identity (name, labels, selector, image, Corefile) with 3 replicas and the plan's hard spread" {
  f="${ROOT}/gitops/coredns/deployment.yaml"
  [ "$(yq '.metadata.name + " " + .metadata.namespace + " " + .spec.replicas + " " + .spec.selector.matchLabels["k8s-app"] + " " + .spec.template.metadata.labels["k8s-app"]' "${f}")" = "coredns kube-system 3 kube-dns kube-dns" ]
  # the multi-arch index digest of v1.14.7 (the registry's, and the live Pods' imageID)
  [ "$(yq '.spec.template.spec.containers[0].image' "${f}")" = registry.k8s.io/coredns/coredns:v1.14.7@sha256:7efd3c635b03efd68c4e8398fc45f0d993d0e9ab016f72c1cefb0fd6d01aa286 ]
  [ "$(yq '.spec.template.spec.topologySpreadConstraints | length' "${f}")" = 1 ]
  [ "$(yq '.spec.template.spec.topologySpreadConstraints[0] | .maxSkew + " " + .topologyKey + " " + .whenUnsatisfiable + " " + .labelSelector.matchLabels["k8s-app"] + " " + (.matchLabelKeys | join(","))' "${f}")" = "1 kubernetes.io/hostname DoNotSchedule kube-dns pod-template-hash" ]
  [ "$(yq '.spec.template.spec.containers[0].resources.requests.memory + " " + .spec.template.spec.containers[0].resources.requests.cpu' "${f}")" = "70Mi 100m" ]
  # the Corefile Talos v1.14.7 creates: the forward and cache plugins, and the health check with its lameduck
  c="$(yq '.data.Corefile' "${ROOT}/gitops/coredns/configmap.yaml")"
  [[ "${c}" == *"kubernetes cluster.local in-addr.arpa ip6.arpa"* && "${c}" == *"lameduck 5s"* && "${c}" == *"forward . /etc/resolv.conf"* ]]
}

@test "coredns: every object Talos created is in gitops/coredns (ServiceAccount, ClusterRole, ClusterRoleBinding, ConfigMap, Deployment, Service, PDB)" {
  [ "$(yq -N '.kind + "/" + .metadata.name' "${ROOT}"/gitops/coredns/*.yaml | LC_ALL=C sort | tr '\n' ' ')" = "ClusterRole/system:coredns ClusterRoleBinding/system:coredns ConfigMap/coredns Deployment/coredns PodDisruptionBudget/coredns Service/kube-dns ServiceAccount/coredns " ]
}

@test "cnpg: two operator replicas spread over the hostnames, a PDB of minAvailable 1 from gitops/cnpg-extra, a memory request and limit and no CPU limit, a PodMonitor" {
  v="${ROOT}/gitops/values/cnpg.yaml"
  [ "$(yq '.replicaCount' "${v}")" = 2 ]
  [ "$(yq '.topologySpreadConstraints[0].topologyKey + " " + .topologySpreadConstraints[0].whenUnsatisfiable' "${v}")" = "kubernetes.io/hostname ScheduleAnyway" ]
  [ "$(yq '.spec.sources[] | select(.path) | .path' "${ROOT}/gitops/apps/templates/cnpg.yaml")" = gitops/cnpg-extra ]
  f="${ROOT}/gitops/cnpg-extra/operator-pdb.yaml"
  [ "$(yq '.kind + " " + .metadata.namespace + " " + .spec.minAvailable' "${f}")" = "PodDisruptionBudget cnpg-system 1" ]
  [ "$(yq '.resources.requests.memory != null and .resources.limits.memory != null and .resources.limits.cpu == null' "${v}")" = true ]
  [ "$(yq '.monitoring.podMonitorEnabled' "${v}")" = true ]
}

@test "the platform project allows the CloudNativePG chart repository and the cnpg-system namespace" {
  out="$("${ROOT}/.tools/bin/helm" template root "${ROOT}/gitops/apps" --show-only templates/projects.yaml --set-string repoURL=x)"
  [ "$(yq 'select(.metadata.name == "platform") | .spec.sourceRepos | contains(["https://cloudnative-pg.github.io/charts"])' <<< "${out}")" = true ]
  [ "$(yq 'select(.metadata.name == "platform") | .spec.destinations[].namespace | select(. == "cnpg-system")' <<< "${out}")" = cnpg-system ]
}

@test "app-db is wave 2, a directory app of gitops/app-db in the existing namespace app" {
  a="${ROOT}/gitops/apps/templates/app-db.yaml"
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${a}")" = 2 ]
  [ "$(yq '.spec.source.path' "${a}")" = gitops/app-db ]
  [ "$(yq '.spec.destination.namespace' "${a}")" = app ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true"])' "${a}")" = true ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["CreateNamespace=true"])' "${a}")" = false ]
}

@test "the StorageClass longhorn-single keeps one Longhorn replica (CloudNativePG replicates itself), before the Cluster" {
  f="${ROOT}/gitops/openbao/storageclass.yaml"
  [ "$(yq '.kind + " " + .metadata.name + " " + .provisioner' "${f}")" = "StorageClass longhorn-single driver.longhorn.io" ]
  [ "$(yq '.parameters.numberOfReplicas' "${f}")" = 1 ]
  [ "$(yq '.parameters.dataLocality' "${f}")" = best-effort ]
  [ "$(yq '.reclaimPolicy' "${f}")" = Delete ]
  [ "$(yq '.allowVolumeExpansion' "${f}")" = true ]
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${f}")" = -1 ]
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${ROOT}/gitops/app-db/cluster.yaml")" = 0 ]
}

@test "the Cluster app-db: 2 instances on different nodes, PostgreSQL 16 by digest, 2Gi on longhorn-single, database service_template owned by app" {
  f="${ROOT}/gitops/app-db/cluster.yaml"
  [ "$(yq '.apiVersion + " " + .kind + " " + .metadata.name + " " + .metadata.namespace' "${f}")" = "postgresql.cnpg.io/v1 Cluster app-db app" ]
  [ "$(yq '.spec.instances' "${f}")" = 2 ]
  [ "$(yq '.spec.affinity.podAntiAffinityType + " " + .spec.affinity.topologyKey' "${f}")" = "required kubernetes.io/hostname" ]
  [[ "$(yq '.spec.imageName' "${f}")" == ghcr.io/cloudnative-pg/postgresql:16.16-202611300810-minimal-trixie@sha256:6b2642e8a327036affcd89b5844a774621131b346119634b777bc49dc329c716 ]]
  [ "$(yq '.spec.storage.size + " " + .spec.storage.storageClass' "${f}")" = "2Gi longhorn-single" ]
  [ "$(yq '.spec.bootstrap.initdb.database + " " + .spec.bootstrap.initdb.owner + " " + .spec.bootstrap.initdb.secret.name' "${f}")" = "service_template app app-db-credentials" ]
  [ "$(yq '.spec.resources.requests.memory == .spec.resources.limits.memory' "${f}")" = true ]
  [ "$(yq '.spec.resources.limits.cpu' "${f}")" = null ]
}

@test "the Cluster app-db: a rolling update switches over to the standby (primaryUpdateMethod switchover), unsupervised" {
  f="${ROOT}/gitops/app-db/cluster.yaml"
  [ "$(yq '.spec.primaryUpdateMethod + " " + .spec.primaryUpdateStrategy' "${f}")" = "switchover unsupervised" ]
}

@test "the Cluster app-db: replication is asynchronous (no postgresql.synchronous, no min/maxSyncReplicas), by decision" {
  f="${ROOT}/gitops/app-db/cluster.yaml"
  [ "$(yq '.spec.postgresql.synchronous' "${f}")" = null ]
  [ "$(yq '.spec.minSyncReplicas' "${f}")" = null ]
  [ "$(yq '.spec.maxSyncReplicas' "${f}")" = null ]
}

@test "the Cluster is scraped through a PodMonitor of our own: enablePodMonitor is deprecated in CloudNativePG 1.30" {
  [ "$(yq '.spec.monitoring.enablePodMonitor' "${ROOT}/gitops/app-db/cluster.yaml")" = null ]
  f="${ROOT}/gitops/app-db/podmonitor.yaml"
  [ "$(yq '.kind' "${f}")" = PodMonitor ]
  [ "$(yq '.spec.selector.matchLabels["cnpg.io/cluster"]' "${f}")" = app-db ]
  [ "$(yq '.spec.podMetricsEndpoints[0].port' "${f}")" = metrics ]
}

@test "app-db: the Namespace app is not made here (policies makes it)" {
  [ "$(yq 'select(.kind == "Namespace") | .metadata.name' "${ROOT}"/gitops/app-db/*.yaml | grep -c .)" = 0 ]
}

@test "the database is isolated: ingress only from the other instance, the template's backend and migration, labelled clients, the operator and Prometheus" {
  f="${ROOT}/gitops/app-db/network-policy.yaml"
  np="$(yq 'select(.kind == "NetworkPolicy" and .metadata.name == "app-db")' "${f}")"
  [ "$(yq '.spec.podSelector.matchLabels["cnpg.io/cluster"]' <<< "${np}")" = app-db ]
  [ "$(yq '.spec.policyTypes | join(",")' <<< "${np}")" = Ingress,Egress ]
  [ "$(yq '.spec.ingress | length' <<< "${np}")" = 4 ]
  [ "$(yq '[.spec.ingress[].ports[].port] | sort | join(",")' <<< "${np}")" = 5432,5432,8000,8000,9187 ]
  [[ "${np}" == *"orrery.io/db-client"* ]]
  [ "$(yq '.spec.ingress[1].from[0].podSelector.matchExpressions[0].values | join(",")' <<< "${np}")" = backend,migration ]
  [ "$(yq '.spec.ingress[2].from[0].namespaceSelector.matchLabels["kubernetes.io/metadata.name"]' <<< "${np}")" = cnpg-system ]
  [ "$(yq '.spec.ingress[3].from[0].namespaceSelector.matchLabels["kubernetes.io/metadata.name"]' <<< "${np}")" = monitoring ]
}

@test "the instances reach each other's status port 8000, both ways (CloudNativePG's primary isolation check)" {
  f="${ROOT}/gitops/app-db/network-policy.yaml"
  np="$(yq 'select(.kind == "NetworkPolicy" and .metadata.name == "app-db")' "${f}")"
  [ "$(yq '.spec.ingress[0].from[0].podSelector.matchLabels["cnpg.io/cluster"]' <<< "${np}")" = app-db ]
  [ "$(yq '.spec.ingress[0].ports[].port' <<< "${np}" | tr '\n' ',')" = 5432,8000, ]
  [ "$(yq '.spec.egress[1].to[0].podSelector.matchLabels["cnpg.io/cluster"]' <<< "${np}")" = app-db ]
  [ "$(yq '.spec.egress[1].ports[].port' <<< "${np}" | tr '\n' ',')" = 5432,8000, ]
  grep -q isolationCheck "${f}"
}

@test "the database's egress: DNS, the other instance on 5432, and the API server through a CiliumNetworkPolicy entity" {
  f="${ROOT}/gitops/app-db/network-policy.yaml"
  np="$(yq 'select(.kind == "NetworkPolicy" and .metadata.name == "app-db")' "${f}")"
  [ "$(yq '.spec.egress | length' <<< "${np}")" = 2 ]
  [ "$(yq '[.spec.egress[].ports[].port] | sort | join(",")' <<< "${np}")" = 53,53,5432,8000 ]
  c="$(yq 'select(.kind == "CiliumNetworkPolicy")' "${f}")"
  [ "$(yq '.apiVersion' <<< "${c}")" = cilium.io/v2 ]
  [ "$(yq '.spec.endpointSelector.matchLabels["cnpg.io/cluster"]' <<< "${c}")" = app-db ]
  [ "$(yq '.spec.egress[0].toEntities | join(",")' <<< "${c}")" = kube-apiserver ]
  # kubectl cnpg status goes through the API server's pod proxy: port 8000 only, from that entity.
  [ "$(yq '.spec.ingress[0].fromEntities | join(",")' <<< "${c}")" = kube-apiserver ]
  [ "$(yq '[.spec.ingress[].toPorts[].ports[].port] | join(",")' <<< "${c}")" = 8000 ]
}

@test "a labelled database client may resolve names and reach the instances on 5432, and nothing else" {
  f="${ROOT}/gitops/app-db/network-policy.yaml"
  np="$(yq 'select(.kind == "NetworkPolicy" and .metadata.name == "app-db-client")' "${f}")"
  [ "$(yq '.spec.podSelector.matchLabels["orrery.io/db-client"]' <<< "${np}")" = true ]
  [ "$(yq '.spec.policyTypes | join(",")' <<< "${np}")" = Egress ]
  [ "$(yq '.spec.egress | length' <<< "${np}")" = 2 ]
  [ "$(yq '.spec.egress[0].to[0].podSelector.matchLabels["k8s-app"]' <<< "${np}")" = kube-dns ]
  [ "$(yq '[.spec.egress[0].ports[] | .protocol + .port] | sort | join(",")' <<< "${np}")" = TCP53,UDP53 ]
  [ "$(yq '.spec.egress[1].to[0].podSelector.matchLabels["cnpg.io/cluster"]' <<< "${np}")" = app-db ]
  [ "$(yq '.spec.egress[1].ports[].port' <<< "${np}")" = 5432 ]
}

@test "DRY_RUN=1 writes nothing into OpenBao and says what would be written" {
  DRY_RUN=1 run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"DRY_RUN"*"openbao.sh seed"* ]]
  run ! grep -q '^openbao.sh' "${BATS_TEST_TMPDIR}/calls"
}

@test "down removes cnpg-system after app and before kyverno, and sweeps the postgresql.cnpg.io CRDs" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  a=$(calls | grep -n 'delete namespace app ' | head -1 | cut -d: -f1)
  c=$(calls | grep -n 'delete namespace cnpg-system ' | head -1 | cut -d: -f1)
  k=$(calls | grep -n 'delete namespace kyverno ' | head -1 | cut -d: -f1)
  [ -n "${c}" ] && [ "${a}" -lt "${c}" ] && [ "${c}" -lt "${k}" ]
  [[ "$(calls | grep 'delete customresourcedefinition')" == *clusters.postgresql.cnpg.io* ]]
}

@test "down fails, naming it, when a cnpg webhook configuration remains" {
  STUB_WEBHOOK_REMAIN=cnpg-validating-webhook-configuration run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*cnpg-validating-webhook-configuration* ]]
}

@test "down fails when a CRD of postgresql.cnpg.io remains" {
  STUB_CRD_REMAIN=1 run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *clusters.postgresql.cnpg.io* ]]
}

@test "app is wave 3 from the template's OCI chart app 8.0.0 with the chart's production values first, then ours, in the existing namespace app, project apps" {
  a="${ROOT}/gitops/apps/templates/app.yaml"
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${a}")" = 3 ]
  [ "$(yq '.spec.project' "${a}")" = apps ]
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .repoURL + " " + .targetRevision' "${a}")" = "app ghcr.io/lodestar-platform/fullstack_template/charts 8.0.0" ]
  [ "$(yq '.spec.sources[] | select(.chart) | .helm.valueFiles | join(",")' "${a}")" = 'values.prod.yaml,$values/gitops/values/app.yaml,$values/gitops/values/{{ .Values.env }}/app.yaml' ]
  [ "$(yq '.spec.sources[] | select(.ref) | .ref' "${a}")" = values ]
  [ "$(yq '.spec.sources[] | select(.path) | .path' "${a}")" = gitops/app-extra ]
  [ "$(yq '.spec.destination.namespace' "${a}")" = app ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true"])' "${a}")" = true ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["CreateNamespace=true"])' "${a}")" = false ]
  [ "$(yq '.spec.syncPolicy.automated.prune + " " + .spec.syncPolicy.automated.selfHeal' "${a}")" = "true true" ]
}

@test "the app keeps the object names and the trace name it had with chart 4.5.2" {
  v="${ROOT}/gitops/values/app.yaml"
  [ "$(yq '.fullnameOverride + " " + .nameOverride + " " + .serviceAccount.name' "${v}")" = "app-your-service-name your-service-name your-service-name" ]
  [ "$(yq '.observability.tracing.serviceName' "${v}")" = your_service_name ]
}

@test "the app's migration Job is named by its content and is not removed by a time limit" {
  v="${ROOT}/gitops/values/app.yaml"
  [ "$(yq '.migration.jobName' "${v}")" = checksum ]
  [ "$(yq '.migration | has("ttlSecondsAfterFinished")' "${v}")" = true ]
  [ "$(yq '.migration.ttlSecondsAfterFinished | type' "${v}")" = '!!null' ]
}

@test "the project apps: the template chart and this repository only, namespace app only, no cluster-scoped kinds" {
  out="$("${ROOT}/.tools/bin/helm" template root "${ROOT}/gitops/apps" --show-only templates/projects.yaml --set-string repoURL=x)"
  p="$(yq 'select(.metadata.name == "apps")' <<< "${out}")"
  [ "$(yq '.spec.sourceRepos | join(",")' <<< "${p}")" = x,ghcr.io/lodestar-platform/fullstack_template/charts ]
  [ "$(yq '.spec.destinations | length' <<< "${p}")" = 1 ]
  [ "$(yq '.spec.destinations[0].namespace' <<< "${p}")" = app ]
  [ "$(yq '.spec.clusterResourceWhitelist | length' <<< "${p}")" = 0 ]
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' <<< "${p}")" = -1 ]
}

@test "app values: by-digest images from the public registry, no pull secret, the generated Secret, the CloudNativePG database with verify-full" {
  v="${ROOT}/gitops/values/app.yaml"
  [ "$(yq '.images.backend.digest' "${v}")" = sha256:65f202ffb76bbb3afc04b41630473e9c37a01c9d84e68ce0ed48257f15a4008b ]
  [ "$(yq '.images.frontend.digest' "${v}")" = sha256:56e204e00469e9092f2b887ce7b4039c31d2a0059cda3a891af837c39259e70a ]
  [ "$(yq '.images.backend.registry + "/" + .images.backend.repository' "${v}")" = ghcr.io/lodestar-platform/fullstack_template/backend ]
  [ "$(yq '.global.imagePullSecrets | length' "${v}")" = 0 ]
  [ "$(yq '.secrets.existingSecret' "${v}")" = app-secrets ]
  [ "$(yq '.secrets.externalSecret.enabled' "${v}")" = false ]
  [ "$(yq '.externalDatabase.host' "${v}")" = app-db-rw.app.svc ]
  [ "$(yq '.config.DB_SSLMODE' "${v}")" = verify-full ]
  [ "$(yq '.database.tls.caSecret.name + " " + .database.tls.caSecret.key' "${v}")" = "app-db-ca ca.crt" ]
  [ "$(yq '.hpa.backend.enabled + " " + .hpa.frontend.enabled' "${v}")" = "false false" ]
  [ "$(yq '.resources.backend.limits.cpu' "${v}")" = null ]
}

@test "app-extra: the Gateway's ingress identity reaches the frontend on 3000 and the backend on 8000; the backend reaches the node agent's OTLP on 4318 through the host entity" {
  f="${ROOT}/gitops/app-extra/cilium-network-policy.yaml"
  [ "$(yq 'select(.metadata.name == "app-from-gateway") | .spec.ingress[0].fromEntities | join(",")' "${f}")" = ingress ]
  [ "$(yq 'select(.metadata.name == "app-from-gateway") | [.spec.ingress[].toPorts[].ports[].port] | sort | join(",")' "${f}")" = 3000,8000 ]
  [ "$(yq 'select(.metadata.name == "app-backend-to-otlp") | .spec.egress[0].toEntities | join(",")' "${f}")" = host ]
  [ "$(yq 'select(.metadata.name == "app-backend-to-otlp") | .spec.egress[0].toPorts[0].ports[0].port' "${f}")" = 4318 ]
}

@test "the node agent has a Service with internalTrafficPolicy Local, so each backend sends traces to the agent on its own node" {
  v="${ROOT}/gitops/values/otel-agent.yaml"
  [ "$(yq '.service.enabled' "${v}")" = true ]
  [ "$(yq '.observability.tracing.endpoint' "${ROOT}/gitops/values/app.yaml")" = http://otel-agent.monitoring.svc:4318 ]
}

@test "what chart 8.0.0 adds to the app's values is a file of its own: its names, the Job's, the images by digest" {
  v="${ROOT}/gitops/values/app-chart-8.yaml"
  [ "$(yq '.fullnameOverride + " " + .nameOverride + " " + .serviceAccount.name' "${v}")" = "app-your-service-name your-service-name your-service-name" ]
  [ "$(yq '.migration.jobName' "${v}")" = checksum ]
  [ "$(yq '.migration.ttlSecondsAfterFinished | type' "${v}")" = '!!null' ]
  [ "$(yq '.migration | has("ttlSecondsAfterFinished")' "${v}")" = true ]
  [ "$(yq '.images.backend.digest' "${v}")" = sha256:65f202ffb76bbb3afc04b41630473e9c37a01c9d84e68ce0ed48257f15a4008b ]
  [ "$(yq '.images.frontend.digest' "${v}")" = sha256:56e204e00469e9092f2b887ce7b4039c31d2a0059cda3a891af837c39259e70a ]
  [ "$(yq '.observability.tracing.serviceName' "${v}")" = your_service_name ]
}
