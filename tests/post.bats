# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0
# The post-checks (scripts/lib/post.sh): what each local target reads back at its end, and the health section of `make status`. Stubs only: the
# virsh, kubectl, talosctl and git stubs answer from environment variables, and every call lands in $BATS_TEST_TMPDIR/calls.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  stub_path "${BATS_TEST_DIRNAME}/stubs/git" "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES
  export HOME="${BATS_TEST_TMPDIR}/home"
  STATE="${HOME}/.local/state/orrery/local"
  mkdir -p "${STATE}" "${HOME}/.config/orrery"
  printf 'fixture-pass\n' > "${HOME}/.config/orrery/state-passphrase"
  chmod 600 "${HOME}/.config/orrery/state-passphrase"
  : > "${STATE}/talosconfig"
  : > "${STATE}/kubeconfig"
  export ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh" ORRERY_PORT_PROBE=true ORRERY_TALOS_PORT_TRIES=1
  RUNNING3=$' 1   orrery-cp1   running\n 2   orrery-cp2   running\n 3   orrery-cp3   running\n'
  # post FUNCTION [ARG...]: the library function, run from a script that sources it as a target would; its return code is printed last
  printf '#!/usr/bin/env bash\nset -Eeuo pipefail\nsource "%s/scripts/lib/common.sh"\nsource "%s/scripts/lib/post.sh"\nuse_kubeconfig "%s/kubeconfig"\n_verbose_fd_refresh\nrc=0\n"$@" || rc=$?\necho "rc=${rc}"\n' "${ROOT}" "${ROOT}" "${STATE}" > "${BATS_TEST_TMPDIR}/harness.sh"
  chmod +x "${BATS_TEST_TMPDIR}/harness.sh"
  : > "${BATS_TEST_TMPDIR}/calls"
}

post() { "${BATS_TEST_TMPDIR}/harness.sh" "$@"; }
calls() { cat "${BATS_TEST_TMPDIR}/calls"; }

# --- the library: a passing and a failing fixture for each post-check ---------------------------------------------------------

@test "post::machines_up: every VM runs and the Talos port answers" {
  STUB_LIST="${RUNNING3}" run post post::machines_up
  [[ "${output}" == *"every VM runs and answers on the Talos port (3)"* ]]
  [[ "${output}" == *"rc=0" ]]
}

@test "post::machines_up: a VM shut off is a ✗ that names it and the fix" {
  STUB_LIST=$' 1   orrery-cp1   running\n -    orrery-cp2   shut off\n 3   orrery-cp3   running\n' run post post::machines_up
  [[ "${output}" == *"✗ orrery-cp2 is shut off, not running: make start boots it, or run make machines-up again"* ]]
  [[ "${output}" == *"rc=1" ]]
}

@test "post::machines_up: a VM that is not defined at all is a ✗ too" {
  STUB_LIST=$' 1   orrery-cp1   running\n 3   orrery-cp3   running\n' run post post::machines_up
  [[ "${output}" == *"✗ orrery-cp2 is not defined, not running"* ]]
  [[ "${output}" == *"rc=1" ]]
}

@test "post::machines_up: a Talos port that does not answer is a ✗ naming the node and the port" {
  ORRERY_PORT_PROBE=false STUB_LIST="${RUNNING3}" run post post::machines_up
  [[ "${output}" == *"✗ orrery-cp1 (10.231.0.11) does not answer on the Talos port 50000: wait and run make status"* ]]
  [[ "${output}" == *"rc=1" ]]
}

@test "post::machines_up: the probe is retried before it fails" {
  printf '#!/bin/bash\necho probe "$*" >> "$BATS_TEST_TMPDIR/calls"\nexit 1\n' > "${BATS_TEST_TMPDIR}/probe"
  chmod +x "${BATS_TEST_TMPDIR}/probe"
  ORRERY_PORT_PROBE="${BATS_TEST_TMPDIR}/probe" ORRERY_TALOS_PORT_TRIES=2 STUB_LIST=$' 1   orrery-cp1   running\n' run post post::machines_up
  [ "$(calls | grep -c '^probe 10.231.0.11 50000')" -eq 2 ]
}

@test "post::nodes_ready: every node of the nodes file is Ready" {
  run post post::nodes_ready
  [[ "${output}" == *"every node is Ready (3)"* ]]
  [[ "${output}" == *"rc=0" ]]
}

@test "post::nodes_ready: a NotReady node, and a node that is not registered, are each a ✗" {
  STUB_NODES_STATUS="orrery-cp2=False orrery-cp3=none" run post post::nodes_ready
  [[ "${output}" == *"✗ orrery-cp2 is not Ready (False)"* ]]
  [[ "${output}" == *"✗ orrery-cp3 is not Ready (not registered)"* ]]
  [[ "${output}" == *"rc=1" ]]
}

@test "post::nodes_ready: nodes that cannot be listed are a ✗" {
  STUB_NODES_LIST_FAILS=1 run post post::nodes_ready
  [[ "${output}" == *"✗ the nodes cannot be listed (kubectl get nodes): is the cluster up? make cluster-up"* ]]
  [[ "${output}" == *"rc=1" ]]
}

@test "post::talos_versions: the pinned version passes, an older node is a ✗ with the upgrade command" {
  run post post::talos_versions
  [[ "${output}" == *"every node runs Talos "* ]]
  [[ "${output}" == *"rc=0" ]]
  pin=$(tr -d '[:space:]' < "${ROOT}/image/talos-version")
  STUB_TALOS_AT="10.231.0.12=v1.13.0" run post post::talos_versions
  [[ "${output}" == *"✗ orrery-cp2 runs Talos v1.13.0, older than the pin ${pin}"*"make talos-upgrade TO_VERSION=${pin}"* ]]
  [[ "${output}" == *"rc=1" ]]
}

@test "post::talos_services: every service runs; a stuck one is a ✗ naming the node and the service, with no wait" {
  run post post::talos_services
  [[ "${output}" == *"every Talos service runs on 3 nodes"* ]]
  [[ "${output}" == *"rc=0" ]]
  STUB_SVC_BAD="10.231.0.12=ext-qemu-guest-agent=down" run post post::talos_services
  [[ "${output}" == *"✗ orrery-cp2: ext-qemu-guest-agent is not running; the last event: talosctl --nodes 10.231.0.12 -e 10.231.0.11 services"* ]]
  [[ "${output}" != *"orrery-cp1:"* ]]
  [[ "${output}" == *"rc=1" ]]
  [ "$(calls | grep -c 'get services -o json')" -eq 6 ] # one read per node, twice: no polling
}

@test "post::talos_services: unreadable services are a ✗" {
  STUB_SVC_FAILS=1 run post post::talos_services
  [[ "${output}" == *"✗ orrery-cp1: services cannot be read (talosctl get services)"* ]]
  [[ "${output}" == *"rc=1" ]]
}

@test "post::cluster_up: reads all three, so one ✗ does not hide another" {
  run post post::cluster_up
  [[ "${output}" == *"rc=0" ]]
  STUB_NODES_STATUS="orrery-cp2=False" STUB_TALOS_AT="10.231.0.13=v1.13.0" STUB_SVC_BAD="10.231.0.11=apid=unhealthy" run post post::cluster_up
  [[ "${output}" == *"✗ orrery-cp2 is not Ready"* ]]
  [[ "${output}" == *"✗ orrery-cp3 runs Talos v1.13.0"* ]]
  [[ "${output}" == *"✗ orrery-cp1: apid is running but unhealthy"* ]]
  [[ "${output}" == *"rc=1" ]]
}

@test "post::apps_synced: every Application Synced and Healthy passes" {
  run post post::apps_synced
  [[ "${output}" == *"every Argo CD Application is Synced and Healthy (22)"* ]]
  [[ "${output}" == *"rc=0" ]]
}

@test "post::apps_synced: an OutOfSync and a Degraded Application are each a ✗ naming it" {
  STUB_APPS=$'root Synced Healthy\nloki OutOfSync Healthy\ntempo Synced Degraded\n' run post post::apps_synced
  [[ "${output}" == *"✗ the Application loki is OutOfSync/Healthy, not Synced/Healthy: make gitops-status"* ]]
  [[ "${output}" == *"✗ the Application tempo is Synced/Degraded, not Synced/Healthy"* ]]
  [[ "${output}" != *"✗ the Application root"* ]]
  [[ "${output}" == *"rc=1" ]]
}

@test "post::apps_synced: no Application to read is a ⚠, not a ✗ (gitops-up has not run)" {
  STUB_APPS=' ' run post post::apps_synced
  [[ "${output}" == *"⚠ no Argo CD Application can be read: make gitops-up installs Argo CD"* ]]
  [[ "${output}" == *"rc=0" ]]
}

@test "post::gitops_up: the root's synced revision is the remote's: ✓, and the remote is asked for the repository and the revision" {
  run post post::gitops_up git@github.com:someone/thing.git main
  [[ "${output}" == *"the root Application is synced to main of git@github.com:someone/thing.git (0123456789ab)"* ]]
  [[ "${output}" == *"rc=0" ]]
  calls | grep -qxF 'git ls-remote git@github.com:someone/thing.git main'
}

@test "post::gitops_up: a synced revision that differs from ls-remote is a ✗ with both short revisions" {
  STUB_LSREMOTE_SHA=fedcba9876543210fedcba9876543210fedcba98 run post post::gitops_up git@github.com:someone/thing.git main
  [[ "${output}" == *"✗ the root Application synced 0123456789ab, but main of git@github.com:someone/thing.git is fedcba987654: wait for Argo CD to sync (make gitops-status), then run make status"* ]]
  [[ "${output}" == *"rc=1" ]]
}

@test "post::gitops_up: a remote that cannot be read is a ⚠ naming the repository, exit 0, and never the key" {
  key="${BATS_TEST_TMPDIR}/deploy-key"
  printf 'FAKE-PRIVATE-KEY-SENTINEL\n' > "${key}"
  STUB_LSREMOTE_FAILS=1 run post post::gitops_up git@github.com:someone/thing.git main "${key}"
  [[ "${output}" == *"⚠ cannot read main of git@github.com:someone/thing.git (git ls-remote), so the synced revision 0123456789ab is not compared"* ]]
  [[ "${output}" == *"rc=0" ]]
  [[ "${output}" != *"✗"* ]]
  [[ "${output}" != *FAKE-PRIVATE-KEY-SENTINEL* ]]
}

@test "post::gitops_up: a root Application whose revision cannot be read is a ✗" {
  STUB_ROOT_UNREADABLE=1 run post post::gitops_up git@github.com:someone/thing.git main
  [[ "${output}" == *"✗ the root Application's synced revision cannot be read: make status"* ]]
  [[ "${output}" == *"rc=1" ]]
}

@test "post::machines_down: nothing left passes; a network left is a ✗ naming the fix" {
  run post post::machines_down
  [[ "${output}" == *"rc=0" ]]
  STUB_NETS=$' orrery-net   active   yes   yes\n' run post post::machines_down
  [[ "${output}" == *"leftover network:"*"orrery-net"* ]]
  [[ "${output}" == *"✗ the lab is not fully gone (see the lines above): make status lists what is left"* ]]
  [[ "${output}" == *"rc=1" ]]
}

# The node list is a checked step: no check passes over zero nodes, or over only some of them. A node missing from the hosts file is orrery-cp9.
@test "a node with no address in the hosts file is a ✗ naming it, and no check passes over the rest" {
  printf '{"orrery-cp1": {"role": "controlplane"}, "orrery-cp9": {"role": "controlplane"}}\n' > "${BATS_TEST_TMPDIR}/nodes.json"
  export ORRERY_NODES_FILE="${BATS_TEST_TMPDIR}/nodes.json" STUB_LIST="${RUNNING3}"
  for f in post::nodes_ready post::talos_versions post::talos_services post::machines_up; do
    run post "${f}"
    [[ "${output}" == *"✗ orrery-cp9 has no address in network/hosts.json: make machines-up writes it"* ]] || { echo "${f}: ${output}"; false; }
    [[ "${output}" == *"rc=1" ]]
    [[ "${output}" != *"✓"* ]]
  done
}

@test "an unreadable node list is a ✗ and never a ✓ over 0 nodes" {
  export ORRERY_NODES_FILE="${BATS_TEST_TMPDIR}/missing.json" STUB_LIST="${RUNNING3}"
  for f in post::nodes_ready post::talos_versions post::talos_services post::machines_up; do
    run post "${f}"
    [[ "${output}" == *"✗ the node list cannot be read from "*"missing.json and network/hosts.json: make machines-up writes them"* ]] || { echo "${f}: ${output}"; false; }
    [[ "${output}" == *"rc=1" ]]
    [[ "${output}" != *"✓"* && "${output}" != *"(0)"* ]]
  done
  printf '{}\n' > "${BATS_TEST_TMPDIR}/empty.json"
  ORRERY_NODES_FILE="${BATS_TEST_TMPDIR}/empty.json" run post post::nodes_ready
  [[ "${output}" == *"empty.json lists no node: make machines-up writes it"* ]]
  [[ "${output}" == *"rc=1" ]]
}

@test "a nodes file with no control plane is a ✗, not a traceback" {
  printf '{"orrery-w1": {"role": "worker"}}\n' > "${BATS_TEST_TMPDIR}/nodes.json"
  export ORRERY_NODES_FILE="${BATS_TEST_TMPDIR}/nodes.json"
  for f in post::talos_versions post::talos_services; do
    run post "${f}"
    [[ "${output}" == *"✗ "*"nodes.json has no control plane: make machines-up writes it"* ]]
    [[ "${output}" != *Traceback* && "${output}" != *"✓"* ]]
    [[ "${output}" == *"rc=1" ]]
  done
}

@test "post::check_talos_services does not wait on an unreadable node list" {
  export ORRERY_NODES_FILE="${BATS_TEST_TMPDIR}/missing.json" ORRERY_SERVICES_TIMEOUT_SECONDS=100
  run post post::check_talos_services
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ the node list cannot be read"* ]]
  [[ "${output}" != *"waiting for every Talos service"* ]]
}

@test "post::talos_versions: a talosctl version that fails on one node is a ✗ naming it, the others still checked" {
  STUB_TALOS_AT="10.231.0.12=v1.13.0" STUB_TALOS_UNREADABLE=1 run post post::talos_versions
  [[ "${output}" == *"✗ orrery-cp1: its Talos version cannot be read (talosctl version)"* ]]
  [[ "${output}" == *"✗ orrery-cp3: its Talos version cannot be read"* ]]
  [[ "${output}" == *"rc=1" ]]
}

@test "the post-checks only read: no call writes, applies, deletes or starts anything" {
  STUB_LIST="${RUNNING3}" run post post::machines_up
  run post post::cluster_up
  run post post::apps_synced
  run post post::gitops_up git@github.com:someone/thing.git main
  run ! grep -E '^(tofu|virsh (start|shutdown|destroy|define|undefine)|kubectl .*(apply|delete|patch|create|label|annotate)|age) ' "${BATS_TEST_TMPDIR}/calls"
}

@test "the library, run directly, says it is a library" {
  run bash "${ROOT}/scripts/lib/post.sh" -h
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"source scripts/lib/post.sh"* ]]
}

# --- the targets run their post-check last, and a ✗ ends them ------------------------------------------------------------------

# a plan with one change: a destroy that is not "No changes"
CHANGE='{"resource_changes":[{"address":"stub_thing.this","type":"stub_thing","change":{"actions":["delete"]}}]}'
lab_env() {
  export ORRERY_YES=1
  printf '#!/bin/bash\necho preflight >> "$BATS_TEST_TMPDIR/calls"\n' > "${BATS_TEST_TMPDIR}/preflight"
  printf '#!/bin/bash\necho image >> "$BATS_TEST_TMPDIR/calls"\necho /cache/talos.qcow2\n' > "${BATS_TEST_TMPDIR}/image"
  chmod +x "${BATS_TEST_TMPDIR}/preflight" "${BATS_TEST_TMPDIR}/image"
  export ORRERY_PREFLIGHT_FILE="${BATS_TEST_TMPDIR}/preflight" ORRERY_IMAGE_FILE="${BATS_TEST_TMPDIR}/image"
}

@test "machines.sh up: the VM read-back comes after the apply and its verify plan, before the closing line" {
  lab_env
  STUB_LIST_AFTER_APPLY="${RUNNING3}" run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -eq 0 ]
  a=$(calls | grep -n ' apply ' | tail -1 | cut -d: -f1)
  v=$(calls | grep -n 'plan .*/verify$' | cut -d: -f1)
  l=$(calls | grep -n '^virsh .* list --all' | tail -1 | cut -d: -f1)
  [ "${a}" -lt "${v}" ] && [ "${v}" -lt "${l}" ]
  [[ "${output}" == *"every VM runs and answers on the Talos port (3)"*"the machines are up"* ]]
}

@test "machines.sh up: a VM that is not running after the apply ends the run with ✗ and exit 1" {
  lab_env
  STUB_LIST_AFTER_APPLY=$' 1   orrery-cp1   running\n -    orrery-cp2   shut off\n 3   orrery-cp3   running\n' run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ orrery-cp2 is shut off, not running"* ]]
  [[ "${output}" != *"the machines are up"* ]]
}

@test "machines.sh up under DRY_RUN=1 runs no read-back" {
  lab_env
  DRY_RUN=1 run "${ROOT}/scripts/machines.sh" up
  [ "${status}" -eq 0 ]
  [[ "$(calls)" != *"list --all"* ]]
}

@test "machines.sh down: a network left after the destroy ends the run with ✗ and exit 1" {
  lab_env
  STUB_PLAN_JSON="${CHANGE}" STUB_NETS=$' orrery-net   active   yes   yes\n' run "${ROOT}/scripts/machines.sh" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ the lab is not fully gone"* ]]
  [[ "${output}" != *"the machines are destroyed"* ]]
  [ "$(calls | grep -n 'apply' | tail -1 | cut -d: -f1)" -lt "$(calls | grep -n 'net-list' | tail -1 | cut -d: -f1)" ]
}

@test "machines.sh down: a clean host passes the read-back, and it is the status.sh --check that make down has always used" {
  lab_env
  run "${ROOT}/scripts/machines.sh" down
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"no orrery- leftovers"*"the machines are destroyed"* ]]
}

# --- make status: the health section ------------------------------------------------------------------------------------------

@test "status: no lab defined: no health section, one info line, no talosctl or kubectl call" {
  run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"no health section: no lab is defined (make up builds one)"* ]]
  [[ "$(calls)" != *talosctl* && "$(calls)" != *kubectl* ]]
}

@test "status: a stopped lab says so, and nothing waits on a stopped VM" {
  STUB_LIST=$' -    orrery-cp1   shut off\n -    orrery-cp2   shut off\n -    orrery-cp3   shut off\n' STUB_NETS=$' orrery-net   active   yes   yes\n' STUB_POOLS=$' orrery-pool   active   yes\n' STUB_VOLS='' run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"the lab is stopped: start it with make start to check its health"* ]]
  [[ "$(calls)" != *talosctl* && "$(calls)" != *kubectl* ]]
}

@test "status: a running, healthy lab shows the Talos services, the nodes and the Applications in that order, exit 0" {
  STUB_LIST="${RUNNING3}" STUB_NETS=$' orrery-net   active   yes   yes\n' STUB_POOLS=$' orrery-pool   active   yes\n' STUB_VOLS='' run "${ROOT}/scripts/status.sh"
  echo "${output}"
  [ "${status}" -eq 0 ]
  s=${output%%every Talos service runs*}
  [[ "${output}" == *"✓ every Talos service runs on 3 nodes"*"✓ every node is Ready (3)"*"✓ every Argo CD Application is Synced and Healthy"* ]]
  [[ "${output}" != *"✗"* ]]
  [ -n "${s}" ]
}

@test "status: one failing check is a ✗ naming it, and the exit is 1" {
  STUB_NODES_STATUS="orrery-cp3=False" STUB_LIST="${RUNNING3}" STUB_NETS=$' orrery-net   active   yes   yes\n' STUB_POOLS=$' orrery-pool   active   yes\n' STUB_VOLS='' run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ orrery-cp3 is not Ready (False)"* ]]
  [[ "${output}" == *"✓ every Talos service runs on 3 nodes"* ]]
}

@test "status: a stuck Talos service and an Application that is not Healthy are each a ✗, exit 1" {
  STUB_SVC_BAD="10.231.0.12=etcd=unhealthy" STUB_APPS=$'root Synced Progressing\n' STUB_LIST="${RUNNING3}" STUB_NETS=$' orrery-net   active   yes   yes\n' STUB_POOLS=$' orrery-pool   active   yes\n' STUB_VOLS='' run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ orrery-cp2: etcd is running but unhealthy"* ]]
  [[ "${output}" == *"✗ the Application root is Synced/Progressing"* ]]
}

# lab_up: a running lab with its network and pool, as the health tests need it
lab_up() {
  export STUB_LIST="${RUNNING3}" STUB_NETS=$' orrery-net   active   yes   yes\n' STUB_POOLS=$' orrery-pool   active   yes\n' STUB_VOLS=''
}

@test "status: VMs running but the API server not answering says so, with no 'is the cluster up?' and no Kubernetes check" {
  lab_up
  STUB_API_DOWN=1 run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ the Kubernetes API server is not answering yet, though the machines are running: it needs a few minutes after make start; wait a minute and run make status again"* ]]
  [[ "${output}" != *"make cluster-up"* ]]
  [[ "${output}" != *"cannot be listed"* ]]
  [[ "$(calls)" != *"get nodes"* && "$(calls)" != *"get pods"* ]]
}

@test "status: every pod Running and Ready, or Succeeded, is a ✓ after the Applications" {
  lab_up
  run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ every Argo CD Application is Synced and Healthy"*"✓ every pod is Running and Ready, or Succeeded (3)"* ]]
}

@test "status: Pending pods under 15 minutes after the node boot are a ⚠ naming them, exit 0" {
  lab_up
  STUB_PODS=$'kube-system/coredns-1 Running True\nmonitoring/prometheus-0 Pending \nmonitoring/loki-0 Running False' STUB_NODE_AGE_MIN=5 run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠ 2 pod(s) not ready yet: monitoring/prometheus-0 monitoring/loki-0; still starting: the add-ons take up to about 10 minutes after a start; wait a minute and run make status again"* ]]
  [[ "${output}" != *"✗"* ]]
}

@test "status: the same pods after 15 minutes are a ✗, exit 1" {
  lab_up
  STUB_PODS=$'kube-system/coredns-1 Running True\nmonitoring/prometheus-0 Pending ' STUB_NODE_AGE_MIN=45 run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ 1 pod(s) neither Running and Ready nor Succeeded, 45 min after the newest node booted: monitoring/prometheus-0 (kubectl get pods -A shows why"* ]]
}

@test "status: a node boot time that cannot be read makes a not-ready pod a ✗, never a ⚠" {
  lab_up
  STUB_PODS=$'monitoring/prometheus-0 Pending ' STUB_NODE_AGE_MIN=none run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ 1 pod(s) neither Running and Ready nor Succeeded, the node boot time cannot be read: monitoring/prometheus-0"* ]]
}

@test "status: the age comes from the nodes' Ready transition, not their creation time" {
  lab_up
  STUB_PODS=$'monitoring/prometheus-0 Pending ' STUB_NODE_AGE_MIN=5 run "${ROOT}/scripts/status.sh"
  [[ "$(calls)" == *"lastTransitionTime"* ]]
  [[ "$(calls)" != *"creationTimestamp"* ]]
}

@test "status: a node clock ahead of this one (a negative age) is unreadable: a ✗, never a ⚠" {
  lab_up
  STUB_PODS=$'monitoring/prometheus-0 Pending ' STUB_NODE_AGE_MIN=-10 run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ 1 pod(s) neither Running and Ready nor Succeeded, the node boot time cannot be read: monitoring/prometheus-0"* ]]
}

@test "status: Failed pods are a ⚠ of their own, listed apart, even long after the boot: never a ✗" {
  lab_up
  STUB_PODS=$'kube-system/coredns-1 Running True\napp/cron-1-abc Failed False\napp/cron-2-def Failed False' STUB_NODE_AGE_MIN=300 run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠ failed pods (kept for their logs; their controllers made new ones): app/cron-1-abc app/cron-2-def;"* ]]
  [[ "${output}" == *"✓ every pod is Running and Ready, or Succeeded (1)"* ]]
  [[ "${output}" != *"✗"* ]]
}

@test "status: only Failed pods: the ⚠ stands alone, with no ✓ for zero healthy pods, exit 0" {
  lab_up
  STUB_PODS=$'app/cron-1-abc Failed False\napp/cron-2-def Failed False' run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠ failed pods"* ]]
  [[ "${output}" != *"every pod is Running and Ready"* ]]
  [[ "${output}" != *"✗"* ]]
}

@test "status: a Failed pod and a Pending one after 15 minutes: the ⚠ for the first, the ✗ for the second only" {
  lab_up
  STUB_PODS=$'app/cron-1-abc Failed False\nmonitoring/prometheus-0 Pending ' STUB_NODE_AGE_MIN=45 run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"⚠ failed pods"*"app/cron-1-abc"* ]]
  [[ "${output}" == *"✗ 1 pod(s) neither Running and Ready nor Succeeded, 45 min after the newest node booted: monitoring/prometheus-0 ("* ]]
}

@test "status: pods that cannot be listed are a ✗, and so is a cluster that lists none" {
  lab_up
  STUB_PODS_FAILS=1 run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ the pods cannot be listed (kubectl get pods -A)"* ]]
  STUB_PODS='' run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ the pods cannot be listed"* ]]
}

@test "status: a missing client file is an info line naming it, and no health check runs" {
  rm "${STATE}/kubeconfig"
  STUB_LIST="${RUNNING3}" STUB_NETS=$' orrery-net   active   yes   yes\n' STUB_POOLS=$' orrery-pool   active   yes\n' STUB_VOLS='' run "${ROOT}/scripts/status.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"no health section: ~/.local/state/orrery/local/kubeconfig is missing (make cluster-up writes it)"* ]]
  [[ "$(calls)" != *talosctl* && "$(calls)" != *kubectl* ]]
}

@test "status --check: the teardown read-back runs no health check, even with VMs running" {
  STUB_LIST="${RUNNING3}" run "${ROOT}/scripts/status.sh" --check
  [ "${status}" -eq 1 ]
  [[ "$(calls)" != *talosctl* && "$(calls)" != *kubectl* ]]
}

@test "status: the node list has no trailing space" {
  STUB_LIST="${RUNNING3}" STUB_NETS=$' orrery-net   active   yes   yes\n' STUB_POOLS=$' orrery-pool   active   yes\n' STUB_VOLS='' run "${ROOT}/scripts/status.sh"
  [[ "${output}" == *"nodes: orrery-cp1 orrery-cp2 orrery-cp3"$'\n'* ]]
}

@test "post::nodes_ready with -v shows the kubectl read, retried inside retry, as a ▷ line; without -v none" {
  ORRERY_VERBOSE=1 run --separate-stderr post post::nodes_ready
  [[ "${stderr}" == *"▷ kubectl --kubeconfig "*" get nodes "* ]]
  run --separate-stderr post post::nodes_ready
  [[ "${stderr}" != *"▷"* ]]
}
