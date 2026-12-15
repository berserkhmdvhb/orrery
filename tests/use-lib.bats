#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# use_lib NAME (scripts/lib/common.sh): the one way a script sources a library other than common.sh (S04).

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  LIB="${ROOT}/scripts/lib/common.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}"
}

@test "use_lib loads each library" {
  run bash -c 'source "$1"; use_lib ovh-env; use_lib post; use_lib rolling; use_lib redaction; type -t ovh_env::load post::resources_gone redaction::add' _ "${LIB}"
  [ "${status}" -eq 0 ]
  [ "${#lines[@]}" -eq 3 ]
}

@test "use_lib with an unknown name exits 2 and names the libraries" {
  run bash -c 'source "$1"; use_lib nope' _ "${LIB}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"use_lib: unknown library: nope"* ]]
  run bash -c 'source "$1"; use_lib' _ "${LIB}"
  [ "${status}" -eq 2 ]
}

@test "every library other than common.sh has its case, its shellcheck source line and its source line" {
  local f name
  for f in "${ROOT}"/scripts/lib/*.sh; do
    name="$(basename "${f}" .sh)"
    [ "${name}" != common ] || continue
    grep -q "^    ${name})\$" "${LIB}"
    grep -q "^      # shellcheck source=lib/${name}\.sh disable=SC1091 " "${LIB}"
    grep -q "^      source \"\${REPO_ROOT}/scripts/lib/${name}\.sh\"" "${LIB}"
  done
}

@test "no library loaded by use_lib has a top-level declare, typeset or local (use_lib sources inside a function)" {
  local f
  for f in "${ROOT}"/scripts/lib/*.sh; do
    [ "$(basename "${f}")" != common.sh ] || continue
    run grep -nE '^(declare|typeset|local)([[:space:]]|$)' "${f}"
    [ "${status}" -eq 1 ]
  done
}

@test "no script in scripts/ sources a library other than common.sh directly: it uses use_lib (S04)" {
  run bash -c 'grep -nE "^[[:space:]]*(source|\.)[[:space:]].*lib/[a-z-]+\.sh" "$@" | grep -v "lib/common\.sh"' _ "${ROOT}"/scripts/*.sh "${ROOT}"/scripts/check/*.sh
  [ "${status}" -eq 1 ] || {
    printf '%s\n' "${output}"
    false
  }
}
