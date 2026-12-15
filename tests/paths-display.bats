#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0

# S93: a message names a state or config path as ~/..., never the expanded home directory. The ▶ lines show the command that runs, so they keep the real path.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS DRY_RUN ORRERY_ENV ORRERY_NODES_FILE
  export NO_COLOR=1 HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.local/state/orrery/ovh" "${HOME}/.local/state/orrery/local"
  printf '#!/bin/bash\necho "virsh $*" >> "%s/virsh-calls"\n' "${BATS_TEST_TMPDIR}" >"${BATS_TEST_TMPDIR}/virsh"
  chmod +x "${BATS_TEST_TMPDIR}/virsh"
  export ORRERY_VIRSH="${BATS_TEST_TMPDIR}/virsh"
  cd "${ROOT}" || return 1
}

@test "no message names the test HOME: paths print as ~/…" {
  export DRY_RUN=1 ORRERY_YES=1
  local env cmd found=""
  for env in local ovh; do
    for cmd in "down.sh" "cluster.sh up" "cluster.sh down" "machines.sh up" "machines.sh down" "gitops.sh up" "gitops.sh down" "certs.sh rotate" "etcd-offsite.sh" "backup-key.sh"; do
      ORRERY_ENV="${env}" run bash -c 'scripts/'"${cmd}"' 2>&1'
      found+="$(grep -F -- "${HOME}" <<<"${output}" | grep -v '▶' | sed "s|^|${env} ${cmd}: |" || true)"$'\n'
    done
  done
  [ -z "${found//$'\n'/}" ] || {
    printf '%s\n' "${found}"
    false
  }
}

@test "the missing endpoints file and a missing need_file path print as ~/…" {
  ORRERY_ENV=ovh run bash -c 'source scripts/lib/common.sh; talos_endpoint 10.232.0.11' 2>&1
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"~/.local/state/orrery/ovh/endpoints.json is missing"* ]]
  [[ "${output}" != *"${HOME}"* ]]
  run bash -c 'source scripts/lib/common.sh; need_file "${HOME}/nope" "" "make something"' 2>&1
  [[ "${output}" == *"~/nope is missing (make something)"* ]]
  [[ "${output}" != *"${HOME}"* ]]
}
