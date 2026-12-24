#!/usr/bin/env bash
# Checks on the rendered Applications (stdin or a file: the output of `scripts/addons.sh render-apps`), run by make gitops-lint:
# 1. Every OpenTelemetry Collector workload (image otel/opentelemetry-collector-contrib or -k8s) has its config (the ConfigMap key
#    `relay` its volume names) validated with `otelcol-contrib validate` or `otelcol-k8s validate`, the release binary of the same
#    version as the image (tools/pins.tsv). A wrong component name would otherwise only show as a CrashLoop on the cluster.
# 2. Every StatefulSet with volumeClaimTemplates has persistentVolumeClaimRetentionPolicy.whenDeleted: Delete, so root's cascade
#    frees the Longhorn volumes before Longhorn's wave is deleted (Helm silently ignores a chart value that does nothing).
# Usage: scripts/check/render.sh [-q] [FILE]
# Environment: none of its own (DRY_RUN and NO_COLOR are shared)
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

usage() {
  cat <<'EOS'
render.sh: checks on the rendered Applications (stdin or a file: the output of `scripts/addons.sh render-apps`). A check script
(make gitops-lint runs it).

Usage: scripts/check/render.sh [-q] [FILE]
       scripts/check/render.sh -h

  1. Every OpenTelemetry Collector workload has its config validated with `otelcol-contrib validate` or `otelcol-k8s validate`,
     the release binary of the same version as the image (tools/pins.tsv).
  2. Every StatefulSet with volumeClaimTemplates has persistentVolumeClaimRetentionPolicy.whenDeleted: Delete.
  3. When the render has Argo CD's argocd-cm, it has the health check of the Application kind (without it root's sync waves do not wait for Healthy)
     and the one of CronJob (without it a failed run blocks the syncs of its Application).
One ✓ or ✗ line per workload checked, then the result line. Exit 1 naming every failure.

Examples:
  scripts/addons.sh render-apps > /tmp/render.yaml && scripts/check/render.sh /tmp/render.yaml
EOS
  help_common
}
parse_args "$@"
set -- "${args[@]}"
need_cmd yq

WORK="$(make_private_dir)"
cleanup_add "${WORK}"
banner "render" "the rendered Applications: collector configs and StatefulSet retention"
if [[ $# -gt 0 ]]; then cat "$1"; else cat; fi >"${WORK}/all.yaml"
mkdir "${WORK}/d"
# shellcheck disable=SC2016 # $index is yq's, not the shell's
(cd "${WORK}/d" && yq -s '"d" + $index' ../all.yaml)

# The variables the collector charts' configs read; validate only parses, so the values are placeholders.
export HOST_IP=127.0.0.1 MY_POD_IP=127.0.0.1 OTEL_K8S_NODE_NAME=node OTEL_K8S_NODE_IP=127.0.0.1 OTEL_K8S_NAMESPACE=monitoring \
  OTEL_K8S_POD_NAME=pod OTEL_K8S_POD_IP=127.0.0.1

config_of() { # workload file -> the relay config of the ConfigMap its volumes name, on stdout
  local cm f
  for cm in $(yq '.spec.template.spec.volumes[].configMap.name | select(. != null)' "$1"); do
    for f in "${WORK}"/d/*.yml; do
      [[ "$(yq '.kind + "/" + .metadata.name' "${f}")" == "ConfigMap/${cm}" ]] || continue
      yq '.data.relay | select(. != null)' "${f}"
    done
  done
}

for f in "${WORK}"/d/*.yml; do
  kind="$(yq '.kind' "${f}")"
  name="$(yq '.metadata.name' "${f}")"
  if [[ "${kind}" == ConfigMap && "${name}" == argocd-cm ]]; then
    if [[ "$(yq '.data["resource.customizations.health.argoproj.io_Application"]' "${f}")" == *"obj.status.health.status"* ]]; then
      pass "argocd-cm has the Application health check (root's sync waves wait for Healthy)"
    else
      fail "argocd-cm has no resource.customizations.health.argoproj.io_Application returning obj.status.health.status: root's sync waves would order creation only, not readiness"
    fi
    if [[ "$(yq '.data["resource.customizations.health.batch_CronJob"]' "${f}")" == *'hs.status = "Healthy"'* ]]; then
      pass "argocd-cm calls a CronJob Healthy (a failed run does not block a sync)"
    else
      fail "argocd-cm has no resource.customizations.health.batch_CronJob that says Healthy: a failed run of a CronJob would block its Application's syncs"
    fi
  fi
  if [[ "${kind}" == StatefulSet && "$(yq '.spec.volumeClaimTemplates | length' "${f}")" -gt 0 &&
  "$(yq '.spec.persistentVolumeClaimRetentionPolicy.whenDeleted' "${f}")" != Delete ]]; then
    fail "StatefulSet ${name}: persistentVolumeClaimRetentionPolicy.whenDeleted is not Delete (its volumes would outlive it)"
  elif [[ "${kind}" == StatefulSet && "$(yq '.spec.volumeClaimTemplates | length' "${f}")" -gt 0 ]]; then
    pass "StatefulSet ${name} deletes its volumes with it (whenDeleted: Delete)"
  fi
  [[ "${kind}" == DaemonSet || "${kind}" == Deployment ]] || continue
  img="$(yq '.spec.template.spec.containers[].image | select(test("^(docker.io/)?otel/opentelemetry-collector-(contrib|k8s):"))' "${f}" | head -1)"
  [[ -n "${img}" ]] || continue
  variant="${img##*collector-}"
  variant="${variant%%:*}"
  ver="${img##*:}"
  bin="otelcol-${variant}"
  have="$("${bin}" --version | awk '{print $3}')" || {
    fail "${bin} is not installed (make tools)"
    continue
  }
  if [[ "${have}" != "${ver}" ]]; then
    fail "${kind} ${name}: image ${img} is version ${ver}, but the pinned ${bin} is ${have} (tools/pins.tsv)"
    continue
  fi
  config_of "${f}" >"${WORK}/cfg-${name}.yaml"
  if [[ ! -s "${WORK}/cfg-${name}.yaml" ]]; then
    fail "${kind} ${name}: no collector config found in its ConfigMap volumes"
    continue
  fi
  if out="$("${bin}" validate --config="file:${WORK}/cfg-${name}.yaml" 2>&1)"; then
    pass "${name} (${bin} ${have}) config is valid"
  else
    fail "${kind} ${name} (${bin} ${have}) config is invalid:"$'\n'"${out}"
  fi
done
[[ $((_PASS + _FAIL)) -gt 0 ]] || info "no collector workload and no StatefulSet with volumes in this render: nothing to check"
summary "nothing to check"
