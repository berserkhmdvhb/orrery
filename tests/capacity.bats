#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# scripts/capacity.sh (make capacity): a read-only look at what the nodes can hold. Fixtures in tests/fixtures/capacity/<case>: three nodes of
# 8000 MiB, answered through the kubectl stub (STUB_CAPACITY_DIR). Why it exists: records/03-upgrades.md, "Requests match reality".

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  CAP="${ROOT}/scripts/capacity.sh"
  export PATH="${BATS_TEST_DIRNAME}/stubs:${PATH}"
  unset CI GITHUB_ACTIONS DRY_RUN NO_COLOR
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.local/state/orrery"
  : > "${BATS_TEST_TMPDIR}/calls"
}

cap() { STUB_CAPACITY_DIR="${BATS_TEST_DIRNAME}/fixtures/capacity/$1" run --separate-stderr "${CAP}" "${@:2}"; }

@test "requests that fit with any one node down: a ✓ for each node, a table of allocatable, requests and use, exit 0" {
  cap fits
  [ "${status}" -eq 0 ]
  for n in n1 n2 n3; do [[ "${stderr}" == *"✓ all requests fit with orrery-${n} down"* ]]; done
  # n1: apiserver 1000 + cilium 1000 + web 1000 = 3000 MiB requested, 8000 allocatable, working set 3 x 950
  [[ "${stderr}" == *"orrery-n1"*"8000"*"3000"*"2850"* ]]
  [[ "${stderr}" == *"✓ requests cover the p95 of use"* ]]
}

@test "with orrery-n1 down the others hold their own Pods plus the Pods of n1 that can move; DaemonSet and static Pods stay with their node" {
  cap nofit
  [ "${status}" -eq 1 ]
  # n2 + n3 hold 8000 each; n1's big Pod (6000) moves, its static and DaemonSet Pods (2000) do not: 22000 against 16000
  [[ "${stderr}" == *"✗ all requests fit with orrery-n1 down: 22000 MiB of requests, 16000 MiB allocatable on the other nodes"* ]]
  [[ "${stderr}" == *"✗ all requests fit with orrery-n3 down"* ]]
}

@test "a request far from use is named with its Pod, request and use; a Pod under 100 MiB and a request equal to the limit are not" {
  cap off-use
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ requests cover the p95 of use: app/heavy-1 heavy asks 100 MiB and its p95 is 600 MiB"* ]]
  [[ "${stderr}" != *"tiny"* ]]
  [[ "${stderr}" != *"pinned"* ]]
  [[ "${stderr}" == *"✓ all requests fit with orrery-n1 down"* ]]
}

@test "a container with under 1 h of history is not judged (–), and is counted" {
  d="${BATS_TEST_TMPDIR}/fx"
  cp -r "${BATS_TEST_DIRNAME}/fixtures/capacity/off-use" "${d}"
  # heavy-1 is 600 s old: its p95 says nothing yet
  jq '(.data.result[] | select(.metric.pod == "heavy-1") | .value[1]) = "600"' "${d}/prom-age.json" > "${d}/a.json" && mv "${d}/a.json" "${d}/prom-age.json"
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"✓ requests cover the p95 of use (7 containers with a p95 of 100 MiB or more checked over a history of"*"1 with under 1 h of history not judged (–)"* ]]
}

@test "the use check judges the request against the p95 from Prometheus, not the sample of the moment" {
  d="${BATS_TEST_TMPDIR}/fx"
  cp -r "${BATS_TEST_DIRNAME}/fixtures/capacity/off-use" "${d}"
  # the kubelet's sample of heavy-1 is 600 MiB, but its p95 over its life is 100 MiB: the request of 100 covers it
  jq '(.data.result[] | select(.metric.pod == "heavy-1") | .value[1]) = "104857600"' "${d}/prom-p95.json" > "${d}/a.json" && mv "${d}/a.json" "${d}/prom-p95.json"
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
}

@test "a request above 1.5 x the p95 is a warning, not a failure: the exit is 0, and the history and the rule are printed" {
  d="${BATS_TEST_TMPDIR}/fx"
  cp -r "${BATS_TEST_DIRNAME}/fixtures/capacity/off-use" "${d}"
  # heavy-1 uses a p95 of 110 MiB (115343360) and asks 250Mi: 2.3 x
  jq '(.data.result[] | select(.metric.pod == "heavy-1") | .value[1]) = "115343360"' "${d}/prom-p95.json" > "${d}/a.json" && mv "${d}/a.json" "${d}/prom-p95.json"
  jq '(.items[] | select(.metadata.name == "heavy-1") | .spec.containers[0].resources) = {requests: {memory: "250Mi"}}' "${d}/pods.json" > "${d}/a.json" && mv "${d}/a.json" "${d}/pods.json"
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"warning: app/heavy-1 heavy asks 250 MiB, 2.3 x its p95 of 110 MiB"* ]]
  [[ "${stderr}" == *"✓ requests cover the p95 of use ("* ]]
  [[ "${stderr}" == *"fails when the p95 is above the request, warns above 1.5 x"* ]]
  [[ "${stderr}" == *"history"*"h"* ]]
}

@test "a request a little above the p95 (up to 1.5 x) is neither a warning nor a failure" {
  d="${BATS_TEST_TMPDIR}/fx"
  cp -r "${BATS_TEST_DIRNAME}/fixtures/capacity/off-use" "${d}"
  jq '(.data.result[] | select(.metric.pod == "heavy-1") | .value[1]) = "115343360"' "${d}/prom-p95.json" > "${d}/a.json" && mv "${d}/a.json" "${d}/prom-p95.json"
  jq '(.items[] | select(.metadata.name == "heavy-1") | .spec.containers[0].resources) = {requests: {memory: "150Mi"}}' "${d}/pods.json" > "${d}/a.json" && mv "${d}/a.json" "${d}/pods.json"
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" != *"heavy-1"* ]]
}

@test "without Prometheus the use check is skipped with a warning, and the fit still runs" {
  STUB_NO_PROM=1 cap fits
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"the use check is skipped"* ]]
  [[ "${stderr}" == *"✓ all requests fit with orrery-n1 down"* ]]
}

@test "a Pod that is not running holds no room (Succeeded and Failed Pods are left out)" {
  d="${BATS_TEST_TMPDIR}/fx"
  cp -r "${BATS_TEST_DIRNAME}/fixtures/capacity/nofit" "${d}"
  yq -i '(.items[] | select(.metadata.name | test("^big-"))) .status.phase = "Succeeded"' "${d}/pods.json"
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
}

@test "-h prints the usage and exits 0; an unknown option exits 2; CI refuses" {
  run --separate-stderr "${CAP}" -h
  [ "${status}" -eq 0 ]
  [[ "${output}${stderr}" == *"Usage: scripts/capacity.sh"* ]]
  run --separate-stderr "${CAP}" --nope
  [ "${status}" -eq 2 ]
  CI=true run --separate-stderr "${CAP}"
  [ "${status}" -eq 2 ]
}

@test "the Makefile has a capacity target that runs the script" {
  grep -q '^capacity:' "${ROOT}/Makefile"
  grep -q 'scripts/capacity.sh' "${ROOT}/Makefile"
}

# The allowance file (capacity/unrequested.tsv): a component whose Pods cannot carry a memory request (Longhorn's instance manager) counts
# per node in the one-node-down fit, and is a known ✓ in the use check instead of a ✗. Fixture "allowance": 3800 MiB Pods and an
# instance manager (no request, uses 271 MiB) on every node: 15400 MiB needed without the allowance, 16040 with 2 x 320 on top.
@test "the allowance is added per surviving node to the one-node-down fit: 15400 fits, 16040 does not" {
  cap allowance
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ all requests fit with orrery-n1 down: 16040 MiB of requests, 16000 MiB allocatable"* ]]
}

@test "an allowed component is a ✓ with its reason in the use check, not a ✗" {
  cap allowance
  [[ "${stderr}" == *"✓ instance-manager-1 instance-manager has no request and uses 271 MiB: allowed 320 MiB per node (Longhorn creates these Pods itself"* ]]
  [[ "${stderr}" != *"✗ requests are within 25 %"* ]]
}

@test "without the allowance file the same cluster fits (15400) but the instance manager is a ✗ in the use check" {
  : > "${BATS_TEST_TMPDIR}/none.tsv"
  ORRERY_CAPACITY_UNREQUESTED="${BATS_TEST_TMPDIR}/none.tsv" cap allowance
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✓ all requests fit with orrery-n1 down: 15400 MiB of requests"* ]]
  [[ "${stderr}" == *"✗ requests cover the p95 of use: longhorn-system/instance-manager-1 instance-manager asks 0 MiB and its p95 is 271 MiB"* ]]
}

@test "an allowed component that uses more than its allowance is a ✗" {
  d="${BATS_TEST_TMPDIR}/fx"
  cp -r "${BATS_TEST_DIRNAME}/fixtures/capacity/allowance" "${d}"
  jq '(.data.result[] | select(.metric.pod == "instance-manager-1") | .value[1]) = "419430400"' "${d}/prom-p95.json" > "${d}/a.json" && mv "${d}/a.json" "${d}/prom-p95.json"
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [[ "${stderr}" == *"✗ instance-manager-1 instance-manager uses 400 MiB, over its allowance of 320 MiB per node"* ]]
}
