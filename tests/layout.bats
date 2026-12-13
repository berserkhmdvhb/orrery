#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# Task 10c1: the per-environment layout. State is ~/.local/state/orrery/<env>, the Talos secrets bundle ~/.config/orrery/<env>/talos-secrets.yaml.age;
# until `make state-move` the old places are used, with one ⚠ per run. Every test runs with a fake HOME.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  LIB="${ROOT}/scripts/lib/common.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES ORRERY_ENV ORRERY_RENAMES_WARNED ORRERY_RUN_ID ORRERY_LOCK_HELD ORRERY_LOG_ACTIVE
  export HOME="${BATS_TEST_TMPDIR}/home" TMPDIR="${BATS_TEST_TMPDIR}/tmp" ORRERY_BANNER=off
  mkdir -p "${HOME}" "${TMPDIR}"
  SR="${HOME}/.local/state/orrery"
  CF="${HOME}/.config/orrery"
  C="${BATS_TEST_TMPDIR}/child.sh"
  P="${BATS_TEST_TMPDIR}/parent.sh"
  WARN='⚠ the local state is still in ~/.local/state/orrery; make state-move moves it to ~/.local/state/orrery/local'
}

# mk FILE BODY: a scratch script that sources the library, then runs BODY.
mk() {
  printf '#!/bin/bash\nsource "%s"\n%s\n' "${LIB}" "$2" >"$1"
  chmod +x "$1"
}
count() { grep -cF -- "$2" <<<"$1" || true; }

@test "a fresh machine: the state directory is .../local, with no ⚠, and the lock creates it with mode 700" {
  mk "${P}" 'orrery_state_dir; env_lock demo'
  run --separate-stderr "${P}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "${SR}/local" ]
  [[ "${stderr}" != *⚠* ]]
  [ "$(stat -c %a "${SR}/local")" = 700 ]
  [ -f "${SR}/local/.lock" ]
  [ ! -e "${SR}/.lock" ]
}

@test "ovh: the state directory is .../ovh, also with local's old files at the root, and no ⚠" {
  mkdir -p "${SR}"
  : >"${SR}/kubeconfig"
  mk "${P}" 'orrery_state_dir'
  ORRERY_ENV=ovh run --separate-stderr "${P}"
  [ "${output}" = "${SR}/ovh" ]
  [[ "${stderr}" != *⚠* ]]
}

@test "each file local's state had at the root keeps the old place in use, with the ⚠ once, also across a child script" {
  mk "${C}" 'orrery_state_dir'
  mk "${P}" 'orrery_state_dir; "$1"' 
  for n in kubeconfig orrery-ca.crt logs host .lock talosconfig talos.tfstate machines.tfstate etcd drills kubeconfig.pre-rotate talosconfig.new talos.tfstate.pre-import; do
    rm -rf "${SR}"
    mkdir -p "${SR}"
    mkdir "${SR}/${n}" 2>/dev/null || : >"${SR}/${n}"
    run --separate-stderr "${P}" "${C}"
    [ "${status}" -eq 0 ]
    [ "${lines[0]}" = "${SR}" ] || { echo "${n}: ${output}"; false; }
    [ "${lines[1]}" = "${SR}" ]
    [ "$(count "${stderr}" "${WARN}")" -eq 1 ] || { echo "${n}: ${stderr}"; false; }
  done
}

@test "local/ present: the new layout is used and nothing is said, whatever not local's sits at the root" {
  mkdir -p "${SR}/local" "${SR}/ovh"
  : >"${SR}/notes.txt"
  mk "${P}" 'orrery_state_dir'
  run --separate-stderr "${P}"
  [ "${output}" = "${SR}/local" ]
  [[ "${stderr}" != *⚠* ]]
}

@test "only ovh/ and a stranger at the root is not local's old state: the new layout, no ⚠" {
  mkdir -p "${SR}/ovh"
  : >"${SR}/notes.txt"
  mk "${P}" 'orrery_state_dir'
  run --separate-stderr "${P}"
  [ "${output}" = "${SR}/local" ]
  [[ "${stderr}" != *⚠* ]]
}

@test "the old place in use: the lock is the root's .lock and no local/ is made" {
  mkdir -p "${SR}"
  : >"${SR}/kubeconfig"
  mk "${P}" 'env_lock demo'
  run --separate-stderr "${P}"
  [ "${status}" -eq 0 ]
  [ -f "${SR}/.lock" ]
  [ ! -e "${SR}/local" ]
}

@test "the bundle: the new path on a fresh machine, with no ⚠" {
  mk "${P}" 'orrery_secrets_bundle'
  run --separate-stderr "${P}"
  [ "${output}" = "${CF}/local/talos-secrets.yaml.age" ]
  [[ "${stderr}" != *⚠* ]]
  ORRERY_ENV=ovh run --separate-stderr "${P}"
  [ "${output}" = "${CF}/ovh/talos-secrets.yaml.age" ]
}

@test "the bundle: the old file is read when the new one is missing, with the ⚠ once, also across a child script" {
  mkdir -p "${CF}"
  : >"${CF}/talos-secrets.yaml.age"
  : >"${CF}/talos-secrets-ovh.yaml.age"
  mk "${C}" 'orrery_secrets_bundle'
  mk "${P}" 'orrery_secrets_bundle; "$1"'
  run --separate-stderr "${P}" "${C}"
  [ "${lines[0]}" = "${CF}/talos-secrets.yaml.age" ] && [ "${lines[1]}" = "${CF}/talos-secrets.yaml.age" ]
  [ "$(count "${stderr}" '⚠ the local Talos secrets bundle is still ~/.config/orrery/talos-secrets.yaml.age; make state-move moves it to ~/.config/orrery/local/talos-secrets.yaml.age')" -eq 1 ]
  ORRERY_ENV=ovh run --separate-stderr "${P}" "${C}"
  [ "${lines[0]}" = "${CF}/talos-secrets-ovh.yaml.age" ]
  [ "$(count "${stderr}" '⚠ the ovh Talos secrets bundle is still ~/.config/orrery/talos-secrets-ovh.yaml.age; make state-move moves it to ~/.config/orrery/ovh/talos-secrets.yaml.age')" -eq 1 ]
}

@test "the bundle: the new file wins when both exist, with no ⚠" {
  mkdir -p "${CF}/local"
  : >"${CF}/talos-secrets.yaml.age"
  : >"${CF}/local/talos-secrets.yaml.age"
  mk "${P}" 'orrery_secrets_bundle'
  run --separate-stderr "${P}"
  [ "${output}" = "${CF}/local/talos-secrets.yaml.age" ]
  [[ "${stderr}" != *⚠* ]]
}
