#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# scripts/capacity.sh (make capacity-check): a read-only look at what the nodes can hold. Fixtures in tests/fixtures/capacity/<case>: three nodes of
# 8000 MiB, answered through the kubectl stub (STUB_CAPACITY_DIR). Why it exists: records/0003-upgrades.md, "Requests match reality".

bats_require_minimum_version 1.5.0

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  CAP="${ROOT}/scripts/capacity.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS DRY_RUN NO_COLOR
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.local/state/orrery/local"
  : > "${BATS_TEST_TMPDIR}/calls"
}

cap() { STUB_CAPACITY_DIR="${BATS_TEST_DIRNAME}/fixtures/capacity/$1" run --separate-stderr "${CAP}" "${@:2}"; }

@test "requests that fit with any one node down: a ✓ for each node, a table of allocatable, requests and use, exit 0" {
  cap pass-fits
  [ "${status}" -eq 0 ]
  for n in n1 n2 n3; do [[ "${stderr}" == *"✓ all requests fit with orrery-${n} down"* ]]; done
  # n1: apiserver 1000 + cilium 1000 + web 1000 = 3000 MiB requested, 8000 allocatable, working set 3 x 950
  [[ "${stderr}" == *"orrery-n1"*"8000"*"3000"*"2850"* ]]
  [[ "${stderr}" == *"✓ requests cover the p95 of use"* ]]
}

@test "with orrery-n1 down the others hold their own Pods plus the Pods of n1 that can move; DaemonSet and static Pods stay with their node" {
  cap fail-nofit
  [ "${status}" -eq 1 ]
  # n2 + n3 hold 8000 each; n1's big Pod (6000) moves, its static and DaemonSet Pods (2000) do not: 22000 against 16000
  [[ "${stderr}" == *"✗ all requests fit with orrery-n1 down: 22000 MiB of requests, 16000 MiB allocatable on the other nodes"* ]]
  [[ "${stderr}" == *"✗ all requests fit with orrery-n3 down"* ]]
}

@test "a request far from use is named with its Pod, request and use; a Pod under 100 MiB and a request equal to the limit are not" {
  cap fail-off-use
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ requests cover the p95 of use: app/heavy-1 heavy asks 100 MiB and its p95 is 600 MiB"* ]]
  [[ "${stderr}" != *"tiny"* ]]
  [[ "${stderr}" != *"pinned"* ]]
  [[ "${stderr}" == *"✓ all requests fit with orrery-n1 down"* ]]
}

@test "a container with under 1 h of history is not judged (–), and is counted" {
  d="${BATS_TEST_TMPDIR}/fx"
  cp -r "${BATS_TEST_DIRNAME}/fixtures/capacity/fail-off-use" "${d}"
  # heavy-1 is 600 s old: its p95 says nothing yet
  jq '(.data.result[] | select(.metric.pod == "heavy-1") | .value[1]) = "600"' "${d}/prom-age.json" > "${d}/a.json" && mv "${d}/a.json" "${d}/prom-age.json"
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"✓ requests cover the p95 of use (8 containers checked over a history of"*"1 with under 1 h of history not judged (–)"* ]]
}

@test "the use check judges the request against the p95 from Prometheus, not the sample of the moment" {
  d="${BATS_TEST_TMPDIR}/fx"
  cp -r "${BATS_TEST_DIRNAME}/fixtures/capacity/fail-off-use" "${d}"
  # the kubelet's sample of heavy-1 is 600 MiB, but its p95 over its life is 100 MiB: the request of 100 covers it
  jq '(.data.result[] | select(.metric.pod == "heavy-1") | .value[1]) = "104857600"' "${d}/prom-p95.json" > "${d}/a.json" && mv "${d}/a.json" "${d}/prom-p95.json"
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
}

@test "a request above 1.5 x the p95 is a warning, not a failure: the exit is 0, and the history and the rule are printed" {
  d="${BATS_TEST_TMPDIR}/fx"
  cp -r "${BATS_TEST_DIRNAME}/fixtures/capacity/fail-off-use" "${d}"
  # heavy-1 uses a p95 of 110 MiB (115343360) and asks 250Mi: 2.3 x
  jq '(.data.result[] | select(.metric.pod == "heavy-1") | .value[1]) = "115343360"' "${d}/prom-p95.json" > "${d}/a.json" && mv "${d}/a.json" "${d}/prom-p95.json"
  jq '(.items[] | select(.metadata.name == "heavy-1") | .spec.containers[0].resources) = {requests: {memory: "250Mi"}}' "${d}/pods.json" > "${d}/a.json" && mv "${d}/a.json" "${d}/pods.json"
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"warning: app/heavy heavy asks 250 MiB, 2.3 x the highest p95 of its 1 replica(s), 110 MiB"* ]]
  [[ "${stderr}" == *"✓ requests cover the p95 of use ("* ]]
  [[ "${stderr}" == *"memory fails when the RSS p95 is above the request (the working-set p95 when there is no RSS series); it warns when only the working set is over the request, and per workload above 1.5 x the highest working-set p95 and 64 MiB"* ]]
  [[ "${stderr}" == *"history"*"h"* ]]
}

@test "a request a little above the p95 (up to 1.5 x) is neither a warning nor a failure" {
  d="${BATS_TEST_TMPDIR}/fx"
  cp -r "${BATS_TEST_DIRNAME}/fixtures/capacity/fail-off-use" "${d}"
  jq '(.data.result[] | select(.metric.pod == "heavy-1") | .value[1]) = "115343360"' "${d}/prom-p95.json" > "${d}/a.json" && mv "${d}/a.json" "${d}/prom-p95.json"
  jq '(.items[] | select(.metadata.name == "heavy-1") | .spec.containers[0].resources) = {requests: {memory: "150Mi"}}' "${d}/pods.json" > "${d}/a.json" && mv "${d}/a.json" "${d}/pods.json"
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" != *"heavy-1"* ]]
}

@test "without Prometheus the use check is skipped with a warning, and the fit still runs" {
  STUB_NO_PROM=1 cap pass-fits
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"the use check is skipped"* ]]
  [[ "${stderr}" == *"✓ all requests fit with orrery-n1 down"* ]]
}

@test "a Pod that is not running holds no room (Succeeded and Failed Pods are left out)" {
  d="${BATS_TEST_TMPDIR}/fx"
  cp -r "${BATS_TEST_DIRNAME}/fixtures/capacity/fail-nofit" "${d}"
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

@test "the Makefile has a capacity-check target that runs the script, and the old capacity prints the ⚠ once and runs it" {
  grep -q '^capacity-check:' "${ROOT}/Makefile"
  grep -q 'scripts/capacity.sh' "${ROOT}/Makefile"
  run make -C "${ROOT}" -n capacity
  [ "$(grep -cF '⚠ make capacity is now make capacity-check' <<<"${output}")" -eq 1 ]
  [[ "${output}" == *"scripts/capacity.sh"* ]]
}

# The allowance file (capacity/unrequested.tsv): a component whose Pods cannot carry a memory request (Longhorn's instance manager) counts
# per node in the one-node-down fit, and is a known ✓ in the use check instead of a ✗. Fixture "allowance": 3800 MiB Pods and an
# instance manager (no request, uses 271 MiB) on every node: 15400 MiB needed without the allowance, 16040 with 2 x 320 on top.
@test "the allowance is added per surviving node to the one-node-down fit: 15400 fits, 16040 does not" {
  cap fail-allowance
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ all requests fit with orrery-n1 down: 16040 MiB of requests, 16000 MiB allocatable"* ]]
}

@test "an allowed component is a ✓ with its reason in the use check, not a ✗" {
  cap fail-allowance
  [[ "${stderr}" == *"✓ instance-manager-1 instance-manager has no request and uses 271 MiB: allowed 320 MiB per node (Longhorn creates these Pods itself"* ]]
  [[ "${stderr}" != *"✗ requests are within 25 %"* ]]
}

@test "without the allowance file the same cluster fits (15400) but the instance manager is a ✗ in the use check" {
  : > "${BATS_TEST_TMPDIR}/none.tsv"
  ORRERY_CAPACITY_UNREQUESTED_FILE="${BATS_TEST_TMPDIR}/none.tsv" cap fail-allowance
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✓ all requests fit with orrery-n1 down: 15400 MiB of requests"* ]]
  [[ "${stderr}" == *"✗ requests cover the p95 of use: longhorn-system/instance-manager-1 instance-manager asks 0 MiB and its p95 is 271 MiB"* ]]
}

@test "an allowed component that uses more than its allowance is a ✗" {
  d="${BATS_TEST_TMPDIR}/fx"
  cp -r "${BATS_TEST_DIRNAME}/fixtures/capacity/fail-allowance" "${d}"
  jq '(.data.result[] | select(.metric.pod == "instance-manager-1") | .value[1]) = "419430400"' "${d}/prom-p95.json" > "${d}/a.json" && mv "${d}/a.json" "${d}/prom-p95.json"
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [[ "${stderr}" == *"✗ instance-manager-1 instance-manager uses 400 MiB, over its allowance of 320 MiB per node"* ]]
}

# The capacity rules (any size; per workload; CPU). helpers: fx copies off-use and quiets heavy-1; p95 NAMESPACE/POD MiB sets a memory p95; req POD MiB sets a
# memory request; cpu POD CORES writes prom-cpu.json (a p95 of CPU use in cores, with the same age as the rest).
fx() { d="${BATS_TEST_TMPDIR}/fx"; cp -r "${BATS_TEST_DIRNAME}/fixtures/capacity/fail-off-use" "${d}"; p95 heavy-1 100; } # heavy-1 starts quiet (p95 = request)
p95() { jq --arg p "$1" --argjson v "$(($2 * 1048576))" '(.data.result[] | select(.metric.pod == $p) | .value[1]) = ($v | tostring)' "${d}/prom-p95.json" > "${d}/a.json" && mv "${d}/a.json" "${d}/prom-p95.json"; }
req() { jq --arg p "$1" --arg v "${2}Mi" '(.items[] | select(.metadata.name == $p) | .spec.containers[0].resources.requests.memory) = $v' "${d}/pods.json" > "${d}/a.json" && mv "${d}/a.json" "${d}/pods.json"; }
cpu() { jq --arg p "$1" --arg v "$2" '{status, data: {resultType: .data.resultType, result: [.data.result[] | select(.metric.pod == $p) | .value[1] = $v]}}' "${d}/prom-age.json" > "${d}/prom-cpu.json"; }

@test "a p95 of 43 MiB against a request of 32 MiB fails, whatever the size" {
  fx; req tiny-1 32; p95 tiny-1 43
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ requests cover the p95 of use: app/tiny-1 tiny asks 32 MiB and its p95 is 43 MiB"* ]]
}

@test "a DaemonSet's warning is judged against the highest replica p95 (443), once: 704 asks 1.6 x 443, not 7 x 97" {
  fx; req cilium-n1 704; req cilium-n2 704; req cilium-n3 704; p95 cilium-n1 97; p95 cilium-n2 117; p95 cilium-n3 443
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
  [ "$(grep -c 'warning: kube-system/cilium cilium-agent' <<< "${stderr}")" -eq 1 ]
  [[ "${stderr}" == *"warning: kube-system/cilium cilium-agent asks 704 MiB, 1.6 x the highest p95 of its 3 replica(s), 443 MiB"* ]]
}

@test "a DaemonSet whose request is within 1.5 x the highest replica p95 does not warn, though far above the lowest" {
  fx; req cilium-n1 600; req cilium-n2 600; req cilium-n3 600; p95 cilium-n1 97; p95 cilium-n2 117; p95 cilium-n3 443
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" != *"cilium-agent asks"* ]]
}

@test "static Pods group by container across nodes: one warning for the kube-apiserver of three nodes" {
  fx; p95 kube-apiserver-orrery-n1 100; p95 kube-apiserver-orrery-n2 100; p95 kube-apiserver-orrery-n3 100
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
  [ "$(grep -c 'kube-apiserver asks' <<< "${stderr}")" -eq 1 ]
  [[ "${stderr}" == *"warning: kube-system/static kube-apiserver asks 1000 MiB, 10.0 x the highest p95 of its 3 replica(s), 100 MiB"* ]]
}

@test "a gap under 64 MiB does not warn, even above 1.5 x (a 60 MiB p95 against 100 MiB)" {
  fx; req heavy-1 100; p95 heavy-1 60
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" != *"heavy asks"* ]]
}

@test "a CPU p95 above the CPU request warns and does not fail; one under it is quiet" {
  fx; req heavy-1 100; p95 heavy-1 60
  cpu heavy-1 0.15
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"warning: app/heavy-1 heavy uses a CPU p95 of 150 m, above its request of 100 m"* ]]
  cpu heavy-1 0.05
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" != *"CPU p95"* ]]
}

@test "a container on the allowance list with no CPU request and CPU use stays quiet; the same container off the list warns" {
  fx; cpu heavy-1 0.05
  jq '(.items[] | select(.metadata.name == "heavy-1") | .spec.containers[0].resources.requests) |= del(.cpu)' "${d}/pods.json" > "${d}/a.json" && mv "${d}/a.json" "${d}/pods.json"
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"warning: app/heavy-1 heavy uses a CPU p95 of 50 m, above its request of 0 m"* ]]
  printf 'namespace\tcontainer\tMiB per node\tmeasured MiB\treason\napp\theavy\t0\t100\ttest\n' > "${BATS_TEST_TMPDIR}/allow.tsv"
  ORRERY_CAPACITY_UNREQUESTED_FILE="${BATS_TEST_TMPDIR}/allow.tsv" STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" != *"CPU p95"* ]]
}

# A restarted container, or a Pod re-created under the same name, leaves two series for one key: the check takes the highest, not the sum.
dup() { jq --arg p "$1" --arg v "$2" '.data.result += [(.data.result[] | select(.metric.pod == $p)) | .value[1] = $v]' "${d}/$3" > "${d}/a.json" && mv "${d}/a.json" "${d}/$3"; }

@test "two memory series for one container (80 and 85 MiB) get one verdict, the highest series (85)" {
  fx; req heavy-1 90; p95 heavy-1 80
  dup heavy-1 "$((85 * 1048576))" prom-p95.json
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" != *"p95 is 165"* ]]
  req heavy-1 84
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -ne 0 ]
  [[ "${stderr}" == *"app/heavy-1 heavy asks 84 MiB and its p95 is 85 MiB"* ]]
}

@test "two CPU series for one container (80 m and 105 m) get one verdict, the highest series (105 m)" {
  fx; req heavy-1 100; p95 heavy-1 60
  cpu heavy-1 0.08
  dup heavy-1 0.105 prom-cpu.json
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"uses a CPU p95 of 105 m, above its request of 100 m"* ]]
  [[ "${stderr}" != *"185 m"* ]]
}

# Memory in use (RSS) against working set: the working set counts page cache, which the kernel reclaims and charges to the first Pod that read
# the file. rss POD MiB writes prom-rss.json (the RSS p95 of one container). Without it the stub answers no RSS series at all.
rss() { jq --arg p "$1" --argjson v "$(($2 * 1048576))" '{status, data: {resultType: .data.resultType, result: [.data.result[] | select(.metric.pod == $p) | .value[1] = ($v | tostring)]}}' "${d}/prom-age.json" > "${d}/prom-rss.json"; }

@test "an RSS p95 above the memory request fails, naming the memory in use (RSS p95)" {
  fx; req heavy-1 100; p95 heavy-1 150; rss heavy-1 120
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ requests cover the p95 of use: app/heavy-1 heavy asks 100 MiB and its memory in use (RSS p95) is 120 MiB"* ]]
}

@test "a working set p95 above the request with an RSS p95 below it is a warning about page cache, and the check passes" {
  fx; req heavy-1 100; p95 heavy-1 150; rss heavy-1 60
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"capacity.sh: warning: app/heavy-1 heavy: working set p95 150 MiB is over its request 100 MiB, but its memory in use (RSS p95 60 MiB) is not: the rest is page cache, which the kernel reclaims; under node pressure the kubelet evicts this Pod first"* ]]
  [[ "${stderr}" == *"✓ requests cover the p95 of use ("* ]]
  [[ "${stderr}" != *"✗"* ]]
}

@test "a working set and an RSS p95 both below the request: ✓ and no page cache warning" {
  fx; req heavy-1 100; p95 heavy-1 90; rss heavy-1 60
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"✓ requests cover the p95 of use ("* ]]
  [[ "${stderr}" != *"page cache"* ]]
}

@test "a container with a working set series but no RSS series is judged on its working set (the fallback), per container" {
  fx; req heavy-1 100; p95 heavy-1 150; rss tiny-1 20
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ requests cover the p95 of use: app/heavy-1 heavy asks 100 MiB and its p95 is 150 MiB"* ]]
}

# The allowance follows the RSS rule: allow POD MiB sets the working-set p95 of the allowed instance manager (allowance 320 MiB per node).
allow() { d="${BATS_TEST_TMPDIR}/fx"; cp -r "${BATS_TEST_DIRNAME}/fixtures/capacity/fail-allowance" "${d}"; p95 instance-manager-1 "$1"; sed -i 's/8192000Ki/8294400Ki/' "${d}/nodes.json"; } # the nodes get room for the allowances too

@test "an allowed component with a working set above its allowance but an RSS p95 below it is a ✓ with the page cache note" {
  allow 400; rss instance-manager-1 200
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"✓ instance-manager-1 instance-manager has no request and uses 200 MiB (RSS p95): allowed 320 MiB per node (Longhorn creates these Pods itself"*"; working set p95 400 MiB, the rest page cache"* ]]
  [[ "${stderr}" != *"✗"* ]]
}

@test "an allowed component with an RSS p95 above its allowance is a ✗ naming the memory in use (RSS p95)" {
  allow 400; rss instance-manager-1 350
  STUB_CAPACITY_DIR="${d}" run --separate-stderr "${CAP}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ instance-manager-1 instance-manager uses 350 MiB of memory in use (RSS p95), over its allowance of 320 MiB per node"* ]]
}

@test "capacity on a stopped lab says run make start, exits 2 and never calls kubectl's API" {
  mkdir -p "${BATS_TEST_TMPDIR}/s"
  # the API does not answer: every kubectl call is logged and fails with the lines the owner saw
  printf '#!/bin/bash\necho "kubectl $*" >> "$BATS_TEST_TMPDIR/kcalls"\necho "memcache.go:265 \\"Unhandled Error\\" dial tcp: no route to host" >&2\necho "Unable to connect to the server: no route to host" >&2\nexit 1\n' > "${BATS_TEST_TMPDIR}/s/kubectl"
  printf '#!/bin/bash\ncat <<EOF\n Id   Name         State\n-------------------------------\n -    orrery-cp1   shut off\n -    orrery-w1    shut off\n -    orrery-w2    shut off\nEOF\n' > "${BATS_TEST_TMPDIR}/s/virsh"
  chmod +x "${BATS_TEST_TMPDIR}/s/kubectl" "${BATS_TEST_TMPDIR}/s/virsh"
  stub_path "${BATS_TEST_TMPDIR}/s"
  run --separate-stderr "${CAP}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ the lab is stopped (3 of 3 nodes shut off): run make start"* ]]
  [[ "${stderr}" != *"cluster-up"* && "${stderr}" != *"memcache"* && "${stderr}" != *"Unable to connect"* ]]
  # need_cluster's own probe (one get --raw /readyz) is the only kubectl call
  [ "$(cat "${BATS_TEST_TMPDIR}/kcalls")" = "kubectl --kubeconfig ${HOME}/.local/state/orrery/local/kubeconfig --request-timeout=10s get --raw /readyz" ]
}
