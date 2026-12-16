#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0

# scripts/nodes.sh remove NODE, against the model cluster of tests/stubs/nodes (kubectl, kubectl-cnpg and talosctl are stubs that
# record their calls). The goldens are the whole call sequence of a worker, a control plane with a standby instance, and a node
# holding the primary.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  NODES="${ROOT}/scripts/nodes.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs/nodes"
  unset CI GITHUB_ACTIONS DRY_RUN NO_COLOR
  export ORRERY_YES=1 ORRERY_NODE_POLL_SECONDS=0 ORRERY_NODE_TIMEOUT_SECONDS=2 ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh"
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.local/state/orrery/local"
  : > "${BATS_TEST_TMPDIR}/calls"
}

calls() { cat "${BATS_TEST_TMPDIR}/calls"; }

norm() { sed -e "s#${BATS_TEST_TMPDIR}#<TMP>#g" -e "s#${ROOT}#<REPO>#g"; }

# golden NAME: compare stdin with tests/golden/NAME (or rewrite it under UPDATE_GOLDEN=1).
golden() {
  local f="${BATS_TEST_DIRNAME}/golden/$1"
  if [ -n "${UPDATE_GOLDEN:-}" ]; then norm > "${f}"; return 0; fi
  norm | diff -u "${f}" -
}

# writes: the calls that change something (reads are not part of the contract of an order).
writes() { calls | grep -E ' (cordon|drain|patch|delete|promote|destroy|reset|label) '; }

@test "nodes.sh -h describes the script and exits 0" {
  run "${NODES}" -h
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"nodes.sh"* && "${output}" == *"remove NODE"* && "${output}" == *"Exit codes"* ]]
}

@test "nodes.sh with no subcommand or an unknown one is a usage error (exit 2)" {
  run "${NODES}"
  [ "${status}" -eq 2 ]
  run "${NODES}" frobnicate
  [ "${status}" -eq 2 ]
  run "${NODES}" remove
  [ "${status}" -eq 2 ]
}

@test "remove refuses a name that is not an orrery- node, before reading the cluster" {
  run "${NODES}" remove kind-control-plane
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*"orrery-"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "remove refuses an orrery- name that is not a Node of the cluster, and changes nothing" {
  run "${NODES}" remove orrery-w9
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ orrery-w9 is not a node of this cluster"* ]]
  [ -z "$(writes)" ]
}

@test "remove refuses the last etcd member, and changes nothing" {
  STUB_ETCD_MEMBERS=orrery-cp1 run "${NODES}" remove orrery-cp1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ orrery-cp1 is the last etcd member"* ]]
  [ -z "$(writes)" ]
}

@test "remove refuses while another etcd member is unhealthy, naming it, and changes nothing" {
  STUB_ETCD_UNHEALTHY=10.231.0.12 run "${NODES}" remove orrery-cp3
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ the etcd member orrery-cp2 is unhealthy"* ]]
  [ -z "$(writes)" ]
}

@test "remove refuses while another Node is NotReady, naming it, and changes nothing" {
  STUB_NOT_READY=orrery-cp2 run "${NODES}" remove orrery-w1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ the node orrery-cp2 is NotReady"* ]]
  [ -z "$(writes)" ]
}

@test "remove asks first: with no terminal and no ORRERY_YES it exits 2 and changes nothing" {
  unset ORRERY_YES
  run "${NODES}" remove orrery-w1 < /dev/null
  [ "${status}" -eq 2 ]
  [ -z "$(writes)" ]
}

@test "remove under DRY_RUN=1 prints the writes and runs none" {
  DRY_RUN=1 run "${NODES}" remove orrery-w1
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"▶"*cordon* ]]
  [ -z "$(writes)" ]
}

@test "remove a worker holding no database instance: cordon, evict from Longhorn, drain, delete (no etcd, no database calls)" {
  run "${NODES}" remove orrery-w1
  echo "${output}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ orrery-w1 is removed from the cluster"* ]]
  [[ "$(calls)" != *talosctl*reset* && "$(calls)" != *kubectl-cnpg* ]]
  writes | golden nodes-remove-worker.calls
}

@test "remove a control plane holding a standby instance: destroy the instance, evict, drain, leave etcd, delete" {
  run "${NODES}" remove orrery-cp2
  echo "${output}"
  [ "${status}" -eq 0 ]
  [[ "$(calls)" != *promote* ]]
  writes | golden nodes-remove-controlplane.calls
}

@test "remove the node holding the primary: promote the other instance first, then destroy the old one" {
  run "${NODES}" remove orrery-cp1
  echo "${output}"
  [ "${status}" -eq 0 ]
  writes | golden nodes-remove-primary.calls
  [ "$(writes | grep -n promote | cut -d: -f1)" -lt "$(writes | grep -n destroy | cut -d: -f1)" ]
}

@test "remove waits for the database to have two ready instances again, and for Longhorn to hold no replica on the node" {
  run "${NODES}" remove orrery-cp2
  [ "${status}" -eq 0 ]
  [ "$(calls | grep -c 'readyInstances')" -ge 2 ]
  last_replica_read=$(calls | grep -n 'get replicas.longhorn.io' | tail -1 | cut -d: -f1)
  drain=$(calls | grep -n ' drain ' | cut -d: -f1)
  [ "${last_replica_read}" -lt "${drain}" ]
}

@test "remove: a wait that runs out of time exits 124" {
  ORRERY_NODE_TIMEOUT_SECONDS=0 run "${NODES}" remove orrery-cp2
  [ "${status}" -eq 124 ]
  [[ "${output}" == *"timed out after 0s waiting until app-db holds no instance on orrery-cp2"* ]]
}

@test "remove without an app-db Cluster skips the database steps" {
  STUB_NO_DB=1 run "${NODES}" remove orrery-w1
  [ "${status}" -eq 0 ]
  [[ "$(calls)" != *kubectl-cnpg* ]]
}

@test "every kubectl and talosctl call passes --kubeconfig or --talosconfig explicitly" {
  run "${NODES}" remove orrery-cp2
  [ "${status}" -eq 0 ]
  [ -z "$(calls | grep '^kubectl ' | grep -v -- '--kubeconfig' || true)" ]
  [ -z "$(calls | grep '^kubectl-cnpg ' | grep -v -- '--kubeconfig' || true)" ]
  [ -z "$(calls | grep '^talosctl ' | grep -v -- '--talosconfig' || true)" ]
}

@test "kubectl-cnpg sees the orrery KUBECONFIG and TALOSCONFIG, not the caller's" {
  KUBECONFIG=/some/other/cluster TALOSCONFIG=/some/other/talos run "${NODES}" remove orrery-cp1
  [ "${status}" -eq 0 ]
  [ "$(sort -u "${BATS_TEST_TMPDIR}/cnpg-env")" = "KUBECONFIG=${HOME}/.local/state/orrery/local/kubeconfig TALOSCONFIG=${HOME}/.local/state/orrery/local/talosconfig" ]
}

@test "a failing run prints the ✗ failed line with its exit status and exits with it; a passing run prints no ✗" {
  run "${NODES}" remove orrery-cp1
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓"* && "${output}" != *"✗"* ]]
  mkdir -p "${BATS_TEST_TMPDIR}/failstub"
  printf '#!/bin/bash\ncase " $* " in *" drain "*) echo "error: drain failed" >&2; exit 7 ;; esac\nexec "%s/stubs/nodes/kubectl" "$@"\n' "${BATS_TEST_DIRNAME}" >"${BATS_TEST_TMPDIR}/failstub/kubectl"
  chmod +x "${BATS_TEST_TMPDIR}/failstub/kubectl"
  stub_path "${BATS_TEST_TMPDIR}/failstub" "${BATS_TEST_DIRNAME}/stubs/nodes"
  run "${NODES}" remove orrery-cp1
  [ "${status}" -eq 7 ]
  [[ "${output}" == *"✗ nodes.sh failed (exit 7, "* ]]
}

@test "reboot without --node names the make variable too" {
  run -2 --separate-stderr "${ROOT}/scripts/nodes.sh" reboot
  [[ "${stderr}" == *"reboot needs --node NODE (with make: NODE=NODE)"* ]]
  [[ "${stderr}" != *"Common options:"* ]]
}

@test "remove with -v shows each talosctl and kubectl read as a ▷ line; without -v none" {
  STUB_ETCD_UNHEALTHY=10.231.0.12 run --separate-stderr "${NODES}" -v remove orrery-cp3
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"▷ kubectl "*"get nodes"* ]]
  [[ "${stderr}" == *"▷ talosctl "*"etcd members"* ]]
  [[ "${stderr}" == *"▷ talosctl "*"etcd status"* ]]
  STUB_ETCD_UNHEALTHY=10.231.0.12 run --separate-stderr "${NODES}" remove orrery-cp3
  [[ "${stderr}" != *"▷"* ]]
}
