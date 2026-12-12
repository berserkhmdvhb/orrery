#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# Step 7, task 5: the add-ons and the app on OVHcloud. Cilium's ovh render (addons/cilium/values-ovh.yaml over values.yaml, pinned in
# talos/manifests/cilium-ovh.yaml), the per-environment gitops (env passed by the root Application), all offline.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  export PATH="${ROOT}/.tools/bin:${PATH}"
  L="${ROOT}/talos/manifests/cilium.yaml"
  O="${ROOT}/talos/manifests/cilium-ovh.yaml"
}

cmv() { yq -N 'select(.kind == "ConfigMap" and .metadata.name == "cilium-config") | .data["'"$2"'"]' "$1"; }
apps() { helm template apps "${ROOT}/gitops/apps" --set repoURL=https://example.invalid/repo.git "$@"; }

@test "the ovh Cilium render has no L2 announcements and a host-network Gateway; the laptop's keeps L2 and has none" {
  [ -s "${O}" ]
  # with L2 off the chart leaves the key (and the lease settings) out of the ConfigMap
  [[ "$(cmv "${O}" enable-l2-announcements)" == null || "$(cmv "${O}" enable-l2-announcements)" == false ]]
  [ "$(grep -c 'l2-announcements' "${O}")" -eq 0 ] || [ "$(cmv "${O}" enable-l2-announcements)" = false ]
  [ "$(cmv "${O}" gateway-api-hostnetwork-enabled)" = true ]
  [ "$(cmv "${L}" enable-l2-announcements)" = true ]
  [ "$(cmv "${L}" gateway-api-hostnetwork-enabled)" = false ]
}

@test "the ovh Gateway's Envoy may bind 80 and 443 (NET_BIND_SERVICE kept)" {
  [ "$(cmv "${O}" envoy-keep-cap-netbindservice)" = true ]
  [ "$(yq -N 'select(.kind == "DaemonSet" and .metadata.name == "cilium-envoy") | .spec.template.spec.containers[0].securityContext.capabilities.add | contains(["NET_BIND_SERVICE"])' "${O}")" = true ]
}

@test "ovh: native routing and WireGuard exactly as on the laptop, and nothing else of the Cilium config differs but L2, the Gateway and Envoy's capability" {
  for k in routing-mode enable-wireguard ipv4-native-routing-cidr auto-direct-node-routes kube-proxy-replacement datapath-mode; do
    [ "$(cmv "${O}" "${k}")" = "$(cmv "${L}" "${k}")" ]
  done
  [ "$(cmv "${O}" routing-mode)" = native ]
  [ "$(cmv "${O}" enable-wireguard)" = true ]
  d="$(diff <(yq -N 'select(.kind == "ConfigMap" and .metadata.name == "cilium-config") | .data | keys | .[]' "${L}" | sort) \
    <(yq -N 'select(.kind == "ConfigMap" and .metadata.name == "cilium-config") | .data | keys | .[]' "${O}" | sort) | grep '^[<>]' | sort | tr '\n' ' ' || true)"
  [ "${d}" = "< enable-l2-announcements < l2-announcements-lease-duration < l2-announcements-renew-deadline < l2-announcements-retry-period " ]
}

@test "talos/main.tf takes the ovh Cilium render on ovh and the laptop's otherwise" {
  grep -qF 'manifests/${local.ovh ? "cilium-ovh" : "cilium"}.yaml' "${ROOT}/talos/main.tf"
}

@test "the apps chart passes env on: default laptop, and every valueFiles list ends with values/<env>/<app>.yaml, ignoring a missing one" {
  [ "$(yq '.env' "${ROOT}/gitops/apps/values.yaml")" = laptop ]
  for e in laptop ovh; do
    out="$(apps --set env="${e}")"
    n=0
    for f in "${ROOT}"/gitops/apps/templates/*.yaml; do
      a="$(yq 'select(.kind == "Application") | .metadata.name' "${f}")"
      [ -n "${a}" ] && [ "${a}" != '---' ] || continue
      last="$(yq 'select(.metadata.name == "'"${a}"'") | (.spec.sources // [.spec.source])[] | select(.helm.valueFiles) | .helm.valueFiles[-1]' <<<"${out}")"
      [ -n "${last}" ] || continue
      n=$((n + 1))
      [ "${last}" = "\$values/gitops/values/${e}/${f##*/}" ]
      [ "$(yq 'select(.metadata.name == "'"${a}"'") | (.spec.sources // [.spec.source]) | .[] | select(.helm.valueFiles) | .helm.ignoreMissingValueFiles' <<<"${out}")" = true ]
    done
    [ "${n}" -ge 12 ]
  done
}

@test "gitops/values/ovh exists and says why it holds no value file" {
  [ -d "${ROOT}/gitops/values/ovh" ]
  [ -s "${ROOT}/gitops/values/ovh/README.md" ]
  [ -z "$(ls "${ROOT}"/gitops/values/ovh/*.yaml 2>/dev/null)" ]
}

@test "root.yaml carries the env parameter (laptop), and gitops.sh up overwrites it from ORRERY_ENV" {
  [ "$(yq '.spec.source.helm.parameters[] | select(.name == "env") | .value' "${ROOT}/gitops/root.yaml")" = laptop ]
  grep -q 'strenv(E)' "${ROOT}/scripts/gitops.sh"
  grep -qE 'ORRERY_ENV' "${ROOT}/scripts/gitops.sh"
}

@test "ovh: cilium-config's Application points at a directory with no manifest; the laptop's at the pool and the policy" {
  [ "$(apps | yq 'select(.metadata.name == "cilium-config") | .spec.source.path')" = gitops/cilium-config ]
  p="$(apps --set env=ovh | yq 'select(.metadata.name == "cilium-config") | .spec.source.path')"
  [ "${p}" = gitops/cilium-config/ovh ]
  [ -d "${ROOT}/${p}" ]
  [ -z "$(ls "${ROOT}/${p}"/*.y*ml 2>/dev/null)" ]
  [ "$(printf '%s\n' "${ROOT}"/gitops/cilium-config/*.yaml | wc -l)" -eq 2 ]
}

@test "ovh has no CiliumL2AnnouncementPolicy and no CiliumLoadBalancerIPPool in any directory an ovh Application reads" {
  run grep -rlE 'kind: (CiliumL2AnnouncementPolicy|CiliumLoadBalancerIPPool)' "${ROOT}/gitops/cilium-config/ovh" "${ROOT}/gitops/gateway/ovh"
  [ "${status}" -eq 1 ]
}

@test "the gateway Application: the laptop's source is as at 8be8a28 (path gitops/gateway, no directory block); ovh's path ends in /ovh" {
  [ "$(apps | yq 'select(.metadata.name == "gateway") | .spec.source.path')" = gitops/gateway ]
  [ "$(apps | yq 'select(.metadata.name == "gateway") | .spec.source | has("directory")')" = false ]
  [ "$(apps --set env=ovh | yq 'select(.metadata.name == "gateway") | .spec.source.path')" = gitops/gateway/ovh ]
  [ "$(apps --set env=ovh | yq 'select(.metadata.name == "gateway") | .spec.source | has("directory")')" = false ]
}

@test "gitops/gateway/ovh holds every file of gitops/gateway: ca.yaml identical, gateway.yaml the same documents" {
  [ "$(find "${ROOT}/gitops/gateway" -maxdepth 1 -type f -printf '%f\n' | sort)" = "$(find "${ROOT}/gitops/gateway/ovh" -maxdepth 1 -type f -printf '%f\n' | sort)" ]
  cmp "${ROOT}/gitops/gateway/ca.yaml" "${ROOT}/gitops/gateway/ovh/ca.yaml"
}

@test "the laptop's rendered child Applications differ from 8be8a28's only by the values/laptop file entries and ignoreMissingValueFiles" {
  git -C "${ROOT}" cat-file -e 8be8a28:gitops/apps/Chart.yaml 2>/dev/null || skip "8be8a28 is not in this clone"
  old="${BATS_TEST_TMPDIR}/old"
  mkdir -p "${old}"
  git -C "${ROOT}" archive 8be8a28 gitops/apps | tar -x -C "${old}"
  helm template apps "${old}/gitops/apps" --set repoURL=https://example.invalid/repo.git > "${old}/render.yaml"
  apps > "${BATS_TEST_TMPDIR}/new.yaml"
  # one JSON line per document; take the added entries out of the new render and it must equal the old one
  yq -o=json -I0 '.' "${old}/render.yaml" > "${old}/old.json"
  yq -o=json -I0 '.' "${BATS_TEST_TMPDIR}/new.yaml" | sed -E 's|,"\$values/gitops/values/laptop/[^"]*"||g; s|,"ignoreMissingValueFiles":true||g' > "${old}/new.json"
  cmp "${old}/old.json" "${old}/new.json"
  [ "$(grep -c 'values/laptop/' "${BATS_TEST_TMPDIR}/new.yaml")" -eq 12 ]
  [ "$(grep -c 'ignoreMissingValueFiles: true' "${BATS_TEST_TMPDIR}/new.yaml")" -eq 12 ]
}

@test "the ovh Gateway has no static address, and is the laptop's Gateway file otherwise (same documents, minus spec.addresses)" {
  [ "$(yq 'select(.kind == "Gateway") | .spec.addresses' "${ROOT}/gitops/gateway/ovh/gateway.yaml")" = null ]
  [ "$(yq 'select(.kind == "Gateway") | .spec.addresses[0].value' "${ROOT}/gitops/gateway/gateway.yaml")" = 10.231.0.210 ]
  [ "$(yq -o=json -I0 'del(select(.kind == "Gateway") | .spec.addresses)' "${ROOT}/gitops/gateway/gateway.yaml")" = "$(yq -o=json -I0 '.' "${ROOT}/gitops/gateway/ovh/gateway.yaml")" ]
}

@test "gitops-lint renders both environments and checks ovh for no L2 pool or policy and no static Gateway address" {
  f="${ROOT}/scripts/check/gitops-lint.sh"
  grep -q 'FLOOR_OVH_DIRS' "${f}"
  grep -q 'ORRERY_ENV=ovh' "${f}"
  grep -q 'CiliumL2AnnouncementPolicy' "${f}"
  grep -q 'CiliumLoadBalancerIPPool' "${f}"
  grep -q 'FLOOR_DIRS=44' "${f}"
  grep -q 'FLOOR_RENDER=439' "${f}"
  grep -q 'FLOOR_APPS=21' "${f}"
}
