#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# scripts/upgrade.sh talos --to-version VERSION and kubernetes --to-version VERSION, against the model cluster of tests/stubs/upgrade (kubectl and talosctl are
# stubs that record their calls). The goldens are the writes of a Talos upgrade of three nodes and of a Kubernetes upgrade.

bats_require_minimum_version 1.5.0

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  UPGRADE="${ROOT}/scripts/upgrade.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs/upgrade"
  unset CI GITHUB_ACTIONS DRY_RUN NO_COLOR
  export ORRERY_YES=1 ORRERY_UPGRADE_POLL_SECONDS=0 ORRERY_UPGRADE_TIMEOUT_SECONDS=2 ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh"
  export ORRERY_IMAGE_DIR="${BATS_TEST_TMPDIR}/image"
  mkdir -p "${ORRERY_IMAGE_DIR}"
  printf 'aaaa\n' > "${ORRERY_IMAGE_DIR}/schematic.id"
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
writes() { calls | grep -E ' (drain|uncordon|upgrade|upgrade-k8s|promote|label) '; }

@test "upgrade.sh -h describes the script and exits 0" {
  run "${UPGRADE}" -h
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"upgrade.sh"* && "${output}" == *"talos --to-version VERSION"* && "${output}" == *"kubernetes --to-version VERSION"* && "${output}" == *"Exit codes"* ]]
}

@test "upgrade.sh with no subcommand, an unknown one, or no --to-version is a usage error (exit 2)" {
  run "${UPGRADE}"
  [ "${status}" -eq 2 ]
  run "${UPGRADE}" frobnicate v1.14.7
  [ "${status}" -eq 2 ]
  run "${UPGRADE}" talos
  [ "${status}" -eq 2 ]
}

@test "make talos-upgrade and upgrade-k8s without VERSION fail with the usage, and change nothing" {
  run make -C "${ROOT}" upgrade-talos
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"Usage: scripts/upgrade.sh"* ]]
  run make -C "${ROOT}" upgrade-k8s
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"Usage: scripts/upgrade.sh"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "a VERSION that is not vX.Y.Z is refused with a ✗, before the cluster is read" {
  for v in 1.14.7 v1.14 v1.14.7-rc.1 'v1.14.7 x' latest; do
    run "${UPGRADE}" talos --to-version "${v}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"✗"*"vX.Y.Z"* ]]
    run "${UPGRADE}" kubernetes --to-version "${v}"
    [ "${status}" -eq 1 ]
  done
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "a Node that is NotReady is refused, naming it, and nothing changes" {
  STUB_NOT_READY=orrery-cp2 run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ the node orrery-cp2 is NotReady"* ]]
  [ -z "$(writes)" ]
  STUB_NOT_READY=orrery-cp3 run "${UPGRADE}" kubernetes --to-version v1.36.7
  [ "${status}" -eq 1 ]
  [ -z "$(writes)" ]
}

@test "an etcd member that is unhealthy is refused, naming it, and nothing changes" {
  STUB_ETCD_UNHEALTHY=10.231.0.12 run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ the etcd member orrery-cp2 is unhealthy"* ]]
  [ -z "$(writes)" ]
}

@test "an Application that is not Healthy is refused, naming it, and nothing changes" {
  STUB_APP_UNHEALTHY=longhorn run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ the Application longhorn is Progressing, not Healthy"* ]]
  [ -z "$(writes)" ]
}

@test "it asks first: with no terminal and no ORRERY_YES it exits 2 and changes nothing" {
  unset ORRERY_YES
  run "${UPGRADE}" talos --to-version v1.14.7 < /dev/null
  [ "${status}" -eq 2 ]
  [ -z "$(writes)" ]
}

@test "under DRY_RUN=1 it prints the writes and runs none" {
  DRY_RUN=1 run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"▶"*drain* && "${output}" == *"▶"*upgrade* ]]
  [ -z "$(writes)" ]
}

@test "talos on three nodes: drain, upgrade with the factory installer, uncordon, one node at a time in the address plan's order" {
  run "${UPGRADE}" talos --to-version v1.14.7
  echo "${output}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓"*"v1.14.7"* ]]
  writes | golden upgrade-talos.calls
}

@test "talos moves the database primary and the L2 announcement off a node before draining it, and removes the label after the uncordon" {
  run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 0 ]
  p=$(calls | grep -n 'kubectl-cnpg .* promote app-db app-db-2' | head -n 1 | cut -d: -f1)
  l=$(calls | grep -n ' label node orrery-cp1 orrery.lab/maintenance=true' | head -n 1 | cut -d: -f1)
  d=$(calls | grep -n ' drain orrery-cp1 ' | cut -d: -f1)
  u=$(calls | grep -n ' uncordon orrery-cp1' | cut -d: -f1)
  r=$(calls | grep -n ' label node orrery-cp1 orrery.lab/maintenance-' | head -n 1 | cut -d: -f1)
  [ "${p}" -lt "${l}" ] && [ "${l}" -lt "${d}" ] && [ "${d}" -lt "${u}" ] && [ "${u}" -lt "${r}" ]
  # the primary is awaited on the new instance, its Service endpoint and the Cluster's health before the drain
  [ "$(calls | sed -n "${p},${d}p" | grep -c 'get endpointslices')" -ge 1 ]
  [ "$(calls | sed -n "${p},${d}p" | grep -c 'status.phase')" -ge 1 ]
  # a node without the primary: no promote (cp3 never holds it here)
  [ "$(calls | grep -c ' promote ')" -le 2 ]
}

@test "talos waits for the L2 lease to have a new holder: it is free for one read after the label, and the drain follows only then" {
  run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 0 ]
  l=$(calls | grep -n ' label node orrery-cp1 orrery.lab/maintenance=true' | head -n 1 | cut -d: -f1)
  d=$(calls | grep -n ' drain orrery-cp1 ' | cut -d: -f1)
  [ "$(calls | sed -n "${l},${d}p" | grep -c 'get leases')" -ge 2 ]
  [[ "${output}" == *"another node holds"* ]]
}

@test "talos waits after each node until app-db is healthy again (a replica still rejoining would leave no takeover for the next primary node)" {
  STUB_DB_UNHEALTHY_READS=3 ORRERY_UPGRADE_POLL_SECONDS=0 run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"app-db is healthy and no Longhorn volume is degraded or faulted"* ]]
}

@test "talos waits after each node while a Longhorn volume is degraded, and a detached volume does not block" {
  STUB_LH_DEGRADED_READS=2 ORRERY_UPGRADE_POLL_SECONDS=0 run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"app-db is healthy and no Longhorn volume is degraded or faulted"* ]]
}

@test "talos stops when a Longhorn volume stays degraded after a node (no next node without a full replica set)" {
  STUB_LH_DEGRADED_READS=100000 ORRERY_UPGRADE_TIMEOUT_SECONDS=1 ORRERY_UPGRADE_POLL_SECONDS=0 run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 124 ]
  [[ "${output}" == *"timed out"* ]]
  [[ "${output}" == *"no Longhorn volume is degraded or faulted"* ]]
}

@test "a volume read that fails is not taken as settled" {
  STUB_LH_FAIL_READS=100000 ORRERY_UPGRADE_TIMEOUT_SECONDS=1 ORRERY_UPGRADE_POLL_SECONDS=0 run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 124 ]
  [[ "${output}" == *"timed out"* ]]
}

@test "talos waits only on the L2 leases the node held: a second lease nobody holds does not time the handoff out" {
  STUB_L2_EXTRA=1 ORRERY_L2_TIMEOUT_SECONDS=10 run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"another node holds"* ]]
}

@test "talos stops before the drain, naming the cause, when the L2 lease does not move; the label is named as left" {
  STUB_L2_STUCK=1 ORRERY_L2_TIMEOUT_SECONDS=1 run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 124 ]
  [[ "${output}" == *"still held by orrery-cp1"* && "${output}" == *"orrery.lab/maintenance"* && "${output}" == *"l2-policy.yaml"* ]]
  [[ "${output}" == *"label node orrery-cp1 orrery.lab/maintenance-"* ]]
  [ "$(calls | grep -cE ' (drain|upgrade) ')" = 0 ]
}

@test "talos with no L2 lease in the cluster still labels, and goes on" {
  STUB_NO_L2=1 run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"holds no L2 announcement lease"* ]]
}

@test "talos without an app-db Cluster skips the database wait" {
  STUB_NO_DB=1 run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 0 ]
}

@test "talos fails when a node does not show the version after its upgrade, and does not touch the next node" {
  STUB_NO_UPGRADE=1 run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 124 ]
  [ "$(writes | grep -c ' upgrade ')" -eq 1 ]
  [[ "$(writes)" != *uncordon* ]]
}

@test "kubernetes: the dry run first, then the real upgrade, and a ✓ when every Node reports the version" {
  run "${UPGRADE}" kubernetes --to-version v1.36.7
  echo "${output}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓"*"v1.36.7"* ]]
  writes | golden upgrade-k8s.calls
}

@test "every kubectl and talosctl call passes --kubeconfig or --talosconfig explicitly" {
  run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 0 ]
  run "${UPGRADE}" kubernetes --to-version v1.36.7
  [ "${status}" -eq 0 ]
  [ -z "$(calls | grep '^kubectl ' | grep -v -- '--kubeconfig' || true)" ]
  [ -z "$(calls | grep '^talosctl ' | grep -v -- '--talosconfig' || true)" ]
}

@test "talos skips a node already at VERSION, and resumes with the others" {
  STUB_TALOS_AT="10.231.0.11=v1.14.7" run "${UPGRADE}" talos --to-version v1.14.7
  echo "${output}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ orrery-cp1 is already at v1.14.7"* ]]
  [ "$(writes | grep -c ' upgrade ')" -eq 2 ]
  [[ "$(writes)" != *"drain orrery-cp1"* && "$(writes)" != *"--nodes 10.231.0.11 "*upgrade* ]]
}

@test "talos with every node already at VERSION changes nothing and says so" {
  STUB_TALOS_FROM=v1.14.7 run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 0 ]
  [ -z "$(writes)" ]
  [[ "${output}" == *"already at v1.14.7"* ]]
}

@test "talos refuses a downgrade, naming the node, and changes nothing" {
  STUB_TALOS_AT="10.231.0.12=v1.14.8" run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ orrery-cp2 runs v1.14.8: v1.14.7 would be a downgrade"* ]]
  [ -z "$(writes)" ]
  STUB_TALOS_FROM=v1.15.0 run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 1 ]
  [ -z "$(writes)" ]
}

@test "talos refuses a jump of more than one minor, naming the node, and changes nothing" {
  STUB_TALOS_AT="10.231.0.13=v1.12.5" run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ orrery-cp3 runs v1.12.5: v1.14.7 is more than one minor ahead"* ]]
  [ -z "$(writes)" ]
}

@test "talos allows the next minor and a patch" {
  STUB_TALOS_FROM=v1.13.13 run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 0 ]
  STUB_TALOS_FROM=v1.14.6 run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 0 ]
}

@test "kubernetes refuses a downgrade and a skipped minor, naming the node, and changes nothing" {
  STUB_K8S_FROM=v1.37.0 run "${UPGRADE}" kubernetes --to-version v1.36.7
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ orrery-cp1 runs Kubernetes v1.37.0: v1.36.7 would be a downgrade"* ]]
  [ -z "$(writes)" ]
  STUB_K8S_FROM=v1.34.9 run "${UPGRADE}" kubernetes --to-version v1.36.7
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ orrery-cp1 runs Kubernetes v1.34.9: v1.36.7 skips a minor"* ]]
  [ -z "$(writes)" ]
}

@test "kubernetes with every Node already at VERSION changes nothing and says so" {
  STUB_K8S_FROM=v1.36.7 run "${UPGRADE}" kubernetes --to-version v1.36.7
  [ "${status}" -eq 0 ]
  [ -z "$(writes)" ]
  [[ "${output}" == *"already at Kubernetes v1.36.7"* ]]
}

@test "a failure after a drain names the node left cordoned and the two ways out" {
  STUB_NO_UPGRADE=1 run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 124 ]
  [[ "${output}" == *"orrery-cp1 is left cordoned"* && "${output}" == *"Re-run scripts/upgrade.sh talos --to-version v1.14.7"* && "${output}" == *"kubectl --kubeconfig"*"uncordon orrery-cp1"* ]]
  STUB_UPGRADE_FAILS=1 run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"orrery-cp1 is left cordoned"* ]]
}

@test "a clean run, and a refusal before any drain, print no cordon warning" {
  run "${UPGRADE}" talos --to-version v1.14.7
  [[ "${output}" != *"left cordoned"* ]]
  STUB_NOT_READY=orrery-cp2 run "${UPGRADE}" talos --to-version v1.14.7
  [[ "${output}" != *"left cordoned"* ]]
}

@test "stamp_output prefixes stdout and stderr lines with UTC HH:MM:SSZ and keeps the exit status of a failing command" {
  run --separate-stderr bash -c 'source "$1/scripts/lib/common.sh"; stamp_output; echo out-line; echo err-line >&2; exit 7' _ "${ROOT}"
  [ "${status}" -eq 7 ]
  [[ "${output}" =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2}Z\ out-line$ ]]
  [[ "${stderr_lines[0]}" =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2}Z\ err-line$ ]]
  [[ "${stderr_lines[1]}" =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2}Z\ .*failed\ \(exit\ 7 ]]
}

@test "upgrade.sh prefixes every line of its output with a UTC time, and a refusal still exits 1" {
  run --separate-stderr "${UPGRADE}" talos --to-version notaversion
  [ "${status}" -eq 1 ]
  [ -n "${stderr}" ]
  while IFS= read -r l; do [[ "${l}" =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2}Z\  ]]; done <<<"${stderr}"
}

@test "the stamp is UTC whatever the caller's TZ (Pacific/Kiritimati is UTC+14)" {
  before="$(date -u +%H:%M)"
  TZ=Pacific/Kiritimati run bash -c 'source "$1/scripts/lib/common.sh"; stamp_output; echo x' _ "${ROOT}"
  after="$(date -u +%H:%M)"
  [[ "${output:0:5}" == "${before}" || "${output:0:5}" == "${after}" ]]
}

@test "kubectl-cnpg sees the orrery KUBECONFIG and TALOSCONFIG, not the caller's" {
  KUBECONFIG=/some/other/cluster TALOSCONFIG=/some/other/talos run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 0 ]
  [ "$(sort -u "${BATS_TEST_TMPDIR}/cnpg-env")" = "KUBECONFIG=${HOME}/.local/state/orrery/local/kubeconfig TALOSCONFIG=${HOME}/.local/state/orrery/local/talosconfig" ]
}

@test "a failing run prints the ✗ failed line with its exit status and exits with it; a passing run prints ✓" {
  STUB_UPGRADE_FAILS=1 run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ upgrade.sh failed (exit 1, "* ]]
  run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓"* && "${output}" != *"✗"* ]]
}

@test "the old ORRERY_L2_TIMEOUT still works as ORRERY_L2_TIMEOUT_SECONDS, with the ⚠ once" {
  STUB_L2_STUCK=1 ORRERY_L2_TIMEOUT=1 run "${UPGRADE}" talos --to-version v1.14.7
  [ "${status}" -eq 124 ]
  [[ "${output}" == *"still held by orrery-cp1"* ]]
  [ "$(grep -cF '⚠ ORRERY_L2_TIMEOUT is now ORRERY_L2_TIMEOUT_SECONDS; ORRERY_L2_TIMEOUT stops working on 2027-01-15' <<<"${output}")" -eq 1 ]
}

@test "the old positional VERSION of talos and kubernetes still works, and so do make upgrade-talos and upgrade-k8s with VERSION, each with the ⚠ once" {
  unset ORRERY_RENAMES_WARNED
  DRY_RUN=1 run --separate-stderr "${UPGRADE}" talos v1.14.7
  [ "${status}" -eq 0 ]
  [[ "${output}${stderr}" == *"▶"*upgrade* ]]
  [ "$(grep -cF '⚠ talos VERSION is now talos --to-version VERSION; talos VERSION stops working on 2027-01-15' <<< "${stderr}")" -eq 1 ]
  unset ORRERY_RENAMES_WARNED
  DRY_RUN=1 run --separate-stderr "${UPGRADE}" kubernetes v1.36.7
  [ "${status}" -eq 0 ]
  [ "$(grep -cF '⚠ kubernetes VERSION is now kubernetes --to-version VERSION' <<< "${stderr}")" -eq 1 ]
  run --separate-stderr make -C "${ROOT}" -n upgrade-talos VERSION=v1.14.7
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'scripts/upgrade.sh talos --to-version "v1.14.7"'* ]]
  [ "$(grep -cF '⚠ VERSION is now TO_VERSION' <<< "${stderr}")" -eq 1 ]
  [ "$(grep -cF '⚠ make upgrade-talos is now make talos-upgrade' <<< "${output}")" -eq 1 ]
  run --separate-stderr make -C "${ROOT}" -n upgrade-k8s VERSION=v1.36.7
  [[ "${output}" == *'scripts/upgrade.sh kubernetes --to-version "v1.36.7"'* ]]
  [ "$(grep -cF '⚠ make upgrade-k8s is now make k8s-upgrade' <<< "${output}")" -eq 1 ]
}

@test "a version missing names the make variable too" {
  run -2 --separate-stderr "${ROOT}/scripts/upgrade.sh" talos
  [[ "${stderr}" == *"talos needs --to-version VERSION (with make: TO_VERSION=VERSION)"* ]]
}
