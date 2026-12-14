#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# scripts/scripts-skeleton.sh, the working template of a script (docs/operations/scripts.md, "Writing a script"), and .editorconfig.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  S="${ROOT}/scripts/scripts-skeleton.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES
  export HOME="${BATS_TEST_TMPDIR}/home"
  export ORRERY_BANNER=off
  mkdir -p "${HOME}/.local/state/orrery/local" "${HOME}/.local/state/orrery/ovh"
}

@test "-h exits 0 and the usage names its environment variables and exit codes" {
  run --separate-stderr bash "${S}" -h
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Usage:"* ]]
  [[ "${output}" == *"ORRERY_ENV"* ]]
  [[ "${output}" == *"DRY_RUN"* ]]
  [[ "${output}" == *"Exit codes"* ]]
}

@test "DRY_RUN=1 on local and on ovh: the ▶ line of the action, nothing runs" {
  for e in local ovh; do
    ORRERY_ENV="${e}" DRY_RUN=1 run --separate-stderr bash "${S}"
    [ "${status}" -eq 0 ] || { echo "${e}: ${status} ${stderr}"; false; }
    [[ "${stderr}" == *"▶ write_private "*"/skeleton.txt printf"* ]] || { echo "${e}: ${stderr}"; false; }
    [ ! -e "${HOME}/.local/state/orrery/${e}/skeleton.txt" ]
  done
}

@test "a real run on local writes its file, the post-check prints its ✓, exit 0" {
  ORRERY_ENV=local run --separate-stderr bash "${S}"
  [ "${status}" -eq 0 ] || { echo "${stderr}"; false; }
  [[ "${stderr}" == *"✓ "*"skeleton.txt"* ]]
  [ "$(cat "${HOME}/.local/state/orrery/local/skeleton.txt")" = "hello from the skeleton" ]
}

@test "a post-check that reads back something else prints ✗ and exits 1" {
  mkdir -p "${BATS_TEST_TMPDIR}/s"
  printf '#!/bin/bash\necho something else\n' > "${BATS_TEST_TMPDIR}/s/cat"
  chmod +x "${BATS_TEST_TMPDIR}/s/cat"
  stub_path "${BATS_TEST_TMPDIR}/s"
  ORRERY_ENV=local run --separate-stderr bash "${S}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ "*"skeleton.txt"* ]]
}

@test ".editorconfig agrees with the shfmt flags scripts/check/scripts.sh passes" {
  flags=$(grep -oE 'shfmt -d( -[a-z]+( [0-9]+)?)+' "${ROOT}/scripts/check/scripts.sh" | head -n 1)
  [[ "${flags}" == *"-i 2"* && "${flags}" == *"-ci"* ]]
  size=${flags#*-i }
  size=${size%% *}
  for sec in '[*.sh]' '[*.bats]'; do
    body=$(awk -v s="${sec}" '$0 == s { f = 1; next } /^\[/ { f = 0 } f' "${ROOT}/.editorconfig")
    grep -qx 'indent_style = space' <<<"${body}"
    grep -qx "indent_size = ${size}" <<<"${body}"
    grep -qx 'switch_case_indent = true' <<<"${body}"
  done
}
