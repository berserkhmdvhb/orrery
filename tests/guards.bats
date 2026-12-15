#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# The guards of scripts/lib/common.sh (docs/operations/scripts.md): a second source, root, missing variables, an unsafe secret file and an API
# that does not answer each stop a script early with one ✗ line and exit 2, before it does anything.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  LIB="${ROOT}/scripts/lib/common.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.local/state/orrery/local"
  T="${BATS_TEST_TMPDIR}/t.sh"
  F="${HOME}/secret"
}

# mk BODY: a scratch script that sources the library, then runs BODY.
mk() {
  printf '#!/bin/bash\nsource "%s"\n%s\n' "${LIB}" "$1" > "${T}"
  chmod +x "${T}"
}

# stub_dir NAME BODY: a per-test stub (NAME) in front of the shared ones.
stub_dir() {
  mkdir -p "${BATS_TEST_TMPDIR}/s"
  printf '#!/bin/bash\n%s\n' "$2" > "${BATS_TEST_TMPDIR}/s/$1"
  chmod +x "${BATS_TEST_TMPDIR}/s/$1"
  stub_path "${BATS_TEST_TMPDIR}/s"
}

@test "sourcing the library twice is a no-op, and a child script still loads its own copy" {
  mk 'info() { echo changed; }
source "'"${LIB}"'"
info
bash -c "source \"'"${LIB}"'\"; type -t ok"'
  run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == $'changed\nfunction' ]]
}

@test "refuse_root: a root uid is refused with one line and exit 2" {
  mk '_uid() { echo 0; }
refuse_root
echo ran'
  run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ orrery never needs root; run it as your user"* ]]
  [[ "${output}" != *ran* ]]
}

@test "refuse_root: another uid passes" {
  mk '_uid() { echo 1000; }
refuse_root
echo ran'
  run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == ran ]]
}

@test "need_lab refuses root, and a script that does not call it (every scripts/check/ script) is not stopped" {
  mk '_uid() { echo 0; }
need_lab cluster'
  run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"orrery never needs root"* ]]
  mk '_uid() { echo 0; }
echo ran'
  run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  run grep -rn 'need_lab\|refuse_root' "${ROOT}"/scripts/check/
  [ "${status}" -eq 1 ]
}

@test "need_secret_file: a missing file is refused, with its hint" {
  mk 'need_secret_file "$1" "make something"'
  run --separate-stderr "${T}" "${F}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ ~/secret is missing (make something)"* ]]
}

@test "need_secret_file: a symlink is refused, even to a good file" {
  printf x > "${F}.real"
  chmod 600 "${F}.real"
  ln -s "${F}.real" "${F}"
  mk 'need_secret_file "$1"'
  run --separate-stderr "${T}" "${F}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ ~/secret is a symlink"* ]]
}

@test "need_secret_file: a directory is refused" {
  mkdir -m 700 "${F}"
  mk 'need_secret_file "$1"'
  run --separate-stderr "${T}" "${F}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ ~/secret is not a regular file"* ]]
}

@test "need_secret_file: mode 644 is refused; 600 and 400 pass" {
  printf x > "${F}"
  mk 'need_secret_file "$1"'
  chmod 644 "${F}"
  run --separate-stderr "${T}" "${F}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ ~/secret must have mode 600 (run: chmod 600 ~/secret)"* ]]
  chmod 600 "${F}"
  run "${T}" "${F}"
  [ "${status}" -eq 0 ]
  chmod 400 "${F}"
  run "${T}" "${F}"
  [ "${status}" -eq 0 ]
}

@test "need_secret_file: a file of another owner is refused (stat is stubbed here; no real ownership changes)" {
  printf x > "${F}"
  chmod 600 "${F}"
  stub_dir stat 'echo "$((UID + 1)) 600"'
  mk 'need_secret_file "$1"'
  run --separate-stderr "${T}" "${F}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ ~/secret is owned by another user"* ]]
}

@test "need_cluster: a kubectl that fails gives one ✗ naming the kubeconfig and make status, exit 2" {
  stub_dir kubectl 'echo "$*" >> "$BATS_TEST_TMPDIR/kcalls"; exit 1'
  mk 'need_cluster
echo ran'
  run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ the Kubernetes API does not answer (kubeconfig ~/.local/state/orrery/local/kubeconfig); run make status"* ]]
  [[ "${output}" != *ran* ]]
  [[ "$(cat "${BATS_TEST_TMPDIR}/kcalls")" == "--kubeconfig ${HOME}/.local/state/orrery/local/kubeconfig --request-timeout=10s get --raw /readyz" ]]
}

@test "need_cluster: an answering API passes; ORRERY_ENV=ovh and a given path pick their kubeconfig" {
  stub_dir kubectl 'echo "$*" >> "$BATS_TEST_TMPDIR/kcalls"'
  mk 'need_cluster; need_cluster "$1"'
  ORRERY_ENV=ovh run "${T}" /given/kubeconfig
  [ "${status}" -eq 0 ]
  [[ "$(sed -n 1p "${BATS_TEST_TMPDIR}/kcalls")" == "--kubeconfig ${HOME}/.local/state/orrery/ovh/kubeconfig "* ]]
  [[ "$(sed -n 2p "${BATS_TEST_TMPDIR}/kcalls")" == "--kubeconfig /given/kubeconfig "* ]]
}

@test "need_secret_file: every message shows the path as ~/..., never the expanded home directory" {
  mk 'need_secret_file "$1"'
  run --separate-stderr "${T}" "${F}"
  [[ "${stderr}" == *"✗ ~/secret is missing"* && "${stderr}" != *"${HOME}"* ]]
  printf x > "${F}.real"
  ln -s "${F}.real" "${F}"
  run --separate-stderr "${T}" "${F}"
  [[ "${stderr}" == *"✗ ~/secret is a symlink"* && "${stderr}" != *"${HOME}"* ]]
  rm "${F}"
  mkdir "${F}"
  run --separate-stderr "${T}" "${F}"
  [[ "${stderr}" == *"✗ ~/secret is not a regular file"* && "${stderr}" != *"${HOME}"* ]]
  rmdir "${F}"
  printf x > "${F}"
  chmod 644 "${F}"
  run --separate-stderr "${T}" "${F}"
  [[ "${stderr}" == *"✗ ~/secret must have mode 600 (run: chmod 600 ~/secret)"* && "${stderr}" != *"${HOME}"* ]]
  chmod 600 "${F}"
  stub_dir stat 'echo "$((UID + 1)) 600"'
  run --separate-stderr "${T}" "${F}"
  [[ "${stderr}" == *"✗ ~/secret is owned by another user"* && "${stderr}" != *"${HOME}"* ]]
}

# --- usability: a stopped lab ---

# lab_virsh BODY: a per-test virsh that prints BODY for `list`.
lab_virsh() {
  stub_dir kubectl 'exit 1'
  stub_dir virsh "$(printf 'cat <<EOF\n%s\nEOF' "$1")"
}

@test "need_cluster: a lab with every node shut off says so and names make start" {
  lab_virsh ' Id   Name         State
-------------------------------
 -    orrery-cp1   shut off
 -    orrery-w1    shut off
 -    orrery-w2    shut off'
  mk 'need_cluster'
  run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ the lab is stopped (3 of 3 nodes shut off): run make start"* ]]
  [[ "${stderr}" != *"run make status"* ]]
}

@test "need_cluster: some nodes shut off are counted, and make start is named" {
  lab_virsh ' Id   Name         State
-------------------------------
 1    orrery-cp1   running
 -    orrery-w1    shut off
 -    orrery-w2    shut off'
  mk 'need_cluster'
  run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ the Kubernetes API does not answer (2 of 3 nodes shut off): run make start"* ]]
}

@test "need_cluster: every node running, or a virsh that fails, keeps the message about make status" {
  lab_virsh ' Id   Name         State
-------------------------------
 1    orrery-cp1   running
 2    orrery-w1    running'
  mk 'need_cluster'
  run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ the Kubernetes API does not answer (kubeconfig ~/.local/state/orrery/local/kubeconfig); run make status"* ]]
  stub_dir virsh 'echo "error: failed to connect" >&2; exit 1'
  run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"run make status"* ]]
}

@test "need_cluster: ORRERY_ENV=ovh never reads libvirt" {
  lab_virsh ' -    orrery-cp1   shut off'
  mk 'need_cluster'
  ORRERY_ENV=ovh run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"run make status"* && "${stderr}" != *"lab is stopped"* ]]
}
