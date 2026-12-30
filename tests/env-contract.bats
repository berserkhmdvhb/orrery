#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0

# The environment contract (docs/operations/scripts.md, Environments): a per-environment value comes from one lib/common.sh function,
# and a local-only script refuses ORRERY_ENV=ovh. Nothing here talks to libvirt, OpenStack or a cluster: a virsh stub records its calls.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS DRY_RUN ORRERY_ENV ORRERY_NODES_FILE
  export NO_COLOR=1 HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.local/state/orrery/ovh"
  # a virsh that only records that it ran (this test's own, not the shared stub)
  printf '#!/bin/bash\necho "virsh $*" >> "%s/virsh-calls"\n' "${BATS_TEST_TMPDIR}" >"${BATS_TEST_TMPDIR}/virsh"
  chmod +x "${BATS_TEST_TMPDIR}/virsh"
  export ORRERY_VIRSH="${BATS_TEST_TMPDIR}/virsh"
  cd "${ROOT}" || return 1
}

# scan AWKTEST: the lines of scripts/*.sh and scripts/check/*.sh (not lib/) where AWKTEST holds, outside a comment and outside a quoted
# heredoc (help text): the same skipping as tests/env.bats's state-directory guard.
scan() {
  awk '
    FNR == 1 { term = "" }
    term != "" { if ($0 == term) term = ""; next }
    /^[ \t]*#/ { next }
    '"$1"' { print FILENAME ":" FNR ": " $0 }
    match($0, /<<-?[ ]*.?[A-Z]+/) { t = substr($0, RSTART, RLENGTH); gsub(/[^A-Z]/, "", t); term = t }' scripts/*.sh scripts/check/*.sh
}

# allowed FILE-PREFIX-PATTERN...: reads scan output on stdin and prints the lines no entry excuses. An entry is "script|text|reason": the
# line is excused when it is in that script and holds that text.
unexcused() {
  local line entry f t hit
  while IFS= read -r line; do
    hit=0
    for entry in "$@"; do
      f=${entry%%|*} t=${entry#*|} t=${t%%|*}
      [[ "${line}" == "scripts/${f}:"* && "${line}" == *"${t}"* ]] && hit=1
    done
    [[ "${hit}" == 1 ]] || printf '%s\n' "${line}"
  done
}

@test "no per-environment file name outside lib/common.sh" {
  hits=$(scan '/nodes(-ovh)?\.json|hosts(-ovh)?\.json|talos-secrets|endpoints\.json|ovh-openstack\.env|config\/orrery\/ovh\.env|backup-s3\.env|telegram\.env/' | unexcused \
    'capacity.sh|${work}/nodes.json|a temp file of kubectl get nodes, not the environment nodes file' \
    'certs.sh|talos-secrets-import|the name of a make target in a message, not a path' \
    'certs.sh|talos-secrets-export|the name of a make target in a message, not a path')
  [ -z "${hits}" ] || {
    echo "${hits}"
    false
  }
}

@test "local-only scripts refuse ovh and run no virsh" {
  for s in virt.sh stop.sh start.sh; do
    args=()
    [ "${s}" != virt.sh ] || args=(list)
    ORRERY_ENV=ovh run -2 scripts/"${s}" ${args[@]+"${args[@]}"}
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"${s} works on the local environment only"* ]]
  done
  [ ! -e "${BATS_TEST_TMPDIR}/virsh-calls" ]
}

@test "every wrong-environment refusal exits 2" {
  # local-only scripts under ovh, ovh-only scripts and the roots of tofu.sh under local, one script under an unknown value: no tool is reached
  ORRERY_ENV=ovh run -2 scripts/virt.sh list
  ORRERY_ENV=ovh run -2 scripts/stop.sh
  ORRERY_ENV=ovh run -2 scripts/start.sh
  ORRERY_ENV=ovh run -2 scripts/state.sh move
  ORRERY_ENV=local run -2 scripts/ovh-check.sh
  ORRERY_ENV=local run -2 scripts/ovh-allowlist-check.sh
  ORRERY_ENV=local run -2 scripts/ovh-firewall.sh
  ORRERY_ENV=local run -2 scripts/tofu.sh ovh plan
  ORRERY_ENV=ovh run -2 scripts/tofu.sh machines plan
  ORRERY_ENV=prod run -2 scripts/stop.sh
  [[ "${output}" == *"ORRERY_ENV must be local or ovh, got: prod"* ]]
  [ ! -e "${BATS_TEST_TMPDIR}/virsh-calls" ]
}

# status.sh was local-only until T7d: on ovh it reads the OpenStack project instead (tests/post.ovh.bats), and still runs no virsh.
@test "status.sh on ovh reads openstack and runs no virsh" {
  printf '#!/bin/bash\necho "openstack $*" >> "%s/os-calls"\necho "[]"\n' "${BATS_TEST_TMPDIR}" >"${BATS_TEST_TMPDIR}/openstack"
  chmod +x "${BATS_TEST_TMPDIR}/openstack"
  mkdir -p "${HOME}/.config/orrery"
  printf 'OS_AUTH_URL=u\nOS_IDENTITY_API_VERSION=3\nOS_USER_DOMAIN_NAME=d\nOS_PROJECT_DOMAIN_NAME=d\nOS_PROJECT_ID=p\nOS_USERNAME=n\nOS_PASSWORD=w\nOS_REGION_NAME=DE1\n' >"${HOME}/.config/orrery/ovh-openstack.env"
  chmod 600 "${HOME}/.config/orrery/ovh-openstack.env"
  PATH="${BATS_TEST_TMPDIR}:${PATH}" ORRERY_ENV=ovh run scripts/status.sh
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"no lab in the region"* ]]
  [ -s "${BATS_TEST_TMPDIR}/os-calls" ]
  [ ! -e "${BATS_TEST_TMPDIR}/virsh-calls" ]
}

@test "no libvirt wording in a message ovh can print" {
  # scripts that call need_local refuse before any message; the others must not name libvirt or a VM
  hits=$(scan '/(info|ok|warn|die|confirm|step|banner|fail|pass|err)[ (]/ && (/libvirt/ || / VM/)' | unexcused \
    'preflight.sh||local-only by design: machines.sh and start.sh call it on the local branch only, and its virt.sh call refuses ovh' \
    'machines.sh|under running VMs|inside the local branch of machines.sh up (ORRERY_ENV != ovh)' \
    'machines.sh|stop the VMs first|inside the local branch of machines.sh up (ORRERY_ENV != ovh)' \
    'machines.sh|the libvirt machines: the VMs|the local branch of machines.sh down')
  while read -r f; do hits=$(grep -v "^${f}:" <<<"${hits}" || true); done < <(grep -l '^need_local' scripts/*.sh)
  [ -z "${hits}" ] || {
    echo "${hits}"
    false
  }
}

@test "the four environment functions" {
  run bash -c 'source scripts/lib/common.sh; orrery_env_label; orrery_machines_desc; orrery_endpoints_file'
  [ "${lines[0]}" = local ]
  [ "${lines[1]}" = "the libvirt VMs, their disks and the network" ]
  [ "${lines[2]}" = "${HOME}/.local/state/orrery/local/endpoints.json" ]
  ORRERY_ENV=ovh run bash -c 'source scripts/lib/common.sh; orrery_env_label; orrery_machines_desc; orrery_endpoints_file; need_local'
  [ "${status}" -eq 2 ]
  [ "${lines[0]}" = ovh ]
  [ "${lines[1]}" = "the OVHcloud servers, their data volumes, the load balancer, the router and the network" ]
  [ "${lines[2]}" = "${HOME}/.local/state/orrery/ovh/endpoints.json" ]
  run bash -c 'source scripts/lib/common.sh; need_local; echo fine'
  [ "${output}" = fine ]
}

# The dry runs of the scripts that differ per environment name only their own environment's files.
@test "environment-aware dry runs never name the other environment's files" {
  export DRY_RUN=1 ORRERY_YES=1
  S="${HOME}/.local/state/orrery/local"
  for env in local ovh; do
    out=""
    for cmd in "down.sh" "cluster.sh up" "cluster.sh down" "machines.sh down"; do
      ORRERY_ENV="${env}" run -0 bash -c 'scripts/'"${cmd}"' 2>&1'
      out+="${output}"$'\n'
    done
    if [ "${env}" = ovh ]; then
      for bad in /nodes.json /hosts.json 'talos-secrets.yaml.age"' "${S}/talosconfig" "${S}/kubeconfig"; do
        [[ "${out}" != *"${bad}"* ]] || {
          echo "ovh output names ${bad}"
          false
        }
      done
      [[ "${out}" == *"${HOME}/.local/state/orrery/ovh/talosconfig"* ]]
      [[ "${out}" == *"the OVHcloud servers, their data volumes"* ]]
      [[ "${out}" != *libvirt* ]]
    else
      # the ovh environment's files, not the substring -ovh (the banner prints the branch and the ▶ lines the checkout path, and either may end in -ovh):
      # its state folder, its credentials file, and the old -ovh file names (nodes-ovh.json, hosts-ovh.json, talos-secrets-ovh.yaml.age, -ovh.env)
      for bad in "${HOME}/.local/state/orrery/ovh/" ovh-openstack.env -ovh.json -ovh.yaml -ovh.env; do
        [[ "${out}" != *"${bad}"* ]] || {
          echo "local output names the ovh file ${bad}"
          false
        }
      done
      [[ "${out}" == *"${S}/talosconfig"* ]]
      [[ "${out}" == *"the libvirt VMs, their disks and the network"* ]]
    fi
  done
}
