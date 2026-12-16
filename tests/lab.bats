#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0

# The lab scripts that wrap what the Makefile used to do inline: machines.sh, cluster.sh and down.sh. tofu and the libvirt
# tools are stubs; the calls they get are in $BATS_TEST_TMPDIR/calls.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.config/orrery" "${HOME}/.local/state/orrery/local"
  printf 'fixture-pass\n' > "${HOME}/.config/orrery/state-passphrase"
  chmod 600 "${HOME}/.config/orrery/state-passphrase"
  export ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh"
  printf '#!/bin/bash\necho preflight "$*" >> "$BATS_TEST_TMPDIR/calls"\n' > "${BATS_TEST_TMPDIR}/preflight"
  printf '#!/bin/bash\necho image >> "$BATS_TEST_TMPDIR/calls"\necho /cache/talos.qcow2\n' > "${BATS_TEST_TMPDIR}/image"
  chmod +x "${BATS_TEST_TMPDIR}/preflight" "${BATS_TEST_TMPDIR}/image"
  export ORRERY_PREFLIGHT_FILE="${BATS_TEST_TMPDIR}/preflight" ORRERY_IMAGE_FILE="${BATS_TEST_TMPDIR}/image"
  # cluster up ends with `certs.sh bundle`: the talosctl, age and age-keygen stubs of tests/stubs/certs, the backup key, a runtime directory
  mkdir -p "${BATS_TEST_TMPDIR}/certs-stubs" "${BATS_TEST_TMPDIR}/run"
  ln -s "${BATS_TEST_DIRNAME}/stubs/certs/talosctl" "${BATS_TEST_DIRNAME}/stubs/certs/age" "${BATS_TEST_DIRNAME}/stubs/certs/age-keygen" "${BATS_TEST_TMPDIR}/certs-stubs/"
  export PATH="${BATS_TEST_TMPDIR}/certs-stubs:${PATH}" XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run"
  printf '# created: stub\nAGE-SECRET-KEY-STUBSECRET\n' > "${HOME}/.config/orrery/backup-age.key"
  chmod 600 "${HOME}/.config/orrery/backup-age.key"
  "${BATS_TEST_DIRNAME}/stubs/certs/mkca" "${BATS_TEST_TMPDIR}/os"
  export STUB_OS_CA="${BATS_TEST_TMPDIR}/os/os-ca.crt" STUB_TALOSCONFIG_FILE="${BATS_TEST_TMPDIR}/os/talosconfig"
  # machines up and cluster up end with a post-check that reads back: the VMs the apply made and their Talos port (the probe is `true`), and the
  # bundle cluster up just wrote (the decrypted bundle holds the talosconfig's CA)
  export STUB_LIST_AFTER_APPLY=$' 1   orrery-cp1   running\n 2   orrery-cp2   running\n 3   orrery-cp3   running\n' ORRERY_PORT_PROBE=true
  printf 'certs:\n  os:\n    crt: %s\n' "$(base64 -w0 < "${BATS_TEST_TMPDIR}/os/os-ca.crt")" > "${BATS_TEST_TMPDIR}/plain.yaml"
  export STUB_AGE_PLAIN="${BATS_TEST_TMPDIR}/plain.yaml"
  : > "${BATS_TEST_TMPDIR}/calls"
}

calls() { cat "${BATS_TEST_TMPDIR}/calls"; }
# the four VMs of tests/fixtures/nodes-grow.json, as the post-check of machines up lists them after the apply
GROW_LIST=$' 1   orrery-cp1   running\n 2   orrery-cp2   running\n 3   orrery-w1   running\n 4   orrery-w2   running\n'
# a plan with one change: an apply or destroy that skips "No changes"
CHANGE='{"resource_changes":[{"address":"stub_thing.this","type":"stub_thing","change":{"actions":["create"]}}]}'

@test "machines.sh up: preflight, then the image, then tofu apply with the image path" {
  ORRERY_YES=1 run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"▶"* ]]
  [ "$(calls | grep -n '^preflight' | cut -d: -f1)" -lt "$(calls | grep -n '^image$' | cut -d: -f1)" ]
  calls | grep -q 'machines apply'
  calls | grep -q '^image_file=/cache/talos.qcow2$'
}

@test "machines.sh up: the apply of the guard-approved plan is followed by a verify plan with the plan's arguments" {
  f="${ROOT}/tests/fixtures/nodes-grow.json"
  STUB_LIST_AFTER_APPLY="${GROW_LIST}" ORRERY_YES=1 ORRERY_NODES_FILE="${f}" run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"a second plan shows no changes (machines)"* ]]
  [ "$(calls | grep -n 'machines apply .*/plan$' | cut -d: -f1)" -lt "$(calls | grep -n 'machines plan .*-out=.*/verify$' | cut -d: -f1)" ]
  calls | grep -qF -- "machines plan -input=false -no-color -var nodes_file=${f} -out="
  STUB_VERIFY_PLAN_JSON="${CHANGE}" ORRERY_YES=1 run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"applied, but a second plan still shows changes (machines)"* ]]
}

@test "machines.sh up: a failing preflight stops before the image and tofu" {
  printf '#!/bin/bash\necho preflight >> "$BATS_TEST_TMPDIR/calls"\nexit 1\n' > "${BATS_TEST_TMPDIR}/preflight"
  run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -ne 0 ]
  [[ "$(calls)" != *image* ]]
  [[ "$(calls)" != *tofu* ]]
}

@test "machines.sh up under DRY_RUN=1 prints the plan and runs nothing" {
  DRY_RUN=1 run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"▶"*tofu.sh* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "machines.sh down asks first, and with ORRERY_YES=1 destroys with a placeholder image" {
  run "${ROOT}/scripts/machines.sh" down < /dev/null
  [ "${status}" -ne 0 ]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
  STUB_PLAN_JSON="${CHANGE}" ORRERY_YES=1 run "${ROOT}/scripts/machines.sh" down
  [ "${status}" -eq 0 ]
  calls | grep -q 'machines plan .*-destroy'
  calls | grep -q 'machines apply .*/plan$'
  calls | grep -q '^image_file=/nonexistent/destroy-placeholder.qcow2$'
}

@test "cluster.sh up: apply, then talosconfig and kubeconfig written with mode 600" {
  STUB_PLAN_JSON="${CHANGE}" ORRERY_YES=1 run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -eq 0 ]
  calls | grep -q 'talos apply .*/plan$'
  calls | grep -q 'talos output -raw talosconfig'
  calls | grep -q 'talos output -raw kubeconfig'
  [ "$(stat -c %a "${HOME}/.local/state/orrery/local/talosconfig")" = 600 ]
  [ "$(stat -c %a "${HOME}/.local/state/orrery/local/kubeconfig")" = 600 ]
  [[ "${output}" == *"mode 600"* ]]
}

# no_temp: no mktemp leftover (<file>.XXXXXX) in the state directory (a bare ! does not fail a bats test)
no_temp() { if compgen -G "${HOME}/.local/state/orrery/local/*.??????" >/dev/null; then echo "temp file left"; return 1; fi; }

# The client files are written to a temp file in the same directory and renamed only when `tofu output` succeeded.
@test "cluster.sh up: the client files hold the tofu output, mode 600, and no temp file stays" {
  printf 'KUBE-CONTENT\n' > "${BATS_TEST_TMPDIR}/kc"
  STUB_KUBECONFIG_FILE="${BATS_TEST_TMPDIR}/kc" run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -eq 0 ]
  cmp "${HOME}/.local/state/orrery/local/talosconfig" "${STUB_TALOSCONFIG_FILE}"
  [ "$(cat "${HOME}/.local/state/orrery/local/kubeconfig")" = KUBE-CONTENT ]
  [ "$(stat -c %a "${HOME}/.local/state/orrery/local/talosconfig")" = 600 ]
  [ "$(stat -c %a "${HOME}/.local/state/orrery/local/kubeconfig")" = 600 ]
  no_temp
}

@test "cluster.sh up: a failing tofu output keeps the previous client file byte for byte (mode 600)" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs" # a retried command fails here on purpose: no real pauses
  for f in talosconfig kubeconfig; do
    d="${HOME}/.local/state/orrery/local/${f}"
    printf 'OLD-%s\n' "${f}" > "${d}"
    chmod 600 "${d}"
    STUB_FAIL_ARGS="output -raw ${f}" run "${ROOT}/scripts/cluster.sh" up
    [ "${status}" -ne 0 ]
    [ "$(cat "${d}")" = "OLD-${f}" ]
    [ "$(stat -c %a "${d}")" = 600 ]
    no_temp
    rm -f "${HOME}/.local/state/orrery/local/talosconfig" "${HOME}/.local/state/orrery/local/kubeconfig"
  done
}

@test "cluster.sh up: a failing tofu output with no previous file leaves no file, empty or temp" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs" # a retried command fails here on purpose: no real pauses
  for f in talosconfig kubeconfig; do
    STUB_FAIL_ARGS="output -raw ${f}" run "${ROOT}/scripts/cluster.sh" up
    [ "${status}" -ne 0 ]
    [ ! -e "${HOME}/.local/state/orrery/local/${f}" ]
    no_temp
    rm -f "${HOME}/.local/state/orrery/local/talosconfig" "${HOME}/.local/state/orrery/local/kubeconfig"
  done
}

@test "cluster.sh up: waits for /readyz, then for every node, before the check mark" {
  run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -eq 0 ]
  [ "$(calls | grep -n 'get --raw /readyz' | head -1 | cut -d: -f1)" -gt "$(calls | grep -n 'output -raw kubeconfig' | cut -d: -f1)" ]
  [ "$(calls | grep -n 'get nodes -o name' | head -1 | cut -d: -f1)" -gt "$(calls | grep -n 'get --raw /readyz' | head -1 | cut -d: -f1)" ]
  calls | grep -q 'wait --for=condition=Ready node --all --timeout='
  [[ "${output}" == *"✓ the cluster is up ("*"s)"* ]]
}

@test "cluster.sh up: the kubectl wait timeout is whole seconds, at least 1 and at most ORRERY_READY_TIMEOUT_SECONDS" {
  ORRERY_READY_TIMEOUT_SECONDS=7 STUB_NODES_SLEEP=2 run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -eq 0 ]
  t=$(calls | sed -n 's/.* wait --for=condition=Ready node --all --timeout=\([0-9]*\)s$/\1/p')
  [[ "${t}" =~ ^[0-9]+$ ]]
  [ "${t}" -ge 1 ]
  [ "${t}" -le 7 ]
}

@test "cluster.sh up: every node runs the pinned Talos, or the run ends with the node and the exact upgrade command" {
  run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -eq 0 ]
  [ "$(calls | grep -c 'talosctl .* version')" -eq 7 ] # one per node, the probe of certs.sh bundle, then the post-check's read of each node
  pin=$(tr -d '[:space:]' < "${ROOT}/image/talos-version")
  STUB_TALOS_AT="10.231.0.12=v1.13.0" run "${ROOT}/scripts/cluster.sh" up
  echo "${output}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"✗"*"orrery-cp2"*"v1.13.0"*"make talos-upgrade TO_VERSION=${pin}"* ]]
  [[ "${output}" != *"the cluster is up"* ]]
}

@test "cluster.sh up: the post-check reads the nodes, the versions and the services again, last, before the closing line" {
  run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"post-check: the nodes, the Talos versions and the Talos services, read back"*"every node is Ready (3)"*"✓ the cluster is up"* ]]
  [ "$(calls | grep -n 'get nodes -o jsonpath' | cut -d: -f1)" -gt "$(calls | grep -n 'get --raw /readyz' | tail -1 | cut -d: -f1)" ]
  [ "$(calls | grep -n 'get services -o json' | tail -1 | cut -d: -f1)" -gt "$(calls | grep -n '^age ' | tail -1 | cut -d: -f1)" ]
}

@test "cluster.sh up: a node that is not Ready at the end ends the run with ✗ and exit 1, naming it" {
  STUB_NODES_STATUS="orrery-cp2=False" run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ orrery-cp2 is not Ready (False)"* ]]
  [[ "${output}" != *"the cluster is up"* ]]
}

@test "cluster.sh up: a node whose Talos version cannot be read ends the run too" {
  STUB_TALOS_UNREADABLE=1 run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"✗"*"Talos version"* ]]
}

@test "cluster.sh up: an API that never answers dies at ORRERY_READY_TIMEOUT_SECONDS, with no check mark" {
  ORRERY_READY_TIMEOUT_SECONDS=1 ORRERY_READY_POLL_SECONDS=0 STUB_API_DOWN=1 STUB_HEALTH_FAILS=1 run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"/readyz"*"within 1s"* ]]
  [[ "${output}" != *"the cluster is up"* ]]
  calls | grep -q 'talosctl .*health --wait-timeout 10s'
  [[ "${output}" == *"context deadline exceeded"* ]]
}

@test "cluster.sh up: a node that never turns Ready dies with the node list and the health summary" {
  ORRERY_READY_TIMEOUT_SECONDS=1 ORRERY_READY_POLL_SECONDS=0 STUB_NODES_NOT_READY=1 STUB_HEALTH_FAILS=1 run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"not Ready"*"within 1s"* ]]
  [[ "${output}" == *"orrery-cp1 NotReady"* ]]
  [[ "${output}" == *"context deadline exceeded"* ]]
  [[ "${output}" != *"the cluster is up"* ]]
}

@test "cluster.sh up: fewer nodes registered than nodes.json lists is a timeout, not a pass" {
  ORRERY_READY_TIMEOUT_SECONDS=1 ORRERY_READY_POLL_SECONDS=0 STUB_NODE_COUNT=2 run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"2 of 3 nodes"* ]]
  [[ "${output}" != *"the cluster is up"* ]]
}

@test "cluster.sh up: an API that never answers, too few nodes, and a node never Ready each exit 124" {
  ORRERY_READY_TIMEOUT_SECONDS=1 ORRERY_READY_POLL_SECONDS=0 STUB_API_DOWN=1 STUB_HEALTH_FAILS=1 run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -eq 124 ]
  ORRERY_READY_TIMEOUT_SECONDS=1 ORRERY_READY_POLL_SECONDS=0 STUB_NODE_COUNT=2 run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -eq 124 ]
  ORRERY_READY_TIMEOUT_SECONDS=1 ORRERY_READY_POLL_SECONDS=0 STUB_NODES_NOT_READY=1 STUB_HEALTH_FAILS=1 run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -eq 124 ]
}

@test "cluster.sh up: a Talos service that does not run before the time limit exits 124" {
  ORRERY_SERVICES_TIMEOUT_SECONDS=1 ORRERY_SERVICES_POLL_SECONDS=0 STUB_SVC_BAD="10.231.0.12=ext-qemu-guest-agent=down" run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -eq 124 ]
}

@test "cluster.sh up under DRY_RUN=1 writes no client file" {
  DRY_RUN=1 run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -eq 0 ]
  [ ! -e "${HOME}/.local/state/orrery/local/talosconfig" ]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "cluster.sh down asks first, then destroys and removes the two client files" {
  touch "${HOME}/.local/state/orrery/local/talosconfig" "${HOME}/.local/state/orrery/local/kubeconfig"
  run "${ROOT}/scripts/cluster.sh" down < /dev/null
  [ "${status}" -ne 0 ]
  [ -e "${HOME}/.local/state/orrery/local/talosconfig" ]
  STUB_PLAN_JSON="${CHANGE}" ORRERY_YES=1 run "${ROOT}/scripts/cluster.sh" down
  [ "${status}" -eq 0 ]
  calls | grep -q 'talos plan .*-destroy'
  [ ! -e "${HOME}/.local/state/orrery/local/talosconfig" ]
  [ ! -e "${HOME}/.local/state/orrery/local/kubeconfig" ]
}

@test "down.sh asks once, then runs the cluster destroy and the machines destroy in that order" {
  run "${ROOT}/scripts/down.sh" < /dev/null
  [ "${status}" -ne 0 ]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
  STUB_PLAN_JSON="${CHANGE}" ORRERY_YES=1 run "${ROOT}/scripts/down.sh"
  [ "${status}" -eq 0 ]
  [ "$(calls | grep -n 'talos plan .*-destroy' | head -1 | cut -d: -f1)" -lt "$(calls | grep -n 'machines plan .*-destroy' | head -1 | cut -d: -f1)" ]
  [ "$(calls | grep -c ' apply ')" = 2 ]
}

# make up NODES_FILE=<file>: the Makefile exports ORRERY_NODES_FILE (absolute); every tofu apply and destroy then gets -var nodes_file=<file>.
@test "ORRERY_NODES_FILE: machines up and down, cluster up and down pass -var nodes_file= to tofu; unset, they pass none" {
  f="${ROOT}/tests/fixtures/nodes-grow.json"
  STUB_LIST_AFTER_APPLY="${GROW_LIST}" ORRERY_YES=1 ORRERY_NODES_FILE="${f}" run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -eq 0 ]
  calls | grep -qF "machines plan -input=false -out="
  calls | grep -qF -- "-var nodes_file=${f}"
  calls | grep -q 'machines apply .*/plan$'
  STUB_PLAN_JSON="${CHANGE}" ORRERY_NODES_FILE="${f}" ORRERY_YES=1 run "${ROOT}/scripts/machines.sh" down
  calls | grep -qF "machines plan -input=false -no-color -destroy -var nodes_file=${f}"
  STUB_PLAN_JSON="${CHANGE}" ORRERY_NODES_FILE="${f}" ORRERY_YES=1 STUB_NODE_COUNT=4 run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -eq 0 ]
  calls | grep -qF "talos plan -input=false -no-color -var nodes_file=${f}"
  STUB_PLAN_JSON="${CHANGE}" ORRERY_NODES_FILE="${f}" ORRERY_YES=1 run "${ROOT}/scripts/cluster.sh" down
  calls | grep -qF "talos plan -input=false -no-color -destroy -var nodes_file=${f}"
  # the -var arguments reach the plan, never the apply
  run ! grep -E ' apply .*nodes_file' "${BATS_TEST_TMPDIR}/calls"
  : > "${BATS_TEST_TMPDIR}/calls"
  ORRERY_YES=1 run "${ROOT}/scripts/machines.sh" up
  [[ "$(calls)" != *nodes_file* ]]
}

@test "ORRERY_NODES_FILE: cluster.sh up waits for the node count of that file (4), not of nodes.json (3)" {
  ORRERY_NODES_FILE="${ROOT}/tests/fixtures/nodes-grow.json" ORRERY_READY_TIMEOUT_SECONDS=3 ORRERY_READY_POLL_SECONDS=1 STUB_NODE_COUNT=3 run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -eq 124 ]
  [[ "${output}" == *"only 3 of 4 nodes registered"* ]]
}

# The guard of machines-up: a plan that replaces or destroys the libvirt network while an orrery- VM runs cuts every VM off (the
# first grow attempt: records/0002-three-control-planes.md), so it refuses before apply.
RUNNING=$' Id   Name         State\n------------------------------\n 7    orrery-cp1   running\n'
REPLACE='{"resource_changes":[{"address":"libvirt_network.this","type":"libvirt_network","change":{"actions":["delete","create"]}}]}'
ADD='{"resource_changes":[{"address":"libvirt_domain.this[\"orrery-cp2\"]","type":"libvirt_domain","change":{"actions":["create"]}},{"address":"libvirt_network.this","type":"libvirt_network","change":{"actions":["no-op"]}}]}'

@test "machines.sh up refuses a plan that replaces the network while an orrery- VM runs, naming the resource, and never applies" {
  STUB_LIST="${RUNNING}" STUB_PLAN_JSON="${REPLACE}" run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*"libvirt_network.this"*"stop the VMs first (make down)"* ]]
  [[ "${output}" == *orrery-cp1* ]]
  [[ "$(calls)" != *"machines apply"* ]]
}

@test "machines.sh up allows a network replace when no orrery- VM runs" {
  ORRERY_YES=1 STUB_PLAN_JSON="${REPLACE}" run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -eq 0 ]
  calls | grep -q 'machines apply'
}

@test "machines.sh up allows adding a domain to running VMs" {
  ORRERY_YES=1 STUB_LIST="${RUNNING}" STUB_PLAN_JSON="${ADD}" run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -eq 0 ]
  calls | grep -q 'machines apply'
}

@test "machines.sh up refuses a destroy of the network too, and a plan it cannot read" {
  STUB_LIST="${RUNNING}" STUB_PLAN_JSON='{"resource_changes":[{"address":"libvirt_network.this","type":"libvirt_network","change":{"actions":["delete"]}}]}' run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -eq 1 ]
  STUB_LIST="${RUNNING}" STUB_PLAN_JSON='not json' run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"could not read the plan"* ]]
}

@test "machines.sh down is not guarded: it destroys with VMs running" {
  STUB_PLAN_JSON="${CHANGE}" STUB_LIST="${RUNNING}" ORRERY_YES=1 run "${ROOT}/scripts/machines.sh" down
  [ "${status}" -eq 0 ]
  calls | grep -q 'machines plan .*-destroy'
}

@test "machines.sh up: after the guard it prints the plan summary, confirms, and applies exactly the guarded plan file" {
  STUB_PLAN_JSON='{"resource_changes":[{"address":"libvirt_domain.this[\"orrery-cp2\"]","type":"libvirt_domain","change":{"actions":["create"]}},{"address":"libvirt_volume.base","type":"libvirt_volume","change":{"actions":["update"]}}]}' ORRERY_YES=1 run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Plan: 1 to add, 1 to change, 0 to destroy."* ]]
  [[ "${output}" == *"ORRERY_YES=1: confirmed: apply this plan to the machines?"* ]]
  plan=$(calls | grep -o 'machines plan .*-out=[^ ]*' | sed 's/.*-out=//')
  calls | grep -qF "machines apply ${plan}"
  [ "$(calls | grep -c 'machines apply')" -eq 1 ]
  [ ! -e "${plan}" ]
}

@test "machines.sh up: the confirmation declined (no terminal, no ORRERY_YES) applies nothing" {
  run "${ROOT}/scripts/machines.sh" up < /dev/null
  [ "${status}" -eq 2 ]
  [[ "$(calls)" != *"machines apply"* ]]
}

# check_talos_services: after the versions, every Talos service of every node runs and is healthy or has no health check.
@test "cluster.sh up: every Talos service runs on every node: one check mark" {
  run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ every Talos service runs on 3 nodes"* ]]
  [ "$(calls | grep -c 'talosctl .* get services -o json')" -eq 6 ] # the wait, then the post-check's read
  calls | grep -q 'talosctl .*--nodes 10.231.0.12 --endpoints 10.231.0.11 get services -o json'
}

@test "cluster.sh up: a service that does not run past ORRERY_SERVICES_TIMEOUT_SECONDS ends the run with the node, the service and the hint" {
  ORRERY_SERVICES_TIMEOUT_SECONDS=1 ORRERY_SERVICES_POLL_SECONDS=0 STUB_SVC_BAD="10.231.0.12=ext-qemu-guest-agent=down" run "${ROOT}/scripts/cluster.sh" up
  echo "${output}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"✗ orrery-cp2: ext-qemu-guest-agent"*"not running"* ]]
  [[ "${output}" == *"talosctl --nodes 10.231.0.12 -e 10.231.0.11 services"* ]]
  [[ "${output}" != *"orrery-cp1: "* ]]
  [[ "${output}" != *"every Talos service runs"* ]]
  [[ "${output}" != *"the cluster is up"* ]]
}

@test "cluster.sh up: a service that becomes running on the second poll passes" {
  ORRERY_SERVICES_TIMEOUT_SECONDS=30 ORRERY_SERVICES_POLL_SECONDS=0 STUB_SVC_BAD_POLLS=1 STUB_SVC_BAD="10.231.0.12=ext-qemu-guest-agent=down" run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ every Talos service runs on 3 nodes"* ]]
  [ "$(cat "${BATS_TEST_TMPDIR}/svc-polls-10.231.0.12")" -eq 3 ] # bad, good, then the post-check's read
}

@test "cluster.sh up: a running service that stays unhealthy fails too" {
  ORRERY_SERVICES_TIMEOUT_SECONDS=1 ORRERY_SERVICES_POLL_SECONDS=0 STUB_SVC_BAD="10.231.0.13=apid=unhealthy" run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"✗ orrery-cp3: apid"*"unhealthy"* ]]
}

@test "cluster.sh up: services that cannot be read fail the check" {
  ORRERY_SERVICES_TIMEOUT_SECONDS=1 ORRERY_SERVICES_POLL_SECONDS=0 STUB_SVC_FAILS=1 run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"✗ orrery-cp1"*"services cannot be read"* ]]
}

@test "cluster.sh up on ovh: the services hint carries the endpoint, with the API address masked" {
  state="${HOME}/.local/state/orrery/ovh"
  mkdir -p "${state}"
  printf '{"api_address": "203.0.113.9", "nodes": {"orrery-ovh-cp1": {"talos_port": 50001, "private_mac": "fa:16:3e:00:00:01"}, "orrery-ovh-cp2": {"talos_port": 50002, "private_mac": "fa:16:3e:00:00:02"}, "orrery-ovh-cp3": {"talos_port": 50003, "private_mac": "fa:16:3e:00:00:03"}}}\n' > "${state}/endpoints.json"
  ORRERY_ENV=ovh ORRERY_SERVICES_TIMEOUT_SECONDS=1 ORRERY_SERVICES_POLL_SECONDS=0 STUB_SVC_BAD="$(jq -r '.[1].ip' "${ROOT}/network/hosts.ovh.json")=ext-qemu-guest-agent=down" run "${ROOT}/scripts/cluster.sh" up
  echo "${output}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"✗"*"-e <api>:50001 services"* ]]
  [[ "${output}" != *"203.0.113.9"* ]]
}

# banner_first OUTPUT: the banner's first line comes before the first ▶ line of the merged output (a bare ! does not fail a bats test)
banner_first() {
  local b a
  local out="$1"
  b=$(grep -n "^orrery · " <<<"${out}" | head -1 | cut -d: -f1)
  a=$(grep -n "▶" <<<"${out}" | head -1 | cut -d: -f1)
  [ -n "${b}" ] && [ -n "${a}" ] && [ "${b}" -lt "${a}" ]
}

@test "the banner comes before the first ▶ line: machines.sh up, cluster.sh up and down.sh" {
  unset ORRERY_BANNER_SHOWN # set when this run is itself under make scripts-check
  ORRERY_YES=1 run "${ROOT}/scripts/machines.sh" up
  banner_first "${output}"
  run "${ROOT}/scripts/cluster.sh" up
  banner_first "${output}"
  ORRERY_YES=1 run "${ROOT}/scripts/down.sh"
  banner_first "${output}"
}

@test "the old ORRERY_READY_TIMEOUT still works as ORRERY_READY_TIMEOUT_SECONDS, with the ⚠ once" {
  ORRERY_READY_TIMEOUT=1 ORRERY_READY_POLL_SECONDS=0 STUB_API_DOWN=1 STUB_HEALTH_FAILS=1 run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"/readyz"*"within 1s"* ]]
  [ "$(grep -cF '⚠ ORRERY_READY_TIMEOUT is now ORRERY_READY_TIMEOUT_SECONDS; ORRERY_READY_TIMEOUT stops working on 2027-01-15' <<<"${output}")" -eq 1 ]
}

@test "the old ORRERY_SERVICES_TIMEOUT still works as ORRERY_SERVICES_TIMEOUT_SECONDS, with the ⚠ once" {
  ORRERY_SERVICES_TIMEOUT=1 ORRERY_SERVICES_POLL_SECONDS=0 STUB_SVC_BAD="10.231.0.12=ext-qemu-guest-agent=down" run "${ROOT}/scripts/cluster.sh" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"✗ orrery-cp2: ext-qemu-guest-agent"*"not running"* ]]
  [ "$(grep -cF '⚠ ORRERY_SERVICES_TIMEOUT is now ORRERY_SERVICES_TIMEOUT_SECONDS; ORRERY_SERVICES_TIMEOUT stops working on 2027-01-15' <<<"${output}")" -eq 1 ]
}

# The first plan after the 2026-12-14 rename holds only moves: no-op with previous_address. It is no change.
MOVES='{"resource_changes":[{"address":"libvirt_network.this","previous_address":"libvirt_network.net","type":"libvirt_network","change":{"actions":["no-op"]}},{"address":"libvirt_domain.this[\"orrery-cp1\"]","previous_address":"libvirt_domain.node[\"orrery-cp1\"]","type":"libvirt_domain","change":{"actions":["no-op"]}}]}'

@test "machines.sh up: a plan of only moved resources passes the network guard with running VMs and counts no change" {
  ORRERY_YES=1 STUB_LIST="${RUNNING}" STUB_PLAN_JSON="${MOVES}" run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Plan: 0 to add, 0 to change, 0 to destroy."* ]]
  [[ "${output}" != *"✗"* ]]
}
