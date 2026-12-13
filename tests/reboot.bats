#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# scripts/nodes.sh reboot --node NODE: the planned reboot, drained like an upgrade step (the code is shared: scripts/lib/rolling.sh). Same model
# cluster as tests/upgrade.bats (tests/stubs/upgrade). A bare `talosctl reboot` stays the drill for an unplanned reboot.

bats_require_minimum_version 1.5.0

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  NODES="${ROOT}/scripts/nodes.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs/upgrade"
  unset CI GITHUB_ACTIONS DRY_RUN NO_COLOR
  export ORRERY_YES=1 ORRERY_NODE_POLL_SECONDS=0 ORRERY_NODE_TIMEOUT_SECONDS=2 ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh"
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.local/state/orrery/local"
  : > "${BATS_TEST_TMPDIR}/calls"
}

calls() { cat "${BATS_TEST_TMPDIR}/calls"; }
norm() { sed -e "s#${BATS_TEST_TMPDIR}#<TMP>#g" -e "s#${ROOT}#<REPO>#g"; }
golden() {
  local f="${BATS_TEST_DIRNAME}/golden/$1"
  if [ -n "${UPDATE_GOLDEN:-}" ]; then norm > "${f}"; return 0; fi
  norm | diff -u "${f}" -
}
writes() { calls | grep -E ' (drain|uncordon|reboot|promote|label) '; }

@test "reboot NODE: primary switched over, L2 handed off, drain, reboot, wait, uncordon, label removed (the node holding the primary)" {
  run "${NODES}" reboot --node orrery-cp1
  echo "${output}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓"* ]]
  writes | golden nodes-reboot.calls
}

@test "reboot NODE of a node without the primary is the same sequence" {
  run "${NODES}" reboot --node orrery-cp3
  [ "${status}" -eq 0 ]
  writes | grep -q 'drain orrery-cp3 '
  writes | grep -q 'talosctl .*--nodes 10.231.0.13 --endpoints 10.231.0.11 reboot'
}

@test "reboot refuses, changing nothing, when a node is NotReady, an etcd member is unhealthy or an Application is not Healthy" {
  STUB_NOT_READY=orrery-cp2 run "${NODES}" reboot --node orrery-cp1
  [ "${status}" -eq 1 ]
  [ -z "$(writes)" ]
  STUB_ETCD_UNHEALTHY=10.231.0.12 run "${NODES}" reboot --node orrery-cp1
  [ "${status}" -eq 1 ]
  [ -z "$(writes)" ]
  STUB_APP_UNHEALTHY=root run "${NODES}" reboot --node orrery-cp1
  [ "${status}" -eq 1 ]
  [ -z "$(writes)" ]
}

@test "reboot refuses a name that is not a Node of the cluster" {
  run "${NODES}" reboot --node orrery-cp9
  [ "${status}" -eq 1 ]
  [ -z "$(writes)" ]
}

@test "a failed reboot names the node left cordoned and how to go on" {
  STUB_REBOOT_FAILS=1 run "${NODES}" reboot --node orrery-cp1
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"orrery-cp1 is left cordoned"* && "${output}" == *"uncordon orrery-cp1"* ]]
}

@test "make nodes-reboot without NODE fails with the usage, and changes nothing" {
  run make -C "${ROOT}" nodes-reboot
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"Usage: scripts/nodes.sh"* ]]
  [ -z "$(writes)" ]
}

@test "the old positional NODE and make reboot still work, each with the ⚠ once" {
  unset ORRERY_RENAMES_WARNED
  run --separate-stderr "${NODES}" reboot orrery-cp3
  [ "${status}" -eq 0 ]
  writes | grep -q 'talosctl .*--nodes 10.231.0.13 --endpoints 10.231.0.11 reboot'
  [ "$(grep -cF '⚠ reboot NODE is now reboot --node NODE; reboot NODE stops working on 2027-01-15' <<< "${stderr}")" -eq 1 ]
  run --separate-stderr make -C "${ROOT}" -n reboot NODE=orrery-cp1
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'scripts/nodes.sh reboot --node "orrery-cp1"'* ]]
  [ "$(grep -cF '⚠ make reboot is now make nodes-reboot' <<< "${output}${stderr}")" -eq 1 ]
}
