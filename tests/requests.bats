#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0

# scripts/check/requests.sh: every container of every shipped workload carries a memory request, apart from the documented allowlist
# (capacity/no-memory-request.tsv, and capacity/unrequested.tsv for what a chart cannot set). Why: a container with none is BestEffort for
# memory and is the first the kernel kills (records/03-upgrades.md, "The Gateway's CPU").

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  S="${ROOT}/scripts/check/requests.sh"
  FX="${BATS_TEST_DIRNAME}/fixtures/requests"
  export PATH="${ROOT}/.tools/bin:${PATH}"
  unset CI GITHUB_ACTIONS NO_COLOR
  : >"${BATS_TEST_TMPDIR}/empty.tsv"
}

@test "a workload whose containers all carry a memory request passes, init containers included" {
  ORRERY_REQUESTS_ALLOW="${BATS_TEST_TMPDIR}/empty.tsv" run --separate-stderr "${S}" "${FX}/ok.yaml"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"✓"* ]]
}

@test "a container with no memory request fails, named with its kind, workload and container; a CPU request alone does not count" {
  ORRERY_REQUESTS_ALLOW="${BATS_TEST_TMPDIR}/empty.tsv" run --separate-stderr "${S}" "${FX}/bad.yaml"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"DaemonSet kube-system/agent: container agent has no memory request"* ]]
  [[ "${stderr}" == *"DaemonSet kube-system/agent: container side has no memory request"* ]]
  [[ "${stderr}" == *"DaemonSet kube-system/agent: container setup has no memory request"* ]]
  [[ "${stderr}" != *"not-a-workload"* ]]
}

@test "an allowlisted container passes with its reason, the others still fail" {
  ORRERY_REQUESTS_ALLOW="${FX}/allow.tsv" run --separate-stderr "${S}" "${FX}/bad.yaml"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" != *"container side has no memory request"* ]]
  [[ "${stderr}" == *"container agent has no memory request"* ]]
}

@test "with --strict an allowlist line that matches nothing fails and is named (the full render uses it)" {
  ORRERY_REQUESTS_ALLOW="${FX}/allow.tsv" run --separate-stderr "${S}" --strict "${FX}/ok.yaml"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"allowlist: DaemonSet kube-system/agent side matches no container"* ]]
}

@test "the rendered Cilium manifest passes with the committed allowlist" {
  run --separate-stderr "${S}" "${ROOT}/talos/manifests/cilium.yaml"
  [ "${status}" -eq 0 ]
}

@test "an empty file is an error, not a pass" {
  : >"${BATS_TEST_TMPDIR}/none.yaml"
  run --separate-stderr "${S}" "${BATS_TEST_TMPDIR}/none.yaml"
  [ "${status}" -eq 1 ]
}
