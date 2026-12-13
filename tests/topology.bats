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
  while read -r ip; do [ "${ip}" != "${v}" ]; done < <(yq -p json '.[].ip' "${ROOT}/network/hosts.json")
  start="$(yq '.spec.blocks[0].start' "${ROOT}/gitops/cilium-config/pool.yaml")"
  stop="$(yq '.spec.blocks[0].stop' "${ROOT}/gitops/cilium-config/pool.yaml")"
  [ "${vi}" -lt "$(ip_int "${start}")" ] || [ "${vi}" -gt "$(ip_int "${stop}")" ]
}

# Cilium picks the lowest address as the node's fallback address (cilium v1.20.5 pkg/datapath/tables/node_address.go:661-703), so a VIP below a node IP becomes that node's address while the node holds it.
@test "the VIP is greater than every node IP, with room for 16 more nodes above the highest" {
  vi="$(ip_int "$(vip)")"
  max=0
  while read -r ip; do [ "$(ip_int "${ip}")" -lt "${vi}" ]; [ "$(ip_int "${ip}")" -gt "${max}" ] && max="$(ip_int "${ip}")"; done < <(yq -p json '.[].ip' "${ROOT}/network/hosts.json")
  [ "${vi}" -ge $((max + 17)) ]
}

@test "nodes.json: three control planes, 4 vCPU and 11264 MiB each" {
  [ "$(yq -p json 'length' "${ROOT}/nodes.json")" = 3 ]
  [ "$(yq -p json '[.[] | select(.role == "controlplane")] | length' "${ROOT}/nodes.json")" = 3 ]
  [ "$(yq -p json '[.[] | select(.vcpu == 4 and .memory_mib == 11264)] | length' "${ROOT}/nodes.json")" = 3 ]
}

@test "the L2 announcement policy selects the control planes and excludes only a node labelled orrery.lab/maintenance" {
  f="${ROOT}/gitops/cilium-config/l2-policy.yaml"
  [ "$(yq '.spec.nodeSelector.matchExpressions | length' "${f}")" = 1 ]
  [ "$(yq '.spec.nodeSelector.matchExpressions[0] | .key + " " + .operator' "${f}")" = "orrery.lab/maintenance DoesNotExist" ]
  [ "$(yq '.spec.nodeSelector.matchLabels' "${f}")" = null ]
  [ -z "$(yq '.. | select(tag == "!!str" and . == "node-role.kubernetes.io/control-plane")' "${f}")" ]
}

@test "no orrery-w1 or orrery-w2 in scripts/, gitops/, talos/, machines/ or docs/ (records/, tests/ and machines/tests keep the old topology)" {
  # Allowed: machines/tests (the tofu tests model a nodes file with workers, and the address plan keeps their slots).
  run grep -rnE --exclude-dir=tests 'orrery-w[12]' "${ROOT}/scripts" "${ROOT}/gitops" "${ROOT}/talos" "${ROOT}/machines" "${ROOT}/docs" "${ROOT}/README.md" "${ROOT}/Makefile"
  echo "${output}"
  [ "${status}" -eq 1 ]
}

@test "the Makefile passes NODES_FILE to the scripts as ORRERY_NODES_FILE, as an absolute path, only when NODES_FILE is given" {
  run make -s -n -C "${ROOT}" --no-print-directory -p NODES_FILE=tests/fixtures/nodes-grow.json help
  [[ "${output}" == *"ORRERY_NODES_FILE = ${ROOT}/tests/fixtures/nodes-grow.json"* || "${output}" == *"ORRERY_NODES_FILE := ${ROOT}/tests/fixtures/nodes-grow.json"* ]]
  run make -s -n -C "${ROOT}" --no-print-directory -p help
  [[ "${output}" != *"ORRERY_NODES_FILE :="* ]]
}

@test "the address plan: every node of nodes.json is in it, MACs and IPs are unique and inside node_subnet, and nodes.json has no address" {
  h="${ROOT}/network/hosts.json"
  [ "$(yq -p json 'length' "${h}")" = 5 ]
  [ "$(yq -p json '[.[].mac] | unique | length' "${h}")" = 5 ]
  [ "$(yq -p json '[.[].ip] | unique | length' "${h}")" = 5 ]
  [ "$(yq -p json '[.[] | select(.ip | test("^10\\.231\\.0\\."))] | length' "${h}")" = 5 ]
  for n in $(yq -p json 'keys | .[]' "${ROOT}/nodes.json"); do
    [ "$(yq -p json ".[] | select(.name == \"${n}\") | .name" "${h}")" = "${n}" ]
  done
  [ "$(yq -p json '[.[] | select(has("ip") or has("mac"))] | length' "${ROOT}/nodes.json")" = 0 ]
}

@test "the kubeconfig resource is replaced when the endpoint changes (replace_triggered_by the endpoint)" {
  grep -q 'replace_triggered_by = \[terraform_data.endpoint\]' "${ROOT}/talos/main.tf"
}
