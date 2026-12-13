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
  sed -e "s#\${installer_image}#${inst}#" -e 's#${install_disk}#/dev/vda#' -e 's#${data_disk_match}#disk.dev_path == "/dev/vdb" \&\& !system_disk#' "${ROOT}/talos/patches/common.yaml" > "${d}/common.yaml"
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
  # Drills A2 and B3 2026-12-10: the flag stays absent, so the 50 s default grace applies (see the controller manager's comment).
  [ "$(yq 'select(.kind == "KubeControllerManagerConfig") | .extraArgs.node-monitor-grace-period' "${d}/controlplane.yaml")" = null ]
  # Task 5c3: CoreDNS is GitOps's (gitops/coredns), so Talos must not render it.
  [ "$(yq 'select(.kind == "KubeCoreDNSConfig") | .enabled' "${d}/controlplane.yaml")" = false ]
}

# The ovh configs, rendered as talos/main.tf renders them (the local environment's Layer2VIPConfig document left out, the ovh patches added, each node's
# network document and hostname applied last), from fake inputs: documentation addresses and fake MACs. Nothing here is a real address.
@test "the three ovh node configs pass talosctl validate --mode cloud, with KubePrism on, the API address in both certificates, one private link and no ens3" {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  T="${ROOT}/.tools/bin/talosctl"
  P="${ROOT}/talos/patches"
  d="${BATS_TEST_TMPDIR}/ovh"
  mkdir -m 700 "${d}"
  inst="factory.talos.dev/installer/$(tr -d '[:space:]' < "${ROOT}/image/schematic.id"):$(tr -d '[:space:]' < "${ROOT}/image/talos-version")"
  cidr="$(tr -d '[:space:]' < "${ROOT}/pod-cidr")"
  gib="$(jq -r '[.[].data_disk_gib] | first' "${ROOT}/nodes.ovh.json")"
  sed -e "s#\${installer_image}#${inst}#" -e 's#\${install_disk}#/dev/vda#' -e "s#\${data_disk_match}#disk.size == ${gib}u * GiB \&\& !system_disk#" "${P}/common.yaml" > "${d}/common.yaml"
  sed -e "s#\${pod_cidr}#${cidr}#" -e "s#\${vip}#10.231.0.39#" "${P}/controlplane.yaml" | yq 'select(.kind != "Layer2VIPConfig")' > "${d}/controlplane-patch.yaml"
  sed -e 's#\${api_address}#203.0.113.9#' "${P}/ovh/controlplane.yaml" > "${d}/ovh-controlplane.yaml"
  yq -n '.apiVersion = "v1alpha1" | .kind = "KubeInlineManifestConfig" | .name = "cilium" | .manifest = load_str("'"${ROOT}"'/talos/manifests/cilium.yaml")' > "${d}/cilium.yaml"
  "${T}" gen secrets --output-file "${d}/secrets.yaml" > /dev/null 2>&1
  "${T}" gen config orrery https://203.0.113.9:6443 --with-secrets "${d}/secrets.yaml" --output-dir "${d}" --install-disk /dev/vda \
    --talos-version "$(tr -d '[:space:]' < "${ROOT}/image/talos-version")" \
    --kubernetes-version "$(tr -d '[:space:]' < "${ROOT}/image/kubernetes-version")" \
    --config-patch "@${d}/common.yaml" --config-patch "@${P}/logging.yaml" --config-patch "@${P}/kubelet.yaml" --config-patch "@${P}/ovh/cluster.yaml" \
    --config-patch-control-plane "@${d}/controlplane-patch.yaml" --config-patch-control-plane "@${d}/ovh-controlplane.yaml" --config-patch-control-plane "@${d}/cilium.yaml" \
    --config-patch-worker "@${P}/worker.yaml" > /dev/null 2>&1
  for i in 1 2 3; do
    sed -e "s#\${private_mac}#fa:16:3e:00:00:0${i}#" "${P}/ovh/network.yaml" > "${d}/net${i}.yaml"
    printf 'apiVersion: v1alpha1\nkind: HostnameConfig\nhostname: orrery-ovh-cp%s\nauto: off\n' "${i}" > "${d}/host${i}.yaml"
    "${T}" machineconfig patch "${d}/controlplane.yaml" --patch "@${d}/net${i}.yaml" --patch "@${d}/host${i}.yaml" --output "${d}/cp${i}.yaml"
    run "${T}" validate --mode cloud -c "${d}/cp${i}.yaml"
    echo "cp${i}: ${output}"
    [ "${status}" -eq 0 ]
    [ "$(yq 'select(.kind == "LinkAliasConfig" and .name == "private") | .selector.match' "${d}/cp${i}.yaml")" = "mac(link.permanent_addr) == \"fa:16:3e:00:00:0${i}\"" ]
    [ "$(yq 'select(.kind == "DHCPv4Config" and .name == "private") | .routeMetric' "${d}/cp${i}.yaml")" = null ]
    [ "$(yq 'select(.kind == "DHCPv4Config") | .name' "${d}/cp${i}.yaml")" = private ]
    [ "$(yq 'select(.kind == "LinkAliasConfig") | .name' "${d}/cp${i}.yaml")" = private ]
    [ "$(yq 'select(.machine) | .machine.certSANs[0]' "${d}/cp${i}.yaml")" = 203.0.113.9 ]
    ! grep -Eq '4096|public' "${d}/cp${i}.yaml"
    [ "$(yq 'select(.kind == "KubeAPIServerConfig") | .certExtraSANs[0]' "${d}/cp${i}.yaml")" = 203.0.113.9 ]
    [ "$(yq 'select(.kind == "KubeClusterConfig") | .endpoint' "${d}/cp${i}.yaml")" = https://203.0.113.9:6443 ]
    [ "$(yq 'select(.machine) | .cluster.etcd.advertisedSubnets[0]' "${d}/cp${i}.yaml")" = 10.232.0.0/24 ]
    [ "$(yq 'select(.kind == "KubeNodeConfig") | .nodeIP.validSubnets[0]' "${d}/cp${i}.yaml")" = 10.232.0.0/24 ]
    [ "$(yq 'select(.kind == "KubePrismConfig") | .port' "${d}/cp${i}.yaml")" = 7445 ]
    [ "$(yq 'select(.kind == "UserVolumeConfig") | .provisioning.diskSelector.match' "${d}/cp${i}.yaml")" = "disk.size == ${gib}u * GiB && !system_disk" ]
    ! grep -Eq 'ens3|Layer2VIPConfig' "${d}/cp${i}.yaml"
  done
  # A worker with the ovh cluster patch validates too (nothing in it is role-specific).
  run "${T}" validate --mode cloud -c "${d}/worker.yaml"
  echo "worker: ${output}"
  [ "${status}" -eq 0 ]
  [ "$(yq 'select(.kind == "KubePrismConfig") | .port' "${d}/worker.yaml")" = 7445 ]
}

@test "the log destinations are in the patches and still validate: json_lines to 127.0.0.1 for services, KmsgLogConfig for the kernel" {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  l="${ROOT}/talos/patches/logging.yaml"
  [ "$(yq 'select(.machine) | .machine.logging.destinations[0].format' "${l}")" = json_lines ]
  [[ "$(yq 'select(.machine) | .machine.logging.destinations[0].endpoint' "${l}")" == tcp://127.0.0.1:* ]]
  [ "$(yq 'select(.kind == "KmsgLogConfig") | .name' "${l}")" != "" ]
  [[ "$(yq 'select(.kind == "KmsgLogConfig") | .url' "${l}")" == tcp://127.0.0.1:* ]]
}

# gitops/coredns/service.yaml writes the kube-dns ClusterIP out (it is immutable on a live Service). Talos tells the kubelets the 10th address of the
# first service subnet, so the file is compared with the subnet in a config generated by this Talos version (the repo's patches do not set one).
@test "the kube-dns ClusterIP in gitops/coredns is the 10th address of the Talos config's service subnet" {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  T="${ROOT}/.tools/bin/talosctl"
  d="${BATS_TEST_TMPDIR}/dns"
  mkdir -m 700 "${d}"
  "${T}" gen secrets --output-file "${d}/secrets.yaml" > /dev/null 2>&1
  "${T}" gen config orrery https://10.231.0.11:6443 --with-secrets "${d}/secrets.yaml" --output-dir "${d}" \
    --talos-version "$(tr -d '[:space:]' < "${ROOT}/image/talos-version")" > /dev/null 2>&1
  subnet="$(yq 'select(.kind == "KubeNetworkConfig") | .serviceSubnets[0]' "${d}/controlplane.yaml")"
  want="$(python3 -I -c 'import ipaddress,sys; print(ipaddress.ip_network(sys.argv[1]).network_address + 10)' "${subnet}")"
  [ "$(yq '.spec.clusterIP' "${ROOT}/gitops/coredns/service.yaml")" = "${want}" ]
  [ "$(yq '.spec.clusterIPs[0]' "${ROOT}/gitops/coredns/service.yaml")" = "${want}" ]
}
