#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0

# scripts/check/render.sh: checks on the rendered Applications (what make gitops-lint feeds it): every OpenTelemetry Collector
# config validates with the release binary of the image's version, and every StatefulSet with volumes deletes its PVCs.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  export PATH="${ROOT}/.tools/bin:${PATH}"
  R="${BATS_TEST_TMPDIR}/render.yaml"
}

# render RECEIVER: a rendered DaemonSet with a collector config whose receivers are RECEIVER
render() {
  cat > "${R}" <<EOS
apiVersion: v1
kind: ConfigMap
metadata:
  name: col
data:
  relay: |
    receivers:
      $1:
        include: [/var/log/pods/*/*/*.log]
    exporters:
      otlp_http:
        endpoint: http://localhost:3100/otlp
    service:
      pipelines:
        logs:
          receivers: [$1]
          exporters: [otlp_http]
---
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: col
spec:
  template:
    spec:
      containers:
        - name: c
          image: otel/opentelemetry-collector-contrib:0.166.0
      volumes:
        - name: v
          configMap:
            name: col
EOS
}

@test "check-render accepts a collector config with real component names" {
  render file_log
  run "${ROOT}/scripts/check/render.sh" "${R}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"col (otelcol-contrib 0.166.0)"* ]]
}

@test "check-render fails on a misspelled component, naming the config" {
  render filelog_x
  run "${ROOT}/scripts/check/render.sh" "${R}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"col"* ]]
  [[ "${output}" == *"unknown type"* ]]
}

@test "check-render fails when the image's version differs from the pinned binary" {
  render file_log
  sed -i 's/contrib:0.166.0/contrib:0.165.0/' "${R}"
  run "${ROOT}/scripts/check/render.sh" "${R}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *0.165.0* ]]
}

@test "check-render fails on a StatefulSet whose PVCs outlive it" {
  cat > "${R}" <<'EOS'
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: db
spec:
  volumeClaimTemplates:
    - metadata:
        name: data
EOS
  run "${ROOT}/scripts/check/render.sh" "${R}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"StatefulSet db"* ]]
  [[ "${output}" == *whenDeleted* ]]
}

@test "check-render accepts a StatefulSet with whenDeleted Delete" {
  cat > "${R}" <<'EOS'
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: db
spec:
  persistentVolumeClaimRetentionPolicy:
    whenDeleted: Delete
  volumeClaimTemplates:
    - metadata:
        name: data
EOS
  run "${ROOT}/scripts/check/render.sh" "${R}"
  [ "${status}" -eq 0 ]
}

@test "check-render requires the Application health check in argocd-cm when the render has one" {
  cat > "${R}" <<'EOS'
apiVersion: v1
kind: ConfigMap
metadata:
  name: argocd-cm
data:
  timeout.reconciliation: 60s
EOS
  run "${ROOT}/scripts/check/render.sh" "${R}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *argocd-cm* && "${output}" == *argoproj.io_Application* ]]
}

@test "check-render accepts an argocd-cm with the Application health check" {
  cat > "${R}" <<'EOS'
apiVersion: v1
kind: ConfigMap
metadata:
  name: argocd-cm
data:
  resource.customizations.health.argoproj.io_Application: |
    hs = {}
    hs.status = "Progressing"
    if obj.status ~= nil then
      if obj.status.health ~= nil then
        hs.status = obj.status.health.status
      end
    end
    return hs
  resource.customizations.health.batch_CronJob: |
    hs = {}
    hs.status = "Healthy"
    return hs
EOS
  run "${ROOT}/scripts/check/render.sh" "${R}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ argocd-cm"* ]]
}

@test "check-render requires the CronJob health check in argocd-cm: a failed run must not block a sync" {
  cat > "${R}" <<'EOS'
apiVersion: v1
kind: ConfigMap
metadata:
  name: argocd-cm
data:
  resource.customizations.health.argoproj.io_Application: |
    hs = {}
    hs.status = obj.status.health.status
    return hs
EOS
  run "${ROOT}/scripts/check/render.sh" "${R}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *batch_CronJob* ]]
}

@test "gitops-lint's kubeconform call is pinned to the cluster's Kubernetes version and caches the schemas" {
  f="${ROOT}/scripts/check/gitops-lint.sh"
  body="$(sed -n '/^conform_once() {/,/^}/p' "${f}")"
  [[ "${body}" == *"-kubernetes-version"* ]]
  [[ "${body}" == *"-cache"* && "${body}" == *".tools/kubeconform-cache"* ]]
  grep -q 'image/kubernetes-version' "${f}"
  # a render is given as a file, never on stdin
  run ! grep -qE 'conform(_once)? .* -( |$)|conform(_once)? -( |$)' "${f}"
}
