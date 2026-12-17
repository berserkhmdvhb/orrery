# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
load lib/stub-path

setup() {
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  export ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh"
  # 1 s keeps the forced-power-off tests fast. A test that expects a graceful stop sets its own 30 s: the graceful
  # path returns as soon as the nodes are off, and 1 s failed on a busy CI runner (records/findings.md).
  export ORRERY_STOP_TIMEOUT_SECONDS=1 ORRERY_STOP_POLL_SECONDS=0.2
  STOP="${BATS_TEST_DIRNAME}/../scripts/stop.sh"
  START="${BATS_TEST_DIRNAME}/../scripts/start.sh"
  mkdir -p "${BATS_TEST_TMPDIR}/state"
  export HOME="${BATS_TEST_TMPDIR}/home" # start.sh reads the kubeconfig under HOME: never the owner's
  printf '#!/bin/bash\necho preflight "$*" >> "$BATS_TEST_TMPDIR/calls"\nexit "${STUB_PREFLIGHT_RC:-0}"\n' > "${BATS_TEST_TMPDIR}/preflight"
  chmod +x "${BATS_TEST_TMPDIR}/preflight"
  export ORRERY_PREFLIGHT_FILE="${BATS_TEST_TMPDIR}/preflight"
  unset CI GITHUB_ACTIONS ORRERY_YES
  export ORRERY_NODES_FILE="${BATS_TEST_DIRNAME}/fixtures/nodes-main.json" # the old topology: workers first, then the control plane
  : > "${BATS_TEST_TMPDIR}/calls"
}

nodes_are() { for n in orrery-cp1 orrery-w1 orrery-w2; do echo "$1" > "${BATS_TEST_TMPDIR}/state/${n}"; done; }
calls() { cat "${BATS_TEST_TMPDIR}/calls"; }

@test "stop: graceful shutdown works, destroy is never called" {
  nodes_are running
  ORRERY_STOP_TIMEOUT_SECONDS=30 STUB_SHUTDOWN_WORKS=1 run "${STOP}"
  [ "${status}" -eq 0 ]
  [[ "$(calls)" == *"shutdown orrery-cp1"* ]]
  [[ "$(calls)" != *destroy* ]]
}

@test "stop: workers are shut down, and off, before the control plane is asked" {
  nodes_are running
  ORRERY_STOP_TIMEOUT_SECONDS=30 STUB_SHUTDOWN_WORKS=1 run "${STOP}"
  [ "${status}" -eq 0 ]
  cp=$(calls | grep -n 'shutdown orrery-cp1' | cut -d: -f1)
  w1=$(calls | grep -n 'shutdown orrery-w1' | cut -d: -f1)
  w2=$(calls | grep -n 'shutdown orrery-w2' | cut -d: -f1)
  [ "${w1}" -lt "${cp}" ]
  [ "${w2}" -lt "${cp}" ]
}

@test "stop: ignored shutdown is followed by a warning and destroy of each node" {
  nodes_are running
  ORRERY_YES=1 run "${STOP}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"did not shut down in 1s; forcing power off"* ]]
  [[ "${output}" != *"maintenance"* ]]
  [[ "${output}" == *"did not respond to a graceful shutdown"* ]]
  [ "$(calls | grep -c destroy)" -eq 3 ]
}

@test "stop: slow shutdown calls run in parallel and do not delay the deadline" {
  nodes_are running
  start=${SECONDS}
  ORRERY_YES=1 STUB_SHUTDOWN_SLEEP=3 run "${STOP}"
  [ "${status}" -eq 0 ]
  [ $((SECONDS - start)) -lt 6 ]
  [ "$(calls | grep -c destroy)" -eq 3 ]
}

@test "stop: every node already off means no shutdown and no destroy" {
  nodes_are "shut off"
  run "${STOP}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"already off"* ]]
  [[ "$(calls)" != *shutdown* ]]
  [[ "$(calls)" != *destroy* ]]
}

@test "stop: a forced power-off with no terminal and no ORRERY_YES exits 2, names the machines, and destroys nothing" {
  nodes_are running
  run "${STOP}" < /dev/null
  [ "${status}" -eq 2 ]
  [[ "${output}" == *orrery-w1* ]]
  [[ "${output}" == *etcd* ]]
  [[ "${output}" == *ORRERY_YES* ]]
  [[ "$(calls)" != *destroy* ]]
  [ "$(cat "${BATS_TEST_TMPDIR}/state/orrery-w1")" = running ]
}

@test "stop: ORRERY_YES=1 answers the forced power-off, and destroy is called" {
  nodes_are running
  ORRERY_YES=1 run "${STOP}" < /dev/null
  [ "${status}" -eq 0 ]
  [ "$(calls | grep -c destroy)" -eq 3 ]
}

@test "stop: a graceful stop needs no confirmation: no terminal and no ORRERY_YES" {
  nodes_are running
  ORRERY_STOP_TIMEOUT_SECONDS=30 STUB_SHUTDOWN_WORKS=1 run "${STOP}" < /dev/null
  [ "${status}" -eq 0 ]
}

@test "stop: a non-integer timeout exits 1 naming the variable" {
  ORRERY_STOP_TIMEOUT_SECONDS=abc run "${STOP}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *ORRERY_STOP_TIMEOUT_SECONDS* ]]
}

@test "start: all running means no preflight and no start" {
  nodes_are running
  run "${START}"
  [ "${status}" -eq 0 ]
  [[ "$(calls)" != *preflight* ]]
  [[ "$(calls)" != *" start "* ]]
}

@test "start: one node off runs the preflight and starts only that node" {
  nodes_are running
  echo "shut off" > "${BATS_TEST_TMPDIR}/state/orrery-w1"
  run "${START}"
  [ "${status}" -eq 0 ]
  [[ "$(calls)" == *"preflight orrery-w1"$'\n'* || "$(calls)" == *"preflight orrery-w1" ]]
  [ "$(calls | grep -c ' start ')" -eq 1 ]
  [[ "$(calls)" == *"start orrery-w1"* ]]
}

@test "start: a failing preflight stops the start with its exit code" {
  nodes_are "shut off"
  STUB_PREFLIGHT_RC=1 run "${START}"
  [ "${status}" -eq 1 ]
  [[ "$(calls)" != *" start "* ]]
}

@test "stop: a domstate 'failed to get domain' reads as off, exit 0" {
  nodes_are running
  STUB_DOMSTATE_ERR=notfound run "${STOP}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"orrery-w1 is already off"* ]]
}

@test "stop: any other domstate error is a failure naming the node, never 'is off'" {
  nodes_are running
  STUB_DOMSTATE_ERR=conn run "${STOP}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ orrery-w1: virsh domstate failed"* ]]
  [[ "${output}" != *"is off"* ]]
  [[ "${output}" != *"already off"* ]]
}

@test "start: a domstate 'failed to get domain' reads as not running and goes on to start" {
  nodes_are "shut off"
  STUB_DOMSTATE_ERR=notfound run "${START}"
  [[ "${output}" != *"✗"* ]]
  [[ "$(calls)" == *"preflight"* ]]
}

@test "start: any other domstate error is a failure naming the node, exit 1, nothing started" {
  nodes_are "shut off"
  STUB_DOMSTATE_ERR=conn run "${START}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ orrery-"*": virsh domstate failed"* ]]
  [[ "${output}" != *"is off"* ]]
  [[ "$(calls)" != *" start "* ]]
}

@test "stop: a successful domstate that warns on stderr still reads as running" {
  nodes_are running
  STUB_DOMSTATE_WARN=1 ORRERY_STOP_TIMEOUT_SECONDS=30 STUB_SHUTDOWN_WORKS=1 run "${STOP}"
  [ "${status}" -eq 0 ]
  [[ "$(calls)" == *"shutdown orrery-w1"* ]]
  [[ "${output}" != *"already off"* ]]
}

@test "start: a successful domstate that warns on stderr still reads as running" {
  nodes_are running
  STUB_DOMSTATE_WARN=1 run "${START}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"orrery-w1 is already running"* ]]
}

@test "stop: the old ORRERY_STOP_TIMEOUT still works as ORRERY_STOP_TIMEOUT_SECONDS, with the ⚠ once" {
  unset ORRERY_STOP_TIMEOUT_SECONDS
  ORRERY_STOP_TIMEOUT=abc run "${STOP}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ORRERY_STOP_TIMEOUT_SECONDS must be a positive integer"* ]]
  [ "$(grep -cF '⚠ ORRERY_STOP_TIMEOUT is now ORRERY_STOP_TIMEOUT_SECONDS; ORRERY_STOP_TIMEOUT stops working on 2027-01-15' <<<"${output}")" -eq 1 ]
}

# --- start: the wait for the add-ons after the nodes are up ---------------------------------------------------------------------

# lab_kubeconfig: the kubeconfig start.sh looks for; sleep returns at once (the 15 s polls), and the wait's limit is the test seam
lab_kubeconfig() {
  mkdir -p "${HOME}/.local/state/orrery/local"
  : > "${HOME}/.local/state/orrery/local/kubeconfig"
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs"
}

@test "start: after starting it waits until every pod is Ready, then prints the ✓, exit 0" {
  nodes_are "shut off"
  lab_kubeconfig
  STUB_PODS_BAD_CALLS=2 ORRERY_START_TIMEOUT_SECONDS=600 run "${START}"
  [ "${status}" -eq 0 ]
  [ "$(grep -c 'waiting up to 10 min' <<<"${output}")" -eq 1 ]
  [[ "${output}" == *"✓ the nodes are Ready and every Pod is Running and Ready, or Succeeded (3)"* ]]
  [[ "${output}" != *"⚠"* ]]
  [ "$(calls | grep -c 'get pods -A')" -eq 3 ]
}

@test "start: a timeout names the pods that are not ready, says make status shows them, and still exits 0" {
  nodes_are "shut off"
  lab_kubeconfig
  STUB_PODS_BAD_CALLS=99 ORRERY_START_TIMEOUT_SECONDS=0 run "${START}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠ the lab runs, but the add-ons are late: after 0 min pods not Ready: monitoring/loki-0; make status shows them"* ]]
  [[ "${output}" != *"✓ the nodes are Ready"* ]]
  [[ "${output}" == *"started 3 node(s)"* ]]
}

@test "start: an API server that never answers is the same ⚠, exit 0" {
  nodes_are "shut off"
  lab_kubeconfig
  STUB_API_DOWN=1 ORRERY_START_TIMEOUT_SECONDS=0 run "${START}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠ the lab runs, but the add-ons are late: after 0 min the API server does not answer yet"* ]]
}

@test "start: a node that is not Ready is named in the ⚠" {
  nodes_are "shut off"
  lab_kubeconfig
  STUB_NODES_STATUS="orrery-w2=False" ORRERY_START_TIMEOUT_SECONDS=0 run "${START}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠ the lab runs, but the add-ons are late: after 0 min nodes not Ready: node/orrery-w2"* ]]
}

@test "start: no kubeconfig means no wait and no kubectl call" {
  nodes_are "shut off"
  run "${START}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"not waiting for the add-ons"* ]]
  [[ "$(calls)" != *kubectl* ]]
}

@test "start: nothing to start means no wait" {
  nodes_are running
  lab_kubeconfig
  run "${START}"
  [ "${status}" -eq 0 ]
  [[ "$(calls)" != *kubectl* ]]
}

@test "start: ORRERY_START_TIMEOUT_SECONDS is refused outside bats, before any node is started" {
  nodes_are "shut off"
  run env -u BATS_TEST_FILENAME ORRERY_START_TIMEOUT_SECONDS=1 "${START}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"test seam"* ]]
  [[ "$(calls)" != *" start "* ]]
}

@test "start: the minutes in the ⚠ come from the limit that ran out" {
  nodes_are "shut off"
  lab_kubeconfig
  STUB_PODS_BAD_CALLS=99 ORRERY_START_TIMEOUT_SECONDS=0 run "${START}"
  [[ "${output}" == *"after 0 min pods not Ready"* ]]
}

@test "start: a Failed pod is never waited for: the wait ends with the ✓ on the first read" {
  nodes_are "shut off"
  lab_kubeconfig
  STUB_PODS=$'kube-system/coredns-1 Running True\napp/cron-1-abc Failed False' ORRERY_START_TIMEOUT_SECONDS=0 run "${START}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ the nodes are Ready and every Pod is Running and Ready, or Succeeded (2)"* ]]
  [[ "${output}" != *"⚠"* ]]
}
