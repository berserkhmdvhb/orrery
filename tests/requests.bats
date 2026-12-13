#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0

# scripts/check/requests.sh: every container of every shipped workload carries a memory request and a CPU request, apart from the documented
# allowlists (capacity/no-memory-request.tsv, capacity/no-cpu-request.tsv, and capacity/unrequested.tsv for what a chart cannot set). Why: a
# container with no memory request is BestEffort and the first the kernel kills; with no CPU request it gets the minimum cpu.weight
# (records/0003-upgrades.md, "The Gateway's CPU").

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  S="${ROOT}/scripts/check/requests.sh"
  FX="${BATS_TEST_DIRNAME}/fixtures/requests"
  export PATH="${ROOT}/.tools/bin:${PATH}"
  unset CI GITHUB_ACTIONS NO_COLOR
  : >"${BATS_TEST_TMPDIR}/empty.tsv"
  export ORRERY_REQUESTS_CPU_ALLOW_FILE="${BATS_TEST_TMPDIR}/empty.tsv"
}

@test "a workload whose containers all carry a memory request passes, init containers included" {
  ORRERY_REQUESTS_ALLOW_FILE="${BATS_TEST_TMPDIR}/empty.tsv" run --separate-stderr "${S}" "${FX}/pass-all-requests.yaml"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"✓"* ]]
}

@test "a container with no memory request fails, named with its kind, workload and container; a CPU request alone does not count" {
  ORRERY_REQUESTS_ALLOW_FILE="${BATS_TEST_TMPDIR}/empty.tsv" run --separate-stderr "${S}" "${FX}/fail-missing-requests.yaml"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"DaemonSet kube-system/agent: container agent has no memory request"* ]]
  [[ "${stderr}" == *"DaemonSet kube-system/agent: container side has no memory request"* ]]
  [[ "${stderr}" == *"DaemonSet kube-system/agent: container setup has no memory request"* ]]
  [[ "${stderr}" != *"not-a-workload"* ]]
}

@test "a container with no CPU request fails, named with its kind, workload and container; a memory request alone does not count" {
  ORRERY_REQUESTS_ALLOW_FILE="${FX}/allow-memory.tsv" run --separate-stderr "${S}" "${FX}/fail-missing-requests.yaml"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"DaemonSet kube-system/agent: container mem has no CPU request"* ]]
  [[ "${stderr}" == *"DaemonSet kube-system/agent: container side has no CPU request"* ]]
  [[ "${stderr}" != *"container agent has no CPU request"* ]]
}

@test "a CPU-allowlisted container passes; the memory allowlist does not cover CPU, and the CPU one does not cover memory" {
  ORRERY_REQUESTS_ALLOW_FILE="${FX}/allow-memory.tsv" ORRERY_REQUESTS_CPU_ALLOW_FILE="${FX}/allow-cpu.tsv" run --separate-stderr "${S}" "${FX}/fail-missing-requests.yaml"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" != *"container side has no CPU request"* ]]
  [[ "${stderr}" != *"container setup has no CPU request"* ]]
  [[ "${stderr}" == *"container mem has no CPU request"* ]]
  ORRERY_REQUESTS_ALLOW_FILE="${BATS_TEST_TMPDIR}/empty.tsv" ORRERY_REQUESTS_CPU_ALLOW_FILE="${FX}/allow-cpu.tsv" run --separate-stderr "${S}" "${FX}/fail-missing-requests.yaml"
  [[ "${stderr}" == *"container side has no memory request"* ]]
}

@test "with --strict a CPU allowlist line that matches nothing fails and is named" {
  ORRERY_REQUESTS_ALLOW_FILE="${BATS_TEST_TMPDIR}/empty.tsv" ORRERY_REQUESTS_CPU_ALLOW_FILE="${FX}/allow-cpu.tsv" run --separate-stderr "${S}" --strict "${FX}/pass-all-requests.yaml"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"CPU allowlist: DaemonSet kube-system/agent side matches no container"* ]]
  [[ "${stderr}" != *"memory allowlist"* ]]
}

@test "an allowlisted container passes with its reason, the others still fail" {
  ORRERY_REQUESTS_ALLOW_FILE="${FX}/allow-memory.tsv" run --separate-stderr "${S}" "${FX}/fail-missing-requests.yaml"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" != *"container side has no memory request"* ]]
  [[ "${stderr}" == *"container agent has no memory request"* ]]
}

@test "with --strict an allowlist line that matches nothing fails and is named (the full render uses it)" {
  ORRERY_REQUESTS_ALLOW_FILE="${FX}/allow-memory.tsv" run --separate-stderr "${S}" --strict "${FX}/pass-all-requests.yaml"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"allowlist: DaemonSet kube-system/agent side matches no container"* ]]
}

@test "the rendered Cilium manifest passes with the committed allowlists" {
  unset ORRERY_REQUESTS_CPU_ALLOW_FILE
  run --separate-stderr "${S}" "${ROOT}/talos/manifests/cilium.yaml"
  [ "${status}" -eq 0 ]
}

@test "an empty file is an error, not a pass" {
  : >"${BATS_TEST_TMPDIR}/none.yaml"
  run --separate-stderr "${S}" "${BATS_TEST_TMPDIR}/none.yaml"
  [ "${status}" -eq 1 ]
}
