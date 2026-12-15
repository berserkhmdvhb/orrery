#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# The leading flags -n, -y and -t (parse_args, S11) and the timestamps (S27: start_output, run_log_start, confirm), in scripts/lib/common.sh.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  LIB="${ROOT}/scripts/lib/common.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES ORRERY_TS ORRERY_TS_ACTIVE ORRERY_BREAK_GLASS ORRERY_BANNER_SHOWN ORRERY_RUN_ID ORRERY_MAKE_TARGET ORRERY_LOG_ENABLED ORRERY_LOG_ACTIVE ORRERY_LOG_REGS ORRERY_TTY2 XDG_RUNTIME_DIR
  export HOME="${BATS_TEST_TMPDIR}/home" TMPDIR="${BATS_TEST_TMPDIR}/tmp" ORRERY_BANNER=off
  mkdir -p "${HOME}" "${TMPDIR}"
  T="${BATS_TEST_TMPDIR}/t.sh"
  C="${BATS_TEST_TMPDIR}/child.sh"
  STAMP='[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z '
}

# mk BODY: a scratch script that sources the library, parses its arguments, then runs BODY.
mk() {
  printf '#!/bin/bash\nsource "%s"\nparse_args "$@"\n%s\n' "${LIB}" "$1" >"${T}"
  chmod +x "${T}"
}

@test "-n, -y and -t export DRY_RUN, ORRERY_YES and ORRERY_TS to a child script" {
  printf '#!/bin/bash\necho "dry=${DRY_RUN:-} yes=${ORRERY_YES:-} ts=${ORRERY_TS:-}"\n' >"${C}"
  chmod +x "${C}"
  mk "\"${C}\""
  run "${T}" -n -y -t
  [ "${output}" = "dry=1 yes=1 ts=1" ]
  run "${T}" --dry-run --yes --timestamps
  [ "${output}" = "dry=1 yes=1 ts=1" ]
  run "${T}" -y
  [ "${output}" = "dry= yes=1 ts=" ]
}

@test "the flags are leading options only: script sub -n leaves -n for the script" {
  mk 'echo "args=${args[*]} dry=${DRY_RUN:-}"'
  run "${T}" sub -n
  [ "${output}" = "args=sub -n dry=" ]
}

@test "-t sets ORRERY_TS and nothing else: parse_args stamps nothing" {
  mk 'echo "ts=${ORRERY_TS:-} active=${ORRERY_TS_ACTIVE:-} dry=${DRY_RUN:-} yes=${ORRERY_YES:-}"; echo err >&2'
  run --separate-stderr "${T}" -t
  [ "${output}" = "ts=1 active= dry= yes=" ]
  [ "${stderr}" = err ]
}

@test "-n makes run print the command and skip it" {
  mk 'run touch "$1"'
  run "${T}" -n "${BATS_TEST_TMPDIR}/never"
  [ "${status}" -eq 0 ]
  [ ! -e "${BATS_TEST_TMPDIR}/never" ]
}

@test "-y confirms a plain confirm" {
  mk 'confirm "Go on?"; echo done'
  run "${T}" -y </dev/null
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ORRERY_YES=1: confirmed"* ]]
}

@test "-y does not answer a break-glass operation: exit 2, naming ORRERY_BREAK_GLASS" {
  mk 'confirm_break_glass etcd-recover; echo not-reached'
  run "${T}" -y </dev/null
  [ "${status}" -eq 2 ]
  [[ "${output}" == *ORRERY_BREAK_GLASS* ]]
  [[ "${output}" != *not-reached* ]]
}

@test "start_output with ORRERY_TS=1 stamps stdout and stderr; without it nothing changes" {
  mk 'start_output; echo out; echo err >&2'
  ORRERY_TS=1 run --separate-stderr "${T}"
  [[ "${output}" =~ ^${STAMP}out$ ]]
  [[ "${stderr}" =~ ^${STAMP}err$ ]]
  run --separate-stderr "${T}"
  [ "${output}" = out ]
  [ "${stderr}" = err ]
}

@test "-t with run_log_start stamps the terminal's lines, the closing line included" {
  mk 'run_log_start t; echo out; echo err >&2'
  run --separate-stderr "${T}" -t
  [[ "${output}" =~ ^${STAMP}out$ ]]
  [[ "${stderr_lines[0]}" =~ ^${STAMP}err$ ]]
  [[ "${stderr_lines[-1]}" =~ ^${STAMP}log:\  ]]
}

@test "ORRERY_TS with the log off still stamps; a bad value is exit 2" {
  mk 'run_log_start t; echo out'
  ORRERY_TS=1 ORRERY_LOG_ENABLED=0 run "${T}"
  [[ "${output}" =~ ^${STAMP}out$ ]]
  ORRERY_TS=2 run "${T}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"ORRERY_TS=2: use 1 or 0"* ]]
}

@test "a child script of a stamping run is not stamped twice" {
  printf '#!/bin/bash\nsource "%s"\nparse_args "$@"\nrun_log_start child\necho from-child\n' "${LIB}" >"${C}"
  chmod +x "${C}"
  mk "start_output; \"${C}\""
  ORRERY_TS=1 run --separate-stderr "${T}"
  [[ "${output}" =~ ^${STAMP}from-child$ ]]
  [[ "${stderr_lines[-1]}" =~ ^${STAMP}log:\  ]]
  [[ "${stderr_lines[-1]}" != *Z\ ${STAMP}* ]]
}

@test "on a terminal, confirm's prompt shows before the answer is typed, under stamping (script -qec)" {
  command -v script >/dev/null || skip "script (util-linux) is not installed: the pty test needs it"
  mk 'start_output; confirm "Go on?"; echo confirmed-done'
  NO_COLOR=1 run bash -c '{ sleep 1; echo yes; } | script -qec "$1" /dev/null' _ "${T} -t"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Go on? Type yes to continue:"* ]]
  [[ "${output}" == *confirmed-done* ]]
  local before="${output%%"Type yes to continue:"*}" after="${output#*"Type yes to continue:"}"
  # the typed answer is echoed by the terminal after the prompt, never before it
  [[ "${before}" != *yes* ]]
  [[ "${after}" == *yes* ]]
}

@test "with -t the last lines reach a file before the script returns: the filters are waited for" {
  mk 'start_output; for i in $(seq 1 2000); do echo "o$i"; echo "e$i" >&2; done'
  for _ in 1 2 3; do
    "${T}" -t >"${BATS_TEST_TMPDIR}/o" 2>"${BATS_TEST_TMPDIR}/e"
    [ "$(wc -l <"${BATS_TEST_TMPDIR}/o")" -eq 2000 ]
    [ "$(wc -l <"${BATS_TEST_TMPDIR}/e")" -eq 2000 ]
    [ "$(grep -c "^${STAMP}[oe][0-9]*$" "${BATS_TEST_TMPDIR}/o" "${BATS_TEST_TMPDIR}/e" | tr '\n' ' ')" == "${BATS_TEST_TMPDIR}/o:2000 ${BATS_TEST_TMPDIR}/e:2000 " ]
    [[ "$(tail -n1 "${BATS_TEST_TMPDIR}/o")" == *' o2000' ]]
    [[ "$(tail -n1 "${BATS_TEST_TMPDIR}/e")" == *' e2000' ]]
  done
}

@test "with -t the exit status is unchanged" {
  mk 'start_output; echo x; exit 0'
  run "${T}" -t
  [ "${status}" -eq 0 ]
  mk 'start_output; echo x; exit 3'
  run "${T}" -t
  [ "${status}" -eq 3 ]
}

@test "with -t and a run log, the log and the terminal both get the last line" {
  mk 'run_log_start t; for i in $(seq 1 500); do echo "o$i"; done; echo last-line'
  "${T}" -t >"${BATS_TEST_TMPDIR}/o" 2>"${BATS_TEST_TMPDIR}/e"
  [[ "$(grep -v '^$' "${BATS_TEST_TMPDIR}/o" | tail -n1)" == *' last-line' ]]
  [[ "$(tail -n1 "${BATS_TEST_TMPDIR}/e")" == *'log: '* ]]
  local lg
  lg="$(cat "${HOME}"/.local/state/orrery/*/logs/*.log 2>/dev/null || find "${HOME}" -name '*.log' -exec cat {} +)"
  [[ "${lg}" == *' last-line'* ]]
}

@test "-h of every script names -n/--dry-run, -y/--yes (never break-glass) and -t/--timestamps (R9a-11)" {
  local s out
  for s in "${ROOT}"/scripts/*.sh; do
    out="$("${s}" -h 2>&1)" || continue
    [[ "${out}" == *"Common options:"* ]] || continue
    [[ "${out}" == *"-n, --dry-run"* && "${out}" == *"-y, --yes"* && "${out}" == *"-t, --timestamps"* ]] || {
      echo "${s##*/}: -h lacks a shared flag"
      false
    }
    [[ "${out}" == *"never answers a break-glass"* ]]
  done
}
