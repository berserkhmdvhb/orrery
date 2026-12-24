#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# OpenBao in gitops/: the Application, the chart values and the plain manifests (offline). What the rendered chart makes of the values is
# checked by openbao_checks in scripts/check/gitops-lint.sh (make gitops-lint, needs the network); here its refusals are tested.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  export PATH="${PATH}:${ROOT}/.tools/bin"
  V="${ROOT}/gitops/values/openbao.yaml"
  A="${ROOT}/gitops/apps/templates/openbao.yaml"
  P="${ROOT}/gitops/openbao/network-policy.yaml"
  C="$(yq '.server.ha.raft.config' "${V}" 2>/dev/null || true)"
  I="$(yq 'select(.kind == "ConfigMap") | .data["initialize.hcl"]' "${ROOT}/gitops/openbao/initialize.yaml" 2>/dev/null || true)"
}

@test "openbao is wave 4 from chart 0.30.9 with its values and gitops/openbao, in a restricted namespace" {
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${A}")" = 4 ]
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .repoURL + " " + .targetRevision' "${A}")" = "openbao https://openbao.github.io/openbao-helm 0.30.9" ]
  [ "$(yq '.spec.sources[] | select(.path) | .path' "${A}")" = gitops/openbao ]
  [ "$(yq '.spec.destination.namespace' "${A}")" = openbao ]
  [ "$(yq '.spec.syncPolicy.managedNamespaceMetadata.labels["pod-security.kubernetes.io/enforce"]' "${A}")" = restricted ]
}

@test "three replicas, one per node, with a disruption budget of 1" {
  [ "$(yq '.server.ha.enabled' "${V}")" = true ]
  [ "$(yq '.server.ha.replicas' "${V}")" = 3 ]
  [ "$(yq '.server.ha.disruptionBudget.maxUnavailable' "${V}")" = 1 ]
  [[ "$(yq '.server.affinity' "${V}")" == *requiredDuringScheduling*kubernetes.io/hostname* ]]
}

@test "no Ingress, no route, no injector, ui = false" {
  for k in .server.ingress.enabled .server.route.enabled .ui.enabled .injector.enabled .server.networkPolicy.enabled; do
    [ "$(yq "${k}" "${V}")" = false ] || {
      echo "${k}"
      false
    }
  done
  grep -qx 'ui = false' <<<"${C}"
}

@test "the image has a digest, and the requests and limit are the trial's" {
  [[ "$(yq '.server.image.tag' "${V}")" =~ ^2\.7\.4@sha256:[0-9a-f]{64}$ ]]
  [ "$(yq '.server.resources | .requests.cpu + " " + .requests.memory + " " + .limits.memory + " " + (.limits.cpu // "none")' "${V}")" = "50m 128Mi 256Mi none" ]
}

@test "TLS on every listener, no tls_disable, and the replicas join over https with the CA" {
  [ "$(yq '.global.tlsDisable' "${V}")" = false ]
  run ! grep -q 'tls_disable *=' <<<"${C}"
  [ "$(grep -c '^listener ' <<<"${C}")" = 1 ]
  grep -q 'tls_cert_file' <<<"${C}"
  [ "$(grep -c 'leader_api_addr *= "https://openbao-[012].openbao-internal:8200"' <<<"${C}")" = 3 ]
  [ "$(grep -c 'leader_ca_cert_file' <<<"${C}")" = 3 ]
  f="${ROOT}/gitops/openbao/certificate.yaml"
  [ "$(yq '.spec.issuerRef.name + " " + .spec.issuerRef.kind' "${f}")" = "orrery-ca ClusterIssuer" ]
  for n in openbao.openbao.svc openbao-0.openbao-internal openbao-1.openbao-internal openbao-2.openbao-internal; do
    N="${n}" yq -e '.spec.dnsNames[] | select(. == strenv(N))' "${f}" >/dev/null || {
      echo "${n}"
      false
    }
  done
  [ "$(yq '.spec.ipAddresses[0]' "${f}")" = 127.0.0.1 ]
}

@test "the configuration has one audit device to standard output and no development mode" {
  [ "$(grep -c '^audit ' <<<"${C}")" = 1 ]
  grep -A3 '^audit "file" "stdout"' <<<"${C}" | grep -q 'file_path = "stdout"'
  [ "$(yq '.server.dev.enabled // false' "${V}")" = false ]
  grep -q '^seal "static"' <<<"${C}"
}

@test "the first start sets up two engines, the Kubernetes login and only the admin's policy and role" {
  for p in sys/mounts/apps sys/mounts/platform sys/auth/kubernetes sys/policies/acl/bao-admin auth/kubernetes/role/bao-admin; do
    grep -q "path = \"${p}\"" <<<"${I}" || {
      echo "${p}"
      false
    }
  done
  [ "$(grep -c 'path = "auth/kubernetes/role/' <<<"${I}")" = 1 ]
  [ "$(grep -c 'path = "sys/policies/' <<<"${I}")" = 1 ]
  grep -q 'token_ttl *= "1h"' <<<"${I}"
  grep -q 'audience *= "openbao"' <<<"${I}"
  [ "$(yq 'select(.kind == "ServiceAccount") | .metadata.name' "${ROOT}/gitops/openbao/serviceaccounts.yaml" | grep -v '^---$' | tr '\n' ' ')" = "bao-admin bao-config bao-snapshot " ]
}

# first_start HOSTNAME PEER_ANSWER: the init container's script with a stub bao; prints what OpenBao will read.
first_start() {
  mkdir -p "${BATS_TEST_TMPDIR}/bin" "${BATS_TEST_TMPDIR}/tmp" "${BATS_TEST_TMPDIR}/initialize"
  printf '%s\n' "$2" >"${BATS_TEST_TMPDIR}/answer"
  printf '#!/bin/sh\ncat "%s"\n' "${BATS_TEST_TMPDIR}/answer" >"${BATS_TEST_TMPDIR}/bin/bao"
  printf '#!/bin/sh\necho %s\n' "$1" >"${BATS_TEST_TMPDIR}/bin/hostname"
  chmod +x "${BATS_TEST_TMPDIR}/bin/"*
  echo 'initialize "setup" {}' >"${BATS_TEST_TMPDIR}/initialize/initialize.hcl"
  yq '.server.extraInitContainers[] | select(.name == "first-start") | .args[0]' "${V}" |
    sed -e "s|/tmp/|${BATS_TEST_TMPDIR}/tmp/|g" -e "s|/openbao/userconfig/openbao-initialize/|${BATS_TEST_TMPDIR}/initialize/|g" >"${BATS_TEST_TMPDIR}/first.sh"
  PATH="${BATS_TEST_TMPDIR}/bin:${PATH}" sh -eu "${BATS_TEST_TMPDIR}/first.sh" >/dev/null
  cat "${BATS_TEST_TMPDIR}/tmp/initialize.hcl"
}

@test "only openbao-0 may initialize a store, and not while a peer holds one" {
  run ! grep -q '^initialize ' <<<"${C}"
  [ "$(yq '.server.extraArgs' "${V}")" = -config=/tmp/initialize.hcl ]
  [[ "$(first_start openbao-0 '')" == 'initialize "setup"'* ]]
  [[ "$(first_start openbao-1 '')" != *'initialize "setup"'* ]]
  [[ "$(first_start openbao-2 '')" != *'initialize "setup"'* ]]
  [[ "$(first_start openbao-0 '{"initialized": true}')" != *'initialize "setup"'* ]]
}

@test "the NetworkPolicy admits exactly External Secrets, the two jobs, cert-manager and monitoring" {
  q='select(.kind == "NetworkPolicy")'
  [ "$(yq "${q} | .spec.policyTypes | join(\",\")" "${P}")" = Ingress,Egress ]
  # one line per source: ports, namespace and pod labels
  got="$(yq -o=json "${q} | .spec.ingress" "${P}" | jq -r '.[] | ([.ports[].port] | join(",")) as $p | .from[] |
    "\($p) \(.namespaceSelector.matchLabels["kubernetes.io/metadata.name"] // "openbao") \(.podSelector.matchLabels["app.kubernetes.io/name"])"' | sort)"
  want="$(printf '%s\n' '8200 cert-manager cert-manager' '8200 external-secrets external-secrets' '8200 monitoring prometheus' \
    '8200 openbao bao-config' '8200 openbao bao-snapshot' '8200,8201 openbao openbao' | sort)"
  [ "${got}" = "${want}" ] || {
    echo "${got}"
    false
  }
  [ "$(yq -o=json "${q} | .spec.egress" "${P}" | jq -r '[.[].ports[].port] | sort | join(" ")')" = "53 53 8200 8201" ]
  [ "$(yq 'select(.kind == "CiliumNetworkPolicy") | .spec.egress[0].toEntities | join(",")' "${P}")" = kube-apiserver ]
}

@test "a certificate renewal reloads OpenBao without a restart: a restricted sidecar sends it SIGHUP" {
  [ "$(yq '.server.shareProcessNamespace' "${V}")" = true ]
  r='.server.extraContainers[] | select(.name == "reload-certificate")'
  [[ "$(yq "${r} | .image" "${V}")" == *:"$(yq '.server.image.tag' "${V}")" ]]
  [[ "$(yq "${r} | .args[0]" "${V}")" == *"kill -HUP"* ]]
  [ "$(yq "${r} | .securityContext | (.allowPrivilegeEscalation | tostring) + \" \" + .capabilities.drop[0] + \" \" + (.readOnlyRootFilesystem | tostring)" "${V}")" = "false ALL true" ]
}

@test "the volumes go with the StatefulSet, so gitops down leaves none" {
  [ "$(yq '.server.persistentVolumeClaimRetentionPolicy.whenDeleted' "${V}")" = Delete ]
  [ "$(yq '.server.dataStorage.storageClass' "${V}")" = longhorn-single ]
}

# checks FILE: the openbao_checks function of gitops-lint.sh over FILE.
checks() {
  {
    printf '#!/bin/bash\nsource "%s/scripts/lib/common.sh"\n' "${ROOT}"
    sed -n '/^openbao_checks() {/,/^}/p' "${ROOT}/scripts/check/gitops-lint.sh"
    printf 'openbao_checks "$1"\nsummary\n'
  } >"${BATS_TEST_TMPDIR}/c.sh"
  run bash "${BATS_TEST_TMPDIR}/c.sh" "$1"
}

@test "the rendered checks fail, each by name, on a render with a route, an open Pod and an image by tag" {
  cat >"${BATS_TEST_TMPDIR}/bad.yaml" <<'EOS'
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: openbao, namespace: openbao}
spec:
  replicas: 1
  template:
    spec:
      containers: [{name: openbao, image: ghcr.io/openbao/openbao:2.7.4}]
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: openbao, namespace: openbao}
EOS
  checks "${BATS_TEST_TMPDIR}/bad.yaml"
  [ "${status}" -eq 1 ]
  for t in replicas "per node" "disruption budget" Ingress digest restricted "audit device" tls; do
    [[ "${output}" == *"${t}"* ]] || {
      echo "no line for ${t}: ${output}"
      false
    }
  done
}
