#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# The step table (S26): one line per step, printed before the closing line (scripts/lib/common.sh: step, summary, _on_exit).

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  LIB="${ROOT}/scripts/lib/common.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES ORRERY_TS ORRERY_TS_ACTIVE ORRERY_BANNER_SHOWN ORRERY_RUN_ID ORRERY_MAKE_TARGET ORRERY_LOG_ENABLED ORRERY_LOG_ACTIVE ORRERY_LOG_REGS ORRERY_TTY2 XDG_RUNTIME_DIR
  export HOME="${BATS_TEST_TMPDIR}/home" TMPDIR="${BATS_TEST_TMPDIR}/tmp" ORRERY_BANNER=off
  mkdir -p "${HOME}" "${TMPDIR}"
  T="${BATS_TEST_TMPDIR}/t.sh"
  C="${BATS_TEST_TMPDIR}/child.sh"
}

# mk BODY: a scratch script that sources the library, parses its arguments, then runs BODY.
mk() {
  printf '#!/bin/bash\nsource "%s"\nparse_args "$@"\n%s\n' "${LIB}" "$1" >"${T}"
  chmod +x "${T}"
}

@test "the table lists each step with its duration, before the result line, which stays last" {
  mk 'step "make the VMs"; step "wait for them"; summary "all done"'
  run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  [ "${stderr_lines[0]}" = "==> make the VMs" ]
  [ "${stderr_lines[2]}" = "steps:" ]
  [[ "${stderr_lines[3]}" =~ ^\ \ make\ the\ VMs\ +[0-9]+s$ ]]
  [[ "${stderr_lines[4]}" =~ ^\ \ wait\ for\ them\ +[0-9]+s$ ]]
  [[ "${stderr_lines[5]}" =~ ^✓\ all\ done\ \([0-9]+s\)$ ]]
  [ "${#stderr_lines[@]}" -eq 6 ]
}

@test "a step's duration runs to the next step; the last one to the result line" {
  # SECONDS is set by hand, 10 s and then 20 s apart. Bash keeps counting wall-clock seconds after each assignment, so
  # a read can land a second or two late on a busy machine: each duration may be off by up to 2 s, never more. The
  # other ways of measuring stay far outside those ranges: the last step timed from the start would be 30 s.
  mk 'SECONDS=100; step one; SECONDS=110; step two; SECONDS=130; summary x'
  run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" =~ one\ +([0-9]+)s ]]
  local one="${BASH_REMATCH[1]}"
  [[ "${stderr}" =~ two\ +([0-9]+)s ]]
  local two="${BASH_REMATCH[1]}"
  [ "${one}" -ge 8 ]
  [ "${one}" -le 12 ]
  [ "${two}" -ge 18 ]
  [ "${two}" -le 22 ]
}

@test "with a run log the table sits before the result line and the log line stays last" {
  mk 'run_log_start t; step one; summary x'
  run --separate-stderr "${T}"
  [[ "${stderr_lines[-1]}" =~ ^log: ]]
  [[ "${stderr_lines[-2]}" =~ ^✓\ x ]]
  [[ "${stderr_lines[-3]}" =~ ^\ \ one ]]
  [[ "$(tail -n 1 "$(ls "${HOME}"/.local/state/orrery/local/logs/*.log)")" =~ log: ]]
}

@test "no table under -q, in a data_script, or when the script called no step" {
  mk 'step one; summary x'
  run --separate-stderr "${T}" -q
  [[ "${stderr}" != *steps:* ]]
  mk 'data_script; step one; summary x'
  run --separate-stderr "${T}"
  [[ "${stderr}" != *steps:* ]]
  mk 'info hi; summary x'
  run --separate-stderr "${T}"
  [[ "${stderr}" != *steps:* ]]
}

@test "under GITHUB_ACTIONS the table is inside a ::group:: and the result line outside it" {
  mk 'step one; summary x'
  GITHUB_ACTIONS=true run --separate-stderr "${T}"
  [[ "${stderr}" == *$'::group::steps\n  one'* ]]
  [[ "${stderr_lines[-2]}" == "::endgroup::" ]] || [[ "${stderr}" == *$'::endgroup::\n'*'✓ x'* ]]
  [[ "${stderr_lines[-1]}" =~ ✓\ x ]]
}

@test "a failing run prints the table before the failure line" {
  mk 'step one; false'
  run --separate-stderr "${T}"
  [ "${status}" -eq 1 ]
  [[ "${stderr_lines[-1]}" =~ ^✗\ t.sh\ failed ]]
  [[ "${stderr_lines[-2]}" =~ ^\ \ one ]]
}

@test "a failed check run prints the table before its summary line" {
  mk 'step one; fail f || true; summary'
  run --separate-stderr "${T}"
  [ "${status}" -eq 1 ]
  [[ "${stderr_lines[-1]}" =~ ^✗\ 1\ of\ 1 ]]
  [[ "${stderr_lines[-2]}" =~ ^\ \ one ]]
}

@test "the table keeps inside the banner's width, a long step name is cut" {
  mk "step \"$(printf 'long%.0s ' {1..30})\"; summary x"
  LC_ALL=C.UTF-8 run --separate-stderr "${T}"
  local l
  for l in "${stderr_lines[@]}"; do
    [[ "${l}" == "  "* ]] || continue # the table's lines; the ==> line shows the step as it was given
    [ "$(printf '%s' "${l}" | LC_ALL=C.UTF-8 wc -m)" -le 60 ]
  done
  [[ "${stderr}" == *…* ]]
}

@test "a nested child script prints its own table" {
  printf '#!/bin/bash\nsource "%s"\nparse_args "$@"\nstep inner\nsummary child\n' "${LIB}" >"${C}"
  chmod +x "${C}"
  mk "step outer; \"${C}\"; summary x"
  run --separate-stderr "${T}"
  [ "$(printf '%s\n' "${stderr}" | grep -c '^steps:$')" -eq 2 ]
  [[ "${stderr}" =~ inner ]]
  [[ "${stderr}" =~ outer ]]
}
