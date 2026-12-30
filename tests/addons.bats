#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  ADDONS_ROOT="${BATS_TEST_TMPDIR}/repo"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  mkdir -p "${ADDONS_ROOT}/addons/cilium"
  cat > "${ADDONS_ROOT}/addons/cilium/Chart.yaml" <<'YAML'
apiVersion: v2
name: cilium-render
version: 0.0.0
dependencies:
  - name: cilium
    version: 1.2.3
    repository: https://helm.example.test
YAML
  SUM="$(printf '%s' chart-bytes | sha256sum | cut -d' ' -f1)"
  LOCK="${ADDONS_ROOT}/addons/charts.lock"
}

@test "verify passes when the lock matches" {
  printf '# a comment\nhttps://helm.example.test cilium 1.2.3 %s\n' "${SUM}" > "${LOCK}"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 0 ]
}

@test "verify fails naming the chart when the sha256 differs" {
  printf 'https://helm.example.test cilium 1.2.3 %s\n' "$(printf 'x%.0s' {1..64})" > "${LOCK}"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 1 ]
  [[ "${output}" == *cilium* ]]
}

@test "verify fails when a chart has no lock line" {
  : > "${LOCK}"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 1 ]
  [[ "${output}" == *cilium* ]]
}

@test "lock appends a missing line and leaves existing lines unchanged" {
  printf '# keep\nhttps://other.example.test zzz 9.9.9 %s\n' "$(printf 'a%.0s' {1..64})" > "${LOCK}"
  cp "${LOCK}" "${BATS_TEST_TMPDIR}/before"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" lock
  [ "${status}" -eq 0 ]
  grep -qxF "https://helm.example.test cilium 1.2.3 ${SUM}" "${LOCK}"
  grep -qxF '# keep' "${LOCK}"
  grep -qxF "$(sed -n 2p "${BATS_TEST_TMPDIR}/before")" "${LOCK}"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 0 ]
}

@test "lock does not rewrite a line that is already there" {
  printf 'https://helm.example.test cilium 1.2.3 %s\n' "$(printf 'b%.0s' {1..64})" > "${LOCK}"
  cp "${LOCK}" "${BATS_TEST_TMPDIR}/before"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" lock
  [ "${status}" -eq 0 ]
  cmp "${LOCK}" "${BATS_TEST_TMPDIR}/before"
}

@test "verify reads Argo CD Applications in gitops/apps" {
  rm "${ADDONS_ROOT}/addons/cilium/Chart.yaml"
  mkdir -p "${ADDONS_ROOT}/gitops/apps"
  cat > "${ADDONS_ROOT}/gitops/apps/longhorn.yaml" <<'YAML'
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: longhorn
spec:
  source:
    repoURL: https://charts.example.test
    chart: longhorn
    targetRevision: 4.5.6
YAML
  : > "${LOCK}"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 1 ]
  [[ "${output}" == *longhorn* ]]
}

@test "verify with no chart references exits 0 and says so" {
  rm "${ADDONS_ROOT}/addons/cilium/Chart.yaml"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"no chart references"* ]]
}

@test "a missing gitops/apps directory and an empty one are not errors" {
  rm "${ADDONS_ROOT}/addons/cilium/Chart.yaml"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 0 ]
  mkdir -p "${ADDONS_ROOT}/gitops/apps"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 0 ]
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" lock
  [ "${status}" -eq 0 ]
}

@test "verify pulls an OCI chart by its oci:// path" {
  cat > "${ADDONS_ROOT}/addons/cilium/Chart.yaml" <<'YAML'
apiVersion: v2
name: cilium-render
version: 0.0.0
dependencies:
  - name: ocichart
    version: 7.8.9
    repository: oci://registry.example.test/charts
YAML
  printf 'oci://registry.example.test/charts ocichart 7.8.9 %s\n' "${SUM}" > "${LOCK}"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 0 ]
  grep -q '^helm pull oci://registry.example.test/charts/ocichart --version 7.8.9 ' "${BATS_TEST_TMPDIR}/calls"
  run ! grep -q -- '--repo' "${BATS_TEST_TMPDIR}/calls"
}

@test "an Argo CD OCI source without a scheme is locked as oci://" {
  rm "${ADDONS_ROOT}/addons/cilium/Chart.yaml"
  mkdir -p "${ADDONS_ROOT}/gitops/apps"
  printf 'spec:\n  source:\n    repoURL: registry.example.test/charts\n    chart: ocichart\n    targetRevision: 7.8.9\n' > "${ADDONS_ROOT}/gitops/apps/a.yaml"
  : > "${LOCK}"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" lock
  [ "${status}" -eq 0 ]
  grep -qxF "oci://registry.example.test/charts ocichart 7.8.9 ${SUM}" "${LOCK}"
}

# --- the Gateway API CRDs and the Cilium render ---

GW_URL=https://github.com/kubernetes-sigs/gateway-api/releases/download/v9.9.9/standard-install.yaml

gateway_fixture() { # a wrapper chart, values, kube version, a Gateway API version, and a lock holding both
  mkdir -p "${ADDONS_ROOT}/addons/gateway-api" "${ADDONS_ROOT}/image"
  printf 'v9.9.9\n' > "${ADDONS_ROOT}/addons/gateway-api/version"
  printf 'v1.36.7\n' > "${ADDONS_ROOT}/image/kubernetes-version"
  printf 'cilium:\n  a: 1\n' > "${ADDONS_ROOT}/addons/cilium/values.yaml"
  export STUB_IMAGE_BYTES=crd-bytes
  GSUM="$(printf '%s' crd-bytes | sha256sum | cut -d' ' -f1)"
  printf 'https://helm.example.test cilium 1.2.3 %s\n%s gateway-api v9.9.9 %s\n' "${SUM}" "${GW_URL}" "${GSUM}" > "${LOCK}"
}

@test "verify downloads the Gateway API CRD file with retries and --fail, and checks its sha256" {
  gateway_fixture
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 0 ]
  grep -q -- "^curl .*--fail .*--retry .*${GW_URL}" "${BATS_TEST_TMPDIR}/calls"
  printf '%s gateway-api v9.9.9 %s\n' "${GW_URL}" "$(printf 'c%.0s' {1..64})" > "${LOCK}.new"
  grep -v gateway-api "${LOCK}" > "${LOCK}.old"; cat "${LOCK}.old" "${LOCK}.new" > "${LOCK}"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 1 ]
  [[ "${output}" == *gateway-api* ]]
}

@test "verify fails when the Gateway API download fails" {
  gateway_fixture
  STUB_CURL_FAIL_GET=1 run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -ne 0 ]
}

@test "lock adds the Gateway API CRD line from addons/gateway-api/version" {
  gateway_fixture
  : > "${LOCK}"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" lock
  [ "${status}" -eq 0 ]
  grep -qxF "${GW_URL} gateway-api v9.9.9 ${GSUM}" "${LOCK}"
}

@test "render-check fails after a values change without a re-render" {
  gateway_fixture
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" render-cilium
  [ "${status}" -eq 0 ]
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" render-check
  [ "${status}" -eq 0 ]
  printf 'cilium:\n  a: 2\n' > "${ADDONS_ROOT}/addons/cilium/values.yaml"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" render-check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *stale* ]]
  [[ "${output}" == *"a: 2"* ]]
}

@test "render-check fails when the committed render is missing" {
  gateway_fixture
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" render-check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *missing* ]]
}

@test "render-cilium refuses a chart whose sha256 differs from the lock" {
  gateway_fixture
  STUB_CHART_BYTES=tampered run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" render-cilium
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"differs from the lock"* ]]
  [ ! -e "${ADDONS_ROOT}/talos/manifests/cilium.yaml" ]
}

@test "render-cilium runs helm template for the wrapper chart in kube-system" {
  gateway_fixture
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" render-cilium
  [ "${status}" -eq 0 ]
  grep -q '^helm template cilium .* --namespace kube-system --kube-version v1.36.7' "${BATS_TEST_TMPDIR}/calls"
}

# The ovh overlay: addons/cilium/values.ovh.yaml over values.yaml, rendered to talos/manifests/cilium.ovh.yaml (only when the overlay exists).
ovh_fixture() { printf 'cilium:\n  b: 2\n' > "${ADDONS_ROOT}/addons/cilium/values.ovh.yaml"; }

@test "render-cilium also renders the ovh overlay on top of values.yaml, into cilium.ovh.yaml" {
  gateway_fixture
  ovh_fixture
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" render-cilium
  [ "${status}" -eq 0 ]
  [ -s "${ADDONS_ROOT}/talos/manifests/cilium.ovh.yaml" ]
  grep -qx '  b: 2' "${ADDONS_ROOT}/talos/manifests/cilium.ovh.yaml"
  grep -qx '  a: 1' "${ADDONS_ROOT}/talos/manifests/cilium.ovh.yaml"
  run ! grep -q 'b: 2' "${ADDONS_ROOT}/talos/manifests/cilium.yaml"
  [ "$(grep -c '^helm template cilium' "${BATS_TEST_TMPDIR}/calls")" -eq 2 ]
  head -n 1 "${ADDONS_ROOT}/talos/manifests/cilium.ovh.yaml" | grep -q 'values.ovh.yaml'
}

@test "render-check fails when only the ovh render is stale, or missing" {
  gateway_fixture
  ovh_fixture
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" render-check
  [ "${status}" -eq 1 ]
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" render-cilium
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" render-check
  [ "${status}" -eq 0 ]
  printf 'cilium:\n  b: 3\n' > "${ADDONS_ROOT}/addons/cilium/values.ovh.yaml"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" render-check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *cilium.ovh.yaml*stale* ]]
}

# The next four read the real, committed files.

RENDER="${BATS_TEST_DIRNAME}/../talos/manifests/cilium.yaml"
VALUES="${BATS_TEST_DIRNAME}/../addons/cilium/values.yaml"

@test "the render holds no secret" {
  [ -s "${RENDER}" ]
  run ! grep -q -- '-----BEGIN' "${RENDER}"
  run ! grep -q '^kind: Secret' "${RENDER}"
  # any Secret kind that is ever added must carry no data
  [ "$(yq -N 'select(.kind == "Secret" and (.data or .stringData)) | .metadata.name' "${RENDER}" | wc -l)" -eq 0 ]
}

@test "the render puts the Gateway API CRDs before Cilium" {
  gw="$(grep -n '^  name: gateways.gateway.networking.k8s.io' "${RENDER}" | head -1 | cut -d: -f1)"
  cil="$(grep -n '^kind: DaemonSet' "${RENDER}" | head -1 | cut -d: -f1)"
  [ -n "${gw}" ] && [ -n "${cil}" ] && [ "${gw}" -lt "${cil}" ]
  grep -q '^kind: GatewayClass' "${RENDER}"
  first="$(yq -N '.metadata.name' "${RENDER}" | grep -v '^null$' | head -1)"
  [[ "${first}" == *gateway.networking.k8s.io ]]
}

@test "native routing, wireguard and hubble cronJob TLS are set" {
  [ "$(yq '.cilium.routingMode' "${VALUES}")" = native ]
  [ "$(yq '.cilium.autoDirectNodeRoutes' "${VALUES}")" = true ]
  [ "$(yq '.cilium.ipv4NativeRoutingCIDR' "${VALUES}")" = "$(tr -d '[:space:]' < "${BATS_TEST_DIRNAME}/../pod-cidr")" ]
  [ "$(yq '.cilium.encryption.enabled' "${VALUES}")" = true ]
  [ "$(yq '.cilium.encryption.type' "${VALUES}")" = wireguard ]
  [ "$(yq '.cilium.encryption | has("nodeEncryption")' "${VALUES}")" = false ]
  [ "$(yq '.cilium.hubble.tls.auto.method' "${VALUES}")" = cronJob ]
  [ "$(yq '.cilium.kubeProxyReplacement' "${VALUES}")" = true ]
}

@test "the render matches the values it came from (cronJob TLS, no helm-made keys)" {
  grep -q 'method: cronJob\|hubble-generate-certs\|certgen' "${RENDER}"
  run ! grep -q 'tls.crt:\|tls.key:\|ca.crt:' "${RENDER}"
}

@test "refs reads multi-source chart entries from gitops/apps/templates" {
  mkdir -p "${ADDONS_ROOT}/gitops/apps/templates"
  cat > "${ADDONS_ROOT}/gitops/apps/templates/app.yaml" <<'YAML'
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: app
spec:
  sources:
    - repoURL: https://charts.example.test
      chart: widget
      targetRevision: 4.5.6
    - repoURL: "{{ .Values.repoURL }}"
      targetRevision: "{{ .Values.targetRevision }}"
      ref: values
YAML
  printf 'https://helm.example.test cilium 1.2.3 %s\nhttps://charts.example.test widget 4.5.6 %s\n' "${SUM}" "${SUM}" > "${LOCK}"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 0 ]
  printf 'https://helm.example.test cilium 1.2.3 %s\n' "${SUM}" > "${LOCK}"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 1 ]
  [[ "${output}" == *widget* ]]
}

@test "fetch copies a locked archive and prints its path; a sha256 mismatch fails and copies nothing" {
  printf 'https://helm.example.test cilium 1.2.3 %s\n' "${SUM}" > "${LOCK}"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" fetch https://helm.example.test cilium 1.2.3 "${BATS_TEST_TMPDIR}/out"
  [ "${status}" -eq 0 ]
  [ "${output}" = "${BATS_TEST_TMPDIR}/out/cilium-1.2.3.tgz" ]
  [ -f "${output}" ]
  printf 'https://helm.example.test cilium 1.2.3 %s\n' "$(printf 'x%.0s' {1..64})" > "${LOCK}"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" fetch https://helm.example.test cilium 1.2.3 "${BATS_TEST_TMPDIR}/out2"
  [ "${status}" -eq 1 ]
  [ ! -e "${BATS_TEST_TMPDIR}/out2" ]
}

@test "the lock has a line for cert-manager, kyverno, cloudnative-pg and the template chart" {
  for c in cert-manager kyverno cloudnative-pg app; do
    run awk -v c="${c}" '!/^#/ && $2==c && $4 ~ /^[0-9a-f]{64}$/ {n++} END {exit n==1 ? 0 : 1}' "${ROOT}/addons/charts.lock"
    [ "${status}" -eq 0 ]
  done
  grep -q '^oci://ghcr.io/lodestar-platform/fullstack_template/charts app 8.0.0 ' "${ROOT}/addons/charts.lock"
}

TPL=oci://ghcr.io/lodestar-platform/fullstack_template/charts

template_fixture() { # a gitops app that uses the template chart, locked
  rm "${ADDONS_ROOT}/addons/cilium/Chart.yaml"
  mkdir -p "${ADDONS_ROOT}/gitops/apps"
  printf 'spec:\n  source:\n    repoURL: ghcr.io/lodestar-platform/fullstack_template/charts\n    chart: your-service-name\n    targetRevision: 4.5.2\n' > "${ADDONS_ROOT}/gitops/apps/app.yaml"
  printf '%s your-service-name 4.5.2 %s\n' "${TPL}" "${SUM}" > "${LOCK}"
}

@test "verify cosign-verifies the locked template chart by its digest, with the lodestar identity and the GitHub issuer" {
  template_fixture
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 0 ]
  grep -q "^cosign verify ${TPL#oci://}/your-service-name@sha256:" "${BATS_TEST_TMPDIR}/calls"
  grep -qF -- "--certificate-identity-regexp ^https://github.com/lodestar-platform/(fullstack_template/" "${BATS_TEST_TMPDIR}/calls"
  grep -q -- '--certificate-oidc-issuer https://token.actions.githubusercontent.com' "${BATS_TEST_TMPDIR}/calls"
}

@test "verify fails with a cross when the template chart's signature does not verify" {
  template_fixture
  STUB_COSIGN_FAIL=1 run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"* ]]
  [[ "${output}" == *your-service-name* ]]
  [[ "${output}" == *"no matching signatures"* ]]
}

TPL_SIGNER=https://github.com/lodestar-platform/pipelines/.github/workflows/reusable-chart-release.yml@refs/tags/v1.4.3
TPL_OLD_SIGNER=https://github.com/lodestar-platform/fullstack_template/.github/workflows/reusable-build.yml@refs/tags/v4.5.2

template_certificate() { # the certificate of the locked template chart; $1: the signer
  template_fixture
  export STUB_COSIGN_CERT_IDENTITY="$1" STUB_COSIGN_CERT_REPOSITORY=lodestar-platform/fullstack_template STUB_COSIGN_CERT_REF=refs/tags/v4.5.2
}

@test "verify takes the template chart from the template's own workflow or the shared one, naming the repository and the tag" {
  template_certificate "${TPL_OLD_SIGNER}"
  for s in "${TPL_OLD_SIGNER}" "${TPL_SIGNER}"; do
    STUB_COSIGN_CERT_IDENTITY="${s}" run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
    [ "${status}" -eq 0 ]
  done
  grep -qF -- '--certificate-github-workflow-repository lodestar-platform/fullstack_template --certificate-github-workflow-ref refs/tags/v4.5.2 ' "${BATS_TEST_TMPDIR}/calls"
}

@test "verify refuses a template chart of the shared workflow from another repository or tag, or from another shared workflow" {
  template_certificate "${TPL_SIGNER}"
  STUB_COSIGN_CERT_REPOSITORY=lodestar-platform/charts run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*"your-service-name 4.5.2 cosign verify failed"* ]]
  STUB_COSIGN_CERT_REF=refs/heads/main run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 1 ]
  for s in "${TPL_SIGNER/reusable-chart-release/reusable-build-sign-attest}" "${TPL_SIGNER/pipelines/other}" "${TPL_SIGNER/v1.4.3/v1.4.3-rc.1}"; do
    STUB_COSIGN_CERT_IDENTITY="${s}" run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
    [ "${status}" -eq 1 ]
  done
}

@test "verify does not run cosign for third-party charts" {
  printf 'https://helm.example.test cilium 1.2.3 %s\n' "${SUM}" > "${LOCK}"
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 0 ]
  run grep -q '^cosign' "${BATS_TEST_TMPDIR}/calls"
  [ "${status}" -ne 0 ]
}

SHARED=oci://ghcr.io/lodestar-platform/charts
SIGNER=https://github.com/lodestar-platform/pipelines/.github/workflows/reusable-chart-release.yml@refs/tags/v1.4.1

shared_fixture() { # a gitops app that uses the chart secret-store, locked, and the certificate its release signs with
  rm "${ADDONS_ROOT}/addons/cilium/Chart.yaml"
  mkdir -p "${ADDONS_ROOT}/gitops/apps"
  printf 'spec:\n  source:\n    repoURL: ghcr.io/lodestar-platform/charts\n    chart: secret-store\n    targetRevision: 1.0.0\n' > "${ADDONS_ROOT}/gitops/apps/app.yaml"
  printf '%s secret-store 1.0.0 %s\n' "${SHARED}" "${SUM}" > "${LOCK}"
  export STUB_COSIGN_CERT_IDENTITY="${SIGNER}" STUB_COSIGN_CERT_REPOSITORY=lodestar-platform/charts STUB_COSIGN_CERT_REF=refs/tags/secret-store-v1.0.0
}

refused() { # STATUS OUTPUT: the run failed with a cross that names the chart
  [ "$1" -eq 1 ]
  [[ "$2" == *"✗"*"secret-store 1.0.0 cosign verify failed"* ]]
}

@test "verify cosign-verifies a shared chart by its digest: the shared release workflow at a final tag, the repository charts, the chart's tag" {
  shared_fixture
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 0 ]
  grep -q "^cosign verify ${SHARED#oci://}/secret-store@sha256:" "${BATS_TEST_TMPDIR}/calls"
  grep -qF -- '--certificate-identity-regexp ^https://github.com/lodestar-platform/pipelines/\.github/workflows/reusable-chart-release\.yml@refs/tags/v[0-9]+\.[0-9]+\.[0-9]+$ ' "${BATS_TEST_TMPDIR}/calls"
  grep -qF -- '--certificate-github-workflow-repository lodestar-platform/charts --certificate-github-workflow-ref refs/tags/secret-store-v1.0.0 ' "${BATS_TEST_TMPDIR}/calls"
  grep -q -- '--certificate-oidc-issuer https://token.actions.githubusercontent.com' "${BATS_TEST_TMPDIR}/calls"
}

@test "verify refuses a shared chart signed by another workflow, or by the shared one at no final tag" {
  shared_fixture
  for s in "${SIGNER/pipelines/other}" "${SIGNER/reusable-chart-release/reusable-build}" "${SIGNER/v1.4.1/v1.4.1-rc.1}" "${SIGNER/refs\/tags\/v1.4.1/refs\/heads\/main}"; do
    STUB_COSIGN_CERT_IDENTITY="${s}" run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
    refused "${status}" "${output}"
  done
}

@test "verify refuses a shared chart from another source repository" {
  shared_fixture
  STUB_COSIGN_CERT_REPOSITORY=lodestar-platform/fullstack_template run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  refused "${status}" "${output}"
}

@test "verify refuses a shared chart released from another tag" {
  shared_fixture
  for r in refs/tags/secret-store-v1.0.1 refs/tags/tenant-v1.0.0 refs/heads/main; do
    STUB_COSIGN_CERT_REF="${r}" run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
    refused "${status}" "${output}"
  done
}

@test "verify refuses an unsigned shared chart" {
  shared_fixture
  STUB_COSIGN_UNSIGNED=1 run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  refused "${status}" "${output}"
}

@test "Hubble Relay is enabled in the values and rendered in the Cilium manifest, with no new exposed Service" {
  [ "$(yq '.cilium.hubble.relay.enabled' "${VALUES}")" = true ]
  [ "$(yq -N 'select(.kind == "Deployment" and .metadata.name == "hubble-relay") | .metadata.name' "${RENDER}")" = hubble-relay ]
  [ "$(yq -N 'select(.kind == "Service" and .metadata.name == "hubble-relay") | .spec.type' "${RENDER}")" = ClusterIP ]
  [ -z "$(yq -N 'select(.kind == "Service" and (.spec.type == "LoadBalancer" or .spec.type == "NodePort")) | .metadata.name' "${RENDER}")" ]
}

@test "the render carries the 5 s / 3 s / 1 s L2 lease (drill B 2026-12-10: the Gateway address moved after 19 s)" {
  cm() { yq -N 'select(.kind == "ConfigMap" and .metadata.name == "cilium-config") | .data["'"$1"'"]' "${RENDER}"; }
  [ "$(cm l2-announcements-lease-duration)" = 5s ]
  [ "$(cm l2-announcements-renew-deadline)" = 3s ]
  [ "$(cm l2-announcements-retry-period)" = 1s ]
}

@test "the Cilium agent and operator carry the HTTP/2 health-check variables (drill B 2026-12-10)" {
  for w in "DaemonSet cilium" "Deployment cilium-operator"; do
    # shellcheck disable=SC2086
    set -- ${w}
    e="$(yq -N 'select(.kind == "'"$1"'" and .metadata.name == "'"$2"'") | .spec.template.spec.containers[0].env[] | select(.name | test("^HTTP2_")) | .name + "=" + .value' "${RENDER}")"
    [[ "${e}" == *HTTP2_READ_IDLE_TIMEOUT_SECONDS=10* ]]
    [[ "${e}" == *HTTP2_PING_TIMEOUT_SECONDS=5* ]]
  done
}

@test "curl time limits: the Gateway API CRD download has 10 s to connect and 120 s per try, and keeps its retries" {
  gateway_fixture
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 0 ]
  grep -qF -- 'curl --fail --silent --show-error --location --connect-timeout 10 --max-time 120 --retry 5 --retry-all-errors -o ' "${BATS_TEST_TMPDIR}/calls"
}

# a dropped chart download: retried, then one clear stop (no sha256sum or cut on a missing archive)
@test "verify retries a helm pull that fails once: it passes and the retry warning shows once" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs"
  printf 'https://helm.example.test cilium 1.2.3 %s\n' "${SUM}" > "${LOCK}"
  STUB_HELM_PULL_FAILS=1 run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 0 ]
  [ "$(grep -c 'attempt 2 of 3' <<<"${output}")" -eq 1 ]
  [ "$(grep -c '^helm pull' "${BATS_TEST_TMPDIR}/calls")" -eq 2 ]
}

@test "verify stops with one download-failed line when helm pull always fails" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs"
  printf 'https://helm.example.test cilium 1.2.3 %s\n' "${SUM}" > "${LOCK}"
  STUB_HELM_PULL_FAILS=99 run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -ne 0 ]
  [ "$(grep -c 'download failed from https://helm.example.test after 3 tries' <<<"${output}")" -eq 1 ]
  [[ "${output}" != *sha256sum* ]]
  [[ "${output}" != *"No such file"* ]]
  [[ "${output}" != *"command failed"* ]]
  [ "$(grep -c '^helm pull' "${BATS_TEST_TMPDIR}/calls")" -eq 3 ]
}

@test "fetch stops at a download that always fails, with no command-failed line" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs"
  printf 'https://helm.example.test cilium 1.2.3 %s\n' "${SUM}" > "${LOCK}"
  STUB_HELM_PULL_FAILS=99 run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" fetch https://helm.example.test cilium 1.2.3 "${BATS_TEST_TMPDIR}/out"
  [ "${status}" -ne 0 ]
  [ "$(grep -c 'download failed' <<<"${output}")" -eq 1 ]
  [[ "${output}" != *"command failed"* ]]
  [[ "${output}" != *sha256sum* ]]
}

@test "an oci:// pull that fails once is retried and still reads Digest: from helm's output file" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs"
  rm "${ADDONS_ROOT}/addons/cilium/Chart.yaml"
  mkdir -p "${ADDONS_ROOT}/gitops/apps"
  printf 'spec:\n  source:\n    repoURL: registry.example.test/charts\n    chart: ocichart\n    targetRevision: 7.8.9\n' >"${ADDONS_ROOT}/gitops/apps/a.yaml"
  printf 'oci://registry.example.test/charts ocichart 7.8.9 %s\n' "${SUM}" >"${LOCK}"
  STUB_HELM_PULL_FAILS=1 run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -eq 0 ]
  [ "$(grep -c 'attempt 2 of 3' <<<"${output}")" -eq 1 ]
}

@test "an oci:// pull that always fails gives one download-failed line and a non-zero exit" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs"
  rm "${ADDONS_ROOT}/addons/cilium/Chart.yaml"
  mkdir -p "${ADDONS_ROOT}/gitops/apps"
  printf 'spec:\n  source:\n    repoURL: registry.example.test/charts\n    chart: ocichart\n    targetRevision: 7.8.9\n' >"${ADDONS_ROOT}/gitops/apps/a.yaml"
  printf 'oci://registry.example.test/charts ocichart 7.8.9 %s\n' "${SUM}" >"${LOCK}"
  STUB_HELM_PULL_FAILS=99 run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -ne 0 ]
  [ "$(grep -c 'download failed from oci://registry.example.test/charts after 3 tries' <<<"${output}")" -eq 1 ]
  [[ "${output}" != *sha256sum* ]]
  [[ "${output}" != *"command failed"* ]]
}

@test "a Gateway API download that fails stops at once: no sha256sum on a missing file" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs"
  gateway_fixture
  STUB_CURL_FAIL_GET=1 run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" verify
  [ "${status}" -ne 0 ]
  [[ "${output}" != *sha256sum* ]]
  [[ "${output}" != *"No such file"* ]]
}

# ignoreMissingValueFiles in an Application hides a value file that is not in the chart: Argo CD then renders without the chart's
# production values. render-apps, which gitops-lint runs, must not.
@test "render-apps fails when a value file that the Application takes from the chart is not in the pulled chart" {
  rm "${ADDONS_ROOT}/addons/cilium/Chart.yaml"
  mkdir -p "${ADDONS_ROOT}/gitops/apps" "${ADDONS_ROOT}/image" "${BATS_TEST_TMPDIR}/chart/app"
  echo v1.36.7 > "${ADDONS_ROOT}/image/kubernetes-version"
  echo 'name: app' > "${BATS_TEST_TMPDIR}/chart/app/Chart.yaml"
  echo 'a: 1' > "${BATS_TEST_TMPDIR}/chart/app/values.prod.yaml"
  tar -czf "${BATS_TEST_TMPDIR}/app.tgz" -C "${BATS_TEST_TMPDIR}/chart" app
  app() { # the Application, as the helm stub prints the apps chart; $1: the value file
    printf 'kind: Application\nmetadata:\n  name: app\nspec:\n  destination:\n    namespace: app\n  source:\n    repoURL: ghcr.io/x/charts\n    chart: app\n    targetRevision: 8.0.0\n    helm:\n      ignoreMissingValueFiles: true\n      valueFiles: [%s]\n' "$1" > "${ADDONS_ROOT}/gitops/apps/values.yaml"
  }
  printf 'oci://ghcr.io/x/charts app 8.0.0 %s\n' "$(sha256sum "${BATS_TEST_TMPDIR}/app.tgz" | cut -d' ' -f1)" > "${LOCK}"
  export STUB_CHART_FILE="${BATS_TEST_TMPDIR}/app.tgz"
  app values.prod.yaml
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" render-apps
  [ "${status}" -eq 0 ]
  app values.production.yaml
  run "${ROOT}/scripts/addons.sh" --repo-root "${ADDONS_ROOT}" render-apps
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"values.production.yaml is not in app 8.0.0"* ]]
}
