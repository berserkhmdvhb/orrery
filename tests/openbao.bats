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

@test "openbao is wave 0 from chart 0.30.9 with its values and gitops/openbao, in a restricted namespace" {
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${A}")" = 0 ]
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
  # two listeners: the API and the metrics (tests/openbao-alerts.bats)
  [ "$(grep -c '^listener ' <<<"${C}")" = 2 ]
  [ "$(grep -c 'tls_cert_file' <<<"${C}")" = 2 ]
  [ "$(grep -c 'leader_api_addr *= "https://openbao-[012].openbao-internal:8200"' <<<"${C}")" = 3 ]
  [ "$(grep -c 'leader_ca_cert_file' <<<"${C}")" = 3 ]
  f="${ROOT}/gitops/openbao/certificate.yaml"
  [ "$(yq '.spec.issuerRef.name + " " + .spec.issuerRef.kind' "${f}")" = "orrery-bootstrap-ca ClusterIssuer" ]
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

@test "the first start sets up two engines, the Kubernetes login and only the admin's and the config job's policy and role" {
  for p in sys/mounts/apps sys/mounts/platform sys/auth/kubernetes sys/policies/acl/bao-admin auth/kubernetes/role/bao-admin \
    sys/policies/acl/bao-config auth/kubernetes/role/bao-config \
    sys/policies/acl/bao-config-check auth/kubernetes/role/bao-config-check; do
    grep -q "path = \"${p}\"" <<<"${I}" || {
      echo "${p}"
      false
    }
  done
  [ "$(grep -c 'path = "auth/kubernetes/role/' <<<"${I}")" = 3 ]
  [ "$(grep -c 'path = "sys/policies/' <<<"${I}")" = 3 ]
  grep -q 'token_ttl *= "1h"' <<<"${I}"
  grep -q 'audience *= "openbao"' <<<"${I}"
  [ "$(yq 'select(.kind == "ServiceAccount") | .metadata.name' "${ROOT}/gitops/openbao/serviceaccounts.yaml" | grep -v '^---$' | tr '\n' ' ')" = "bao-admin bao-config bao-config-check bao-snapshot " ]
}

# first_start HOSTNAME: the init container's script with a stub bao, sleep and hostname. A peer's answer in round N is the file
# answer-<peer>-N, else answer-<peer>, else silence. The stub sleep ends the script after 3 rounds (ROUNDS), so a wait is bounded.
first_start() {
  W="${BATS_TEST_TMPDIR}"
  mkdir -p "${W}/bin" "${W}/tmp" "${W}/initialize" "${W}/data"
  : >"${W}/rounds"
  cat >"${W}/bin/bao" <<EOS
#!/bin/sh
peer=\${BAO_ADDR#https://}
peer=\${peer%%.*}
n=\$(( \$(wc -l <"${W}/rounds") + 1 ))
for f in "${W}/answer-\$peer-\$n" "${W}/answer-\$peer"; do
  [ -f "\$f" ] && { cat "\$f"; exit 2; }
done
exit 1
EOS
  printf '#!/bin/sh\necho "$1" >>"%s/rounds"\n[ "$(wc -l <"%s/rounds")" -lt "${ROUNDS:-3}" ]\n' "${W}" "${W}" >"${W}/bin/sleep"
  printf '#!/bin/sh\necho %s\n' "$1" >"${W}/bin/hostname"
  chmod +x "${W}/bin/"*
  echo 'initialize "setup" {}' >"${W}/initialize/initialize.hcl"
  yq '.server.extraInitContainers[] | select(.name == "first-start") | .args[0]' "${V}" |
    sed -e "s|/tmp/|${W}/tmp/|g" -e "s|/openbao/userconfig/openbao-initialize/|${W}/initialize/|g" >"${W}/first.sh"
  run env PATH="${W}/bin:${PATH}" FIRST_START_DATA="${W}/data" timeout 60 sh -eu "${W}/first.sh"
}
# block: did the script give OpenBao the initialize block?
block() { grep -q '^initialize ' "${BATS_TEST_TMPDIR}/tmp/initialize.hcl"; }
says() { printf '{\n  "type": "static",\n  "initialized": %s,\n  "sealed": true\n}\n' "$2" >"${BATS_TEST_TMPDIR}/answer-$1"; }

@test "the initialize block is not in the configuration every replica reads" {
  run ! grep -q '^initialize ' <<<"${C}"
  [ "$(yq '.server.extraArgs' "${V}")" = -config=/tmp/initialize.hcl ]
  [ "$(yq '.server.extraInitContainers[] | select(.name == "first-start") | .volumeMounts[] | select(.name == "data") | .mountPath + " " + (.readOnly | tostring)' "${V}")" = "/openbao/data true" ]
}

@test "first start: both peers say they hold no store, so openbao-0 gets the block" {
  says openbao-1 false
  says openbao-2 false
  first_start openbao-0
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  block
}

@test "first start: one peer holds a store, so openbao-0 gets no block" {
  says openbao-2 true
  first_start openbao-0
  [ "${status}" -eq 0 ]
  run ! block
}

@test "first start: one peer is silent and the volume is empty, so openbao-0 makes nothing and waits" {
  says openbao-1 false
  first_start openbao-0
  [ "${status}" -ne 0 ] # ended by the stub sleep, still waiting
  [[ "${output}" == *"waiting for openbao-2"* ]]
  [ "$(wc -l <"${BATS_TEST_TMPDIR}/rounds")" -eq 3 ]
  run ! block
}

@test "first start: all peers silent and a vault.db on the volume, so openbao-0 starts without the block" {
  mkdir -p "${BATS_TEST_TMPDIR}/data"
  : >"${BATS_TEST_TMPDIR}/data/vault.db"
  first_start openbao-0
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ ! -s "${BATS_TEST_TMPDIR}/rounds" ]
  run ! block
}

@test "first start: the peers answer only in the second round, then openbao-0 gets the block" {
  says openbao-1 false
  says openbao-2 false
  mv "${BATS_TEST_TMPDIR}/answer-openbao-1" "${BATS_TEST_TMPDIR}/answer-openbao-1-2"
  mv "${BATS_TEST_TMPDIR}/answer-openbao-2" "${BATS_TEST_TMPDIR}/answer-openbao-2-2"
  first_start openbao-0
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(wc -l <"${BATS_TEST_TMPDIR}/rounds")" -eq 1 ]
  block
}

@test "first start: openbao-1 and openbao-2 never get the block, and do not wait" {
  says openbao-1 false
  says openbao-2 false
  for h in openbao-1 openbao-2; do
    first_start "${h}"
    [ "${status}" -eq 0 ]
    run ! block
  done
}

@test "the replicas start together, so openbao-1 and -2 can answer openbao-0" {
  [ "$(yq '.server.podManagementPolicy' "${V}")" = Parallel ]
}

@test "the NetworkPolicy admits exactly External Secrets, the two jobs, cert-manager and monitoring" {
  q='select(.kind == "NetworkPolicy")'
  [ "$(yq "${q} | .spec.policyTypes | join(\",\")" "${P}")" = Ingress,Egress ]
  # one line per source: ports, namespace and pod labels
  got="$(yq -o=json "${q} | .spec.ingress" "${P}" | jq -r '.[] | ([.ports[].port] | join(",")) as $p | .from[] |
    "\($p) \(.namespaceSelector.matchLabels["kubernetes.io/metadata.name"] // "openbao") \(.podSelector.matchLabels["app.kubernetes.io/name"])"' | sort)"
  want="$(printf '%s\n' '8200 cert-manager cert-manager' '8200 external-secrets external-secrets' '8200 monitoring prometheus' \
    '8200 openbao bao-config' '8200 openbao bao-snapshot' '8200,8201 openbao openbao' '8202 monitoring prometheus' | sort)"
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
---
apiVersion: v1
kind: ConfigMap
metadata: {name: openbao-config, namespace: openbao}
data:
  extraconfig-from-values.hcl: |
    initialize "setup" {}
EOS
  checks "${BATS_TEST_TMPDIR}/bad.yaml"
  [ "${status}" -eq 1 ]
  for t in replicas "per node" "disruption budget" Ingress digest restricted "audit device" tls "initialize: every replica" Parallel first-start "read-only"; do
    [[ "${output}" == *"${t}"* ]] || {
      echo "no line for ${t}: ${output}"
      false
    }
  done
}

@test "one OpenBao version everywhere, and Renovate reads every file that names it" {
  local f re files
  files="$(cd "${ROOT}" && git grep -lE 'openbao/openbao:[0-9]|openbao-plugin-kms-gcp:v|^    tag: "[0-9.]+@sha256' -- gitops | grep openbao)"
  [ "$(grep -c . <<<"${files}")" -ge 5 ]
  [ "$(cd "${ROOT}" && xargs grep -hoE '(openbao/openbao:|^    tag: ")[0-9.]+@sha256:[0-9a-f]{64}' <<<"${files}" | grep -oE '[0-9.]+@.*' | sort -u | wc -l)" -eq 1 ]
  re="$(yq -p json '[.kubernetes, .helm-values, .customManagers[]] | .[].managerFilePatterns[]' "${ROOT}/renovate.json" | sed -E 's|^/(.*)/$|\1|')"
  while IFS= read -r f; do
    grep -qE "${re}" <<<"${f}" || { echo "Renovate does not read ${f}"; false; }
  done <<<"${files}"
}
