#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# The External Secrets operator in gitops/ and the readers of OpenBao for the add-ons and the app (offline). What the rendered chart
# makes of the values is checked by external_secrets_checks in scripts/check/gitops-lint.sh (make gitops-lint, needs the network);
# here its refusals are tested.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  export PATH="${PATH}:${ROOT}/.tools/bin"
  A="${ROOT}/gitops/apps/templates/external-secrets.yaml"
  V="${ROOT}/gitops/values/external-secrets.yaml"
  P="${ROOT}/gitops/external-secrets/network-policy.yaml"
}

@test "external-secrets is wave 0 from its own chart repository at 2.15.0, restricted, with its values and gitops/external-secrets, and prunes" {
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${A}")" = 0 ]
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .repoURL + " " + .targetRevision' "${A}")" = "external-secrets https://charts.external-secrets.io 2.15.0" ]
  [ "$(yq '.spec.sources[] | select(.chart) | .helm.releaseName' "${A}")" = external-secrets ]
  [ "$(yq '.spec.sources[] | select(.path) | .path' "${A}")" = gitops/external-secrets ]
  [ "$(yq '.spec.destination.namespace' "${A}")" = external-secrets ]
  [ "$(yq '.spec.syncPolicy.managedNamespaceMetadata.labels["pod-security.kubernetes.io/enforce"]' "${A}")" = restricted ]
  [ "$(yq '.spec.syncPolicy.automated | (.prune | tostring) + " " + (.selfHeal | tostring)' "${A}")" = "true true" ]
  grep -q '^https://charts.external-secrets.io external-secrets 2.15.0 [0-9a-f]\{64\}$' "${ROOT}/addons/charts.lock"
}

@test "both images are one digest of v2.15.0, and Renovate reads the values file" {
  local d k
  d="$(yq '.image.tag' "${V}")"
  [[ "${d}" =~ ^v2\.15\.0@sha256:[0-9a-f]{64}$ ]]
  [ "$(yq .webhook.image.tag "${V}")" = "${d}" ]
  re="$(jq -r '."helm-values".managerFilePatterns[] | ltrimstr("/") | rtrimstr("/")' "${ROOT}/renovate.json")"
  grep -Eq "${re}" <<<gitops/values/external-secrets.yaml
}

@test "no cluster-wide kind and no push: CRDs not installed, reconcilers off, no token right for every ServiceAccount, CRDs kept" {
  local k
  for k in createClusterExternalSecret createClusterSecretStore createClusterPushSecret createPushSecret createClusterGenerator; do
    [ "$(yq ".crds.${k}" "${V}")" = false ] || { echo "crds.${k}"; false; }
  done
  for k in processClusterExternalSecret processClusterStore processClusterPushSecret processPushSecret processClusterGenerator \
    rbac.serviceAccountTokenCreate rbac.servicebindings.create rbac.aggregateToView rbac.aggregateToEdit rbac.aggregateToAdmin \
    rbac.leaderElection.create serviceMonitor.enabled; do
    [ "$(yq ".${k}" "${V}")" = false ] || { echo "${k}"; false; }
  done
  [ "$(yq '.crds.annotations["helm.sh/resource-policy"]' "${V}")" = keep ]
}

@test "one replica each, no disruption budget, read-only root, memory requests and limits and no CPU limit" {
  local c
  for c in .replicaCount .webhook.replicaCount; do [ "$(yq "${c}" "${V}")" = 1 ]; done
  [ "$(yq '[.. | select(tag == "!!map" and has("podDisruptionBudget")) | .podDisruptionBudget.enabled | select(. == true)] | length' "${V}")" = 0 ]
  for c in .resources .webhook.resources; do
    [[ "$(yq "${c} | [.requests.cpu, .requests.memory, .limits.memory, .limits.cpu // \"none\"] | join(\" \")" "${V}")" =~ ^[0-9]+m\ [0-9]+Mi\ [0-9]+Mi\ none$ ]] || { echo "${c}"; false; }
  done
  for c in .securityContext .webhook.securityContext; do
    [ "$(yq "${c}.readOnlyRootFilesystem != false" "${V}")" = true ]
  done
}

@test "cert-manager issues the webhook's certificate from a self-signed issuer of the namespace, and there is no certificate controller" {
  [ "$(yq '.certController.create' "${V}")" = false ]
  [ "$(yq '.webhook.certManager.enabled' "${V}")" = true ]
  [ "$(yq '.webhook.certManager.cert.issuerRef | .group + " " + .kind + " " + .name' "${V}")" = "cert-manager.io Issuer external-secrets-selfsigned" ]
  i="${ROOT}/gitops/external-secrets/issuer.yaml"
  [ "$(yq '.kind + " " + .metadata.namespace + " " + .metadata.name + " " + (.spec | keys | join(","))' "${i}")" = "Issuer external-secrets external-secrets-selfsigned selfSigned" ]
  # the Issuer and the Certificate may come before cert-manager's CRDs and webhook: the sync goes on and retries
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["SkipDryRunOnMissingResource=true"])' "${A}")" = true ]
  [ "$(yq '.spec.syncPolicy.retry.limit' "${A}")" = 10 ]
}

@test "default deny, and each peer exactly: the controller to the API server, DNS and OpenBao; the webhook from the API server only" {
  [ "$(yq 'select(.kind == "NetworkPolicy" and .metadata.name == "default-deny") | (.spec.podSelector | length | tostring) + " " + (.spec.policyTypes | join(",")) + " " + (.spec | keys | join(","))' "${P}")" = "0 Ingress,Egress podSelector,policyTypes" ]
  # one line per rule of every policy: name, direction, ports, peers
  got="$(yq -o=json '.' "${P}" | jq -r '
    def peers($l): [$l[] | if type == "string" then . else
      ((.namespaceSelector.matchLabels["kubernetes.io/metadata.name"] // "own") + "/" + (.podSelector.matchLabels | to_entries | map(.value) | join("+"))) end] | join(" ");
    .metadata.name as $n |
    ((.spec.ingress // [])[] | "\($n) in \([(.ports // .toPorts[].ports)[].port | tostring] | join(",")) \(peers(.from // .fromEntities))"),
    ((.spec.egress // [])[] | "\($n) out \([(.ports // [.toPorts[]?.ports[]] )[]?.port | tostring] | join(",")) \(peers(.to // .toEntities))")' | LC_ALL=C sort)"
  want="$(LC_ALL=C sort <<'EOS'
apiserver out  kube-apiserver
controller out 53,53 kube-system/kube-dns
controller out 8200 openbao/openbao+openbao
controller-metrics in 8080 monitoring/prometheus
webhook-apiserver in 10250 kube-apiserver
EOS
)"
  [ "${got}" = "${want}" ] || { echo "${got}"; false; }
  [ "$(yq 'select(.metadata.name == "apiserver") | .spec.endpointSelector.matchExpressions[0] | .key + " " + (.values | join(","))' "${P}")" = "app.kubernetes.io/name external-secrets,external-secrets-webhook" ]
  [ "$(yq 'select(.metadata.name == "webhook-apiserver") | .spec.endpointSelector.matchLabels["app.kubernetes.io/name"]' "${P}")" = external-secrets-webhook ]
  # OpenBao's own policy admits the controller already: the labels it selects are the chart's
  [ "$(yq 'select(.metadata.name == "controller") | .spec.podSelector.matchLabels["app.kubernetes.io/name"]' "${P}")" = external-secrets ]
}

@test "the controller's metrics are scraped with the object's namespace kept, and nothing of the webhook is" {
  f="${ROOT}/gitops/monitors/external-secrets.yaml"
  [ "$(yq '.kind + " " + .metadata.namespace + " " + .spec.jobLabel' "${f}")" = "PodMonitor monitoring app.kubernetes.io/name" ]
  [ "$(yq '.spec.namespaceSelector.matchNames | join(",")' "${f}")" = external-secrets ]
  [ "$(yq '.spec.selector.matchLabels["app.kubernetes.io/name"]' "${f}")" = external-secrets ]
  [ "$(yq '.spec.podMetricsEndpoints[] | .port + " " + (.honorLabels | tostring)' "${f}")" = "metrics true" ]
}

# reader NAMESPACE FILE QUERY: the objects of the reader in that namespace, from the manifests QUERY selects in FILE.
reader() {
  local objects account='[false]'
  # the ServiceAccounts of monitoring and velero are the chart secret-store's (gitops-lint reads them in the render), so none is in git
  [[ "$1" != monitoring && "$1" != velero ]] || account='[]'
  objects="$(yq -o=json "$3" "$2" | jq -s --arg ns "$1" 'flatten | map(select(.metadata.namespace == $ns))')"
  [ "$(jq -c '[.[] | select(.kind == "ServiceAccount" and .metadata.name == "external-secrets") | .automountServiceAccountToken]' <<<"${objects}")" = "${account}" ] || { echo "$1: ServiceAccount"; return 1; }
  [ "$(jq -cS '[.[] | select(.kind == "Role" and .metadata.name == "external-secrets-token") | .rules[]]' <<<"${objects}")" = \
    '[{"apiGroups":[""],"resourceNames":["external-secrets"],"resources":["serviceaccounts/token"],"verbs":["create"]}]' ] || { echo "$1: Role"; return 1; }
  [ "$(jq -c '[.[] | select(.kind == "RoleBinding" and .metadata.name == "external-secrets-token") | [.roleRef.kind, .roleRef.name, (.subjects[] | .kind, .name, .namespace)]]' <<<"${objects}")" = \
    '[["Role","external-secrets-token","ServiceAccount","external-secrets","external-secrets"]]' ] || { echo "$1: RoleBinding"; return 1; }
}

@test "each reader namespace has its ServiceAccount without a mounted token, and the controller may make tokens for that one only" {
  reader monitoring "${ROOT}/gitops/values/monitoring.yaml" '.extraManifests[]'
  reader velero "${ROOT}/gitops/values/velero.yaml" '.extraObjects[]'
  reader app "${ROOT}/gitops/app-db/openbao-reader.yaml" '.'
}

@test "the platform project allows the chart repository and the namespace" {
  out="$(helm template root "${ROOT}/gitops/apps" --show-only templates/projects.yaml --set-string repoURL=x)"
  [ "$(yq 'select(.metadata.name == "platform") | .spec.sourceRepos | contains(["https://charts.external-secrets.io"])' <<<"${out}")" = true ]
  [ "$(yq 'select(.metadata.name == "platform") | .spec.destinations[].namespace | select(. == "external-secrets")' <<<"${out}")" = external-secrets ]
}

# checks FILE: the external_secrets_checks function of gitops-lint.sh over FILE.
checks() {
  {
    printf '#!/bin/bash\nsource "%s/scripts/lib/common.sh"\n' "${ROOT}"
    sed -n '/^external_secrets_checks() {/,/^}/p' "${ROOT}/scripts/check/gitops-lint.sh"
    printf 'external_secrets_checks "$1"\nsummary\n'
  } >"${BATS_TEST_TMPDIR}/c.sh"
  run bash "${BATS_TEST_TMPDIR}/c.sh" "$1"
}

@test "the rendered checks fail, each by name, on a render with a cluster store, wide rights, a tag and an open Pod" {
  cat >"${BATS_TEST_TMPDIR}/bad.yaml" <<'EOS'
apiVersion: apps/v1
kind: Deployment
metadata: {name: external-secrets, namespace: external-secrets}
spec:
  replicas: 2
  template:
    spec:
      containers: [{name: c, image: ghcr.io/external-secrets/external-secrets:v2.15.0, args: []}]
---
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: clustersecretstores.external-secrets.io}
---
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: externalsecrets.external-secrets.io}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: external-secrets-other, labels: {rbac.authorization.k8s.io/aggregate-to-view: "true"}}
rules:
  - {apiGroups: [""], resources: [secrets, serviceaccounts/token], verbs: [get, create]}
  - {apiGroups: [external-secrets.io], resources: [clustersecretstores], verbs: [get]}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: {name: external-secrets, namespace: external-secrets}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: external-secrets-controller}
rules:
  - {apiGroups: [""], resources: [secrets], verbs: [get, list, watch, create, update, delete, patch, deletecollection]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: external-secrets-star, namespace: external-secrets}
rules:
  - {apiGroups: [""], resources: ["*"], verbs: [get]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: external-secrets-verbs}
rules:
  - {apiGroups: [""], resources: [configmaps], verbs: ["*"]}
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingWebhookConfiguration
metadata: {name: secretstore-validate}
EOS
  checks "${BATS_TEST_TMPDIR}/bad.yaml"
  [ "${status}" -eq 1 ]
  for t in "two Deployments" "a star in external-secrets-star" "a star in external-secrets-verbs" "verbs on secrets" "webhook's certificate" "CA from cert-manager" replicas digest restricted read-only reconciler "clustersecretstores.external-secrets.io" "helm.sh/resource-policy" "token" "cluster-wide kinds" aggregate "disruption budget"; do
    [[ "${output}" == *"${t}"* ]] || { echo "no line for ${t}: ${output}"; false; }
  done
}
