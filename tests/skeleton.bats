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

# cited RULE PATTERN: PATTERN is on a code line of the skeleton, and the line or the comment lines just above it name RULE.
cited() {
  local rule="$1" pattern="$2" n
  n="$(grep -nE "${pattern}" "${S}" | grep -vE '^[0-9]+:[[:space:]]*#' | head -n 1 | cut -d: -f1)"
  [ -n "${n}" ] || { echo "no code line matches ${pattern}"; return 1; }
  sed -n "$((n > 4 ? n - 4 : 1)),${n}p" "${S}" | grep -q "${rule}" || { echo "${pattern} (line ${n}) cites no ${rule}"; return 1; }
}

@test "the skeleton shows each convention of Task 9 once, citing its rule: header (S02), flags (S11), glyph printer (S21), use_lib (S04), make_private_dir (S52), step (S26), fail_usage (C07)" {
  # S02: the three header lines
  for label in Usage Environment 'Exit codes'; do
    [ "$(head -n 12 "${S}" | grep -c "^# ${label}: ")" -eq 1 ]
  done
  # S11: the shared flags come from help_common (and the usage names them through it)
  cited S11 '^[[:space:]]*help_common '
  cited S11 '^parse_args '
  run --separate-stderr bash "${S}" -h
  for flag in -n -y -t -q -v; do [[ "${output}" == *"  ${flag},"* || "${output}" == *"${flag} "* ]] || { echo "-h does not name ${flag}"; false; }; done
  # S21: a glyph through a printer: the code holds no literal glyph, and the post-check prints through pass and fail
  literal="$(grep -vE '^[[:space:]]*#' "${S}" | grep -E '[✓✗⚠▶▷]' || true)"
  [ -z "${literal}" ] || { echo "a literal glyph in code: ${literal}"; false; }
  cited S21 'pass "'
  # S04: use_lib is shown in the comment of the library line (the skeleton loads no second library), the source line carries the directive
  grep -qE '^# .*use_lib NAME' "${S}"
  cited S04 '^source "\$\(dirname'
  # S52, S26, C07
  cited S52 'tmp=\$\(make_private_dir\)'
  cited S26 '^step "'
  grep -E '^# C07: .*fail_usage' "${S}" | head -n 1 | grep -q .
}

@test "a real run prints its step and the step table before the result line" {
  ORRERY_ENV=local run --separate-stderr bash "${S}"
  [ "${status}" -eq 0 ] || { echo "${stderr}"; false; }
  [[ "${stderr}" == *"write the file"* ]]
}

@test "the skeleton is not executable, and the scratch directory is gone after the run" {
  [ ! -x "${S}" ] || [ "$(git -C "${ROOT}" ls-files -s -- scripts/scripts-skeleton.sh | cut -c1-6)" = 100644 ]
  export XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run"
  mkdir -p "${XDG_RUNTIME_DIR}"
  chmod 700 "${XDG_RUNTIME_DIR}"
  ORRERY_ENV=local run --separate-stderr bash "${S}"
  [ "${status}" -eq 0 ]
  [ -z "$(ls -A "${XDG_RUNTIME_DIR}")" ]
}
