#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# The tofu plan does not run the node's own validation, so this runs talosctl's validator over the patches,
# rendered the way talos/main.tf renders them. Configs and secrets stay in the test's temp dir and are never printed.

@test "talos patches pass talosctl validate for both roles" {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  T="${ROOT}/.tools/bin/talosctl"
  d="${BATS_TEST_TMPDIR}/talos"
  mkdir -m 700 "${d}"
  inst="factory.talos.dev/installer/$(tr -d '[:space:]' < "${ROOT}/image/schematic.id"):$(tr -d '[:space:]' < "${ROOT}/image/talos-version")"
  cidr="$(tr -d '[:space:]' < "${ROOT}/pod-cidr")"
  sed -e "s#\${installer_image}#${inst}#" -e 's#${install_disk}#/dev/vda#' "${ROOT}/talos/patches/common.yaml" > "${d}/common.yaml"
  sed -e "s#\${pod_cidr}#${cidr}#" -e "s#\${vip}#10.231.0.39#" "${ROOT}/talos/patches/controlplane.yaml" > "${d}/controlplane-patch.yaml"
  cp "${ROOT}/talos/patches/worker.yaml" "${d}/worker-patch.yaml"
  # Service logs (machine.logging has no v1.14 document) and kernel logs (KmsgLogConfig) go to the agent on the same node.
  cp "${ROOT}/talos/patches/logging.yaml" "${d}/logging.yaml"
  cp "${ROOT}/talos/patches/kubelet.yaml" "${d}/kubelet.yaml"
  # The Cilium render goes in a KubeInlineManifestConfig document, as in talos/main.tf.
  yq -n '.apiVersion = "v1alpha1" | .kind = "KubeInlineManifestConfig" | .name = "cilium" | .manifest = load_str("'"${ROOT}"'/talos/manifests/cilium.yaml")' > "${d}/cilium.yaml"
  "${T}" gen secrets --output-file "${d}/secrets.yaml" > /dev/null 2>&1
  "${T}" gen config orrery https://10.231.0.11:6443 --with-secrets "${d}/secrets.yaml" --output-dir "${d}" --install-disk /dev/vda \
    --talos-version "$(tr -d '[:space:]' < "${ROOT}/image/talos-version")" \
    --kubernetes-version "$(tr -d '[:space:]' < "${ROOT}/image/kubernetes-version")" \
    --config-patch "@${d}/common.yaml" --config-patch "@${d}/logging.yaml" --config-patch "@${d}/kubelet.yaml" \
    --config-patch-control-plane "@${d}/controlplane-patch.yaml" --config-patch-control-plane "@${d}/cilium.yaml" \
    --config-patch-worker "@${d}/worker-patch.yaml" > /dev/null 2>&1
  for r in controlplane worker; do
    run "${T}" validate --mode metal -c "${d}/${r}.yaml"
    echo "${r}: ${output}"
    [ "${status}" -eq 0 ]
  done
  # Drill B 2026-12-10: both components carry the HTTP/2 health-check variables in the rendered control plane config.
  for k in KubeControllerManagerConfig KubeSchedulerConfig; do
    [ "$(yq "select(.kind == \"${k}\") | .env.HTTP2_READ_IDLE_TIMEOUT_SECONDS" "${d}/controlplane.yaml")" = 10 ]
    [ "$(yq "select(.kind == \"${k}\") | .env.HTTP2_PING_TIMEOUT_SECONDS" "${d}/controlplane.yaml")" = 5 ]
  done
  # Drill B2 2026-12-10: the controller manager's node-monitor-grace-period is 30 s (the default is 50 s).
  [ "$(yq 'select(.kind == "KubeControllerManagerConfig") | .extraArgs.node-monitor-grace-period' "${d}/controlplane.yaml")" = 30s ]
}

@test "the log destinations are in the patches and still validate: json_lines to 127.0.0.1 for services, KmsgLogConfig for the kernel" {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  l="${ROOT}/talos/patches/logging.yaml"
  [ "$(yq 'select(.machine) | .machine.logging.destinations[0].format' "${l}")" = json_lines ]
  [[ "$(yq 'select(.machine) | .machine.logging.destinations[0].endpoint' "${l}")" == tcp://127.0.0.1:* ]]
  [ "$(yq 'select(.kind == "KmsgLogConfig") | .name' "${l}")" != "" ]
  [[ "$(yq 'select(.kind == "KmsgLogConfig") | .url' "${l}")" == tcp://127.0.0.1:* ]]
}
