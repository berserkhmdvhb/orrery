#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# Step 6, Task 1: three control planes behind a shared VIP. The VIP's one source is the talos root's variable `vip`
# (talos/variables.tf); the network facts it must fit are machines/main.tf's locals and the pool in gitops/.

setup() { ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"; }

# local_value NAME: the string a machines/main.tf local is set to.
local_value() { sed -n "s/^  $1 *= *\"\([^\"]*\)\".*/\1/p" "${ROOT}/machines/main.tf" | head -1; }
ip_int() { local IFS=.; read -r a b c d <<<"$1"; echo $((a << 24 | b << 16 | c << 8 | d)); }
vip() { sed -n '/^variable "vip"/,/^}/p' "${ROOT}/talos/variables.tf" | sed -n 's/^ *default *= *"\([^"]*\)".*/\1/p'; }

@test "the vip variable has a default" {
  [ -n "$(vip)" ]
}

@test "the VIP is inside node_subnet, outside the DHCP range, not a node IP and outside orrery-pool" {
  v="$(vip)"
  subnet="$(local_value node_subnet)"
  [ "${subnet}" = 10.231.0.0/24 ]
  [ "${v%.*}" = "${subnet%.*}" ]
  vi="$(ip_int "${v}")"
  [ "${vi}" -lt "$(ip_int "$(local_value dhcp_start)")" ] || [ "${vi}" -gt "$(ip_int "$(local_value dhcp_end)")" ]
  while read -r ip; do [ "${ip}" != "${v}" ]; done < <(yq -p json '.[].ip' "${ROOT}/nodes.json")
  start="$(yq '.spec.blocks[0].start' "${ROOT}/gitops/cilium-config/pool.yaml")"
  stop="$(yq '.spec.blocks[0].stop' "${ROOT}/gitops/cilium-config/pool.yaml")"
  [ "${vi}" -lt "$(ip_int "${start}")" ] || [ "${vi}" -gt "$(ip_int "${stop}")" ]
}

@test "nodes.json: three control planes, 4 vCPU and 10240 MiB each" {
  [ "$(yq -p json 'length' "${ROOT}/nodes.json")" = 3 ]
  [ "$(yq -p json '[.[] | select(.role == "controlplane")] | length' "${ROOT}/nodes.json")" = 3 ]
  [ "$(yq -p json '[.[] | select(.vcpu == 4 and .memory_mib == 10240)] | length' "${ROOT}/nodes.json")" = 3 ]
}

@test "the L2 announcement policy does not exclude control plane nodes (every node is one)" {
  [ "$(yq '.spec.nodeSelector' "${ROOT}/gitops/cilium-config/l2-policy.yaml")" = null ]
  [ -z "$(grep 'DoesNotExist' "${ROOT}/gitops/cilium-config/l2-policy.yaml" || true)" ]
}

@test "no orrery-w1 or orrery-w2 in scripts/, gitops/, talos/, machines/ or docs/ (records/ and tests/ keep the old topology)" {
  run grep -rnE 'orrery-w[12]' "${ROOT}/scripts" "${ROOT}/gitops" "${ROOT}/talos" "${ROOT}/machines" "${ROOT}/docs" "${ROOT}/README.md" "${ROOT}/Makefile"
  echo "${output}"
  [ "${status}" -eq 1 ]
}

@test "the Makefile passes NODES to the scripts as ORRERY_NODES, as an absolute path, only when NODES is given" {
  run make -s -n -C "${ROOT}" --no-print-directory -p NODES=tests/fixtures/nodes-grow.json help
  [[ "${output}" == *"ORRERY_NODES = ${ROOT}/tests/fixtures/nodes-grow.json"* || "${output}" == *"ORRERY_NODES := ${ROOT}/tests/fixtures/nodes-grow.json"* ]]
  run make -s -n -C "${ROOT}" --no-print-directory -p help
  [[ "${output}" != *"ORRERY_NODES :="* ]]
}
