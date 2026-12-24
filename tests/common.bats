#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# scripts/lib/common.sh: the one library every script sources, and the convention it sets (docs/operations/scripts.md).

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  LIB="${ROOT}/scripts/lib/common.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES
  T="${BATS_TEST_TMPDIR}/t.sh"
  : > "${BATS_TEST_TMPDIR}/calls"
}

# mk BODY: a scratch script that sources the library, then runs BODY.
mk() {
  printf '#!/bin/bash\nsource "%s"\n%s\n' "${LIB}" "$1" > "${T}"
  chmod +x "${T}"
}

# on_tty CMD...: run CMD with a terminal on stdin and stderr (script(1)); the answers come from this test's stdin.
on_tty() { script -qec "$(printf '%q ' "$@")" /dev/null; }

@test "run prints the command after a triangle, then runs it" {
  mk 'run echo hi there'
  run "${T}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"▶ echo hi there"* ]]
  [[ "${output}" == *$'\n'"hi there"* ]]
}

@test "DRY_RUN=1 prints the command and does not run it" {
  mk 'run touch "$1"'
  DRY_RUN=1 run "${T}" "${BATS_TEST_TMPDIR}/made"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"▶ touch "* ]]
  [ ! -e "${BATS_TEST_TMPDIR}/made" ]
}

@test "run quotes its arguments so the printed line can be pasted" {
  mk 'run echo "a b" ";"'
  run "${T}"
  [[ "${output}" == *"▶ echo a\\ b \;"* ]]
}

@test "a failing command under run fails the script and the error trap names it" {
  mk 'run false'
  run "${T}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"▶ false"* ]]
}

@test "NO_COLOR=1 prints no escape codes, even on a terminal" {
  mk 'banner Title; info hello; ok fine; warn careful; err bad'
  NO_COLOR=1 TERM=xterm run on_tty "${T}"
  [[ "${output}" == *Title* ]]
  [[ "${output}" != *$'\033'* ]]
}

@test "TERM=dumb prints no escape codes, even on a terminal" {
  mk 'banner Title; info hello'
  TERM=dumb run on_tty "${T}"
  [[ "${output}" != *$'\033'* ]]
}

@test "a terminal gets colour" {
  mk 'banner Title; ok fine'
  TERM=xterm run on_tty "${T}"
  [[ "${output}" == *$'\033['* ]]
}

@test "a non-terminal gets no escape codes" {
  mk 'banner Title; step one; info hello; ok fine; warn careful; err bad; run true'
  run "${T}"
  [[ "${output}" == *Title* ]]
  [[ "${output}" != *$'\033'* ]]
}

@test "the pinned tools come first on PATH when the PATH lacks .tools/bin" {
  mk 'echo "${PATH%%:*}"'
  run env PATH="/usr/bin:/bin" "${T}"
  [ "${output}" = "${ROOT}/.tools/bin" ]
}

@test "PATH is left alone when it already holds .tools/bin" {
  mk 'echo "${PATH%%:*}"'
  run env PATH="/first:${ROOT}/.tools/bin:/usr/bin" "${T}"
  [ "${output}" = "/first" ]
}

@test "info, ok, warn and err go to stderr with the script's name" {
  mk 'info a; ok b; warn c; err d'
  run --separate-stderr "${T}"
  [ -z "${output}" ]
  [[ "${stderr}" == *"t.sh"*a* && "${stderr}" == *b* && "${stderr}" == *c* && "${stderr}" == *d* ]]
}

@test "die exits 1 by default and with the code it is given" {
  mk 'die oops'
  run "${T}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"t.sh: oops"* ]]
  mk 'die misuse 2'
  run "${T}"
  [ "${status}" -eq 2 ]
}

@test "with GITHUB_ACTIONS=true, die prints an ::error:: line" {
  mk 'die broke'
  GITHUB_ACTIONS=true run "${T}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::"*broke* ]]
}

@test "with GITHUB_ACTIONS=true, fail prints the ::error:: line only, not the ✗ line as well" {
  mk 'fail oops; summary'
  GITHUB_ACTIONS=true run "${T}"
  [ "${status}" -eq 1 ]
  [ "$(grep -c oops <<<"${output}")" -eq 1 ]
  [[ "${output}" == *"::error::oops"* ]]
  [[ "${output}" != *"✗ oops"* ]]
  run "${T}"
  [[ "${output}" == *"✗ oops"* ]]
  [[ "${output}" != *"::error::"* ]]
}

@test "with GITHUB_ACTIONS=true, a banner opens a group and the summary closes it" {
  mk 'banner Title; pass one; summary'
  GITHUB_ACTIONS=true run "${T}"
  [[ "${output}" == *"::group::"*Title* ]]
  [[ "${output}" == *"::endgroup::"* ]]
}

@test "confirm refuses with no terminal and no ORRERY_YES, naming the variable" {
  mk 'confirm "Delete it?"; echo went-on'
  run "${T}" < /dev/null
  [ "${status}" -ne 0 ]
  [[ "${output}" == *ORRERY_YES* ]]
  [[ "${output}" != *went-on* ]]
}

@test "ORRERY_YES=1 answers confirm" {
  mk 'confirm "Delete it?"; echo went-on'
  ORRERY_YES=1 run "${T}" < /dev/null
  [ "${status}" -eq 0 ]
  [[ "${output}" == *went-on* ]]
}

@test "confirm on a terminal accepts yes" {
  mk 'confirm "Delete it?"; echo went-on'
  run on_tty "${T}" <<< "yes"
  [[ "${output}" == *went-on* ]]
}

@test "confirm on a terminal refuses any answer other than yes" {
  mk 'confirm "Delete it?"; echo went-on'
  run on_tty "${T}" <<< "y"
  [[ "${output}" != *went-on* ]]
  run on_tty "${T}" <<< "no"
  [[ "${output}" != *went-on* ]]
}

@test "the error trap names the file, the line and the failed command" {
  mk 'true
false'
  run "${T}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"t.sh:4"* ]]
  [[ "${output}" == *false* ]]
}

@test "need_cmd exits 127 and says make tools" {
  mk 'need_cmd true no-such-tool-here'
  run -127 "${T}"
  [ "${status}" -eq 127 ]
  [[ "${output}" == *"no-such-tool-here"* ]]
  [[ "${output}" == *"make tools"* ]]
}

@test "need_cmd passes when every tool is there" {
  mk 'need_cmd true sh; echo fine'
  run "${T}"
  [ "${status}" -eq 0 ]
}

@test "need_file refuses a missing file, a wrong mode, and accepts the right one" {
  f="${BATS_TEST_TMPDIR}/secret"
  mk 'need_file "$1" "${2:-}"'
  run "${T}" "${f}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"${f}"* ]]
  printf x > "${f}"
  chmod 644 "${f}"
  run "${T}" "${f}"
  [ "${status}" -eq 0 ]
  run "${T}" "${f}" 600
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"mode 600"* ]]
  chmod 600 "${f}"
  run "${T}" "${f}" 600
  [ "${status}" -eq 0 ]
}

@test "cleanup_add paths are gone after the script exits, whatever the exit" {
  mk 'mkdir -p "$1/d"; touch "$1/f"; cleanup_add "$1/d"; cleanup_add "$1/f"; exit 3'
  run "${T}" "${BATS_TEST_TMPDIR}"
  [ "${status}" -eq 3 ]
  [ ! -e "${BATS_TEST_TMPDIR}/d" ]
  [ ! -e "${BATS_TEST_TMPDIR}/f" ]
}

@test "summary: every check passed gives a count and exit 0" {
  mk 'pass a; pass b; pass c; summary'
  run "${T}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ a"* && "${output}" == *"✓ b"* && "${output}" == *"✓ c"* ]]
  [[ "${output}" == *"✓ 3 checks passed"* ]]
}

@test "summary: a failed check gives ✗ lines, the count and exit 1" {
  mk 'pass a; fail "b is wrong"; pass c; summary'
  run "${T}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ b is wrong"* ]]
  [[ "${output}" == *"✗ 1 of 3 checks failed"* ]]
}

@test "fail_usage prints the ✗ line and the result line, then exits 2" {
  mk 'pass a; fail_usage "wrong place"; echo went-on'
  run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "" ]
  [[ "${stderr}" =~ ^"✓ a"$'\n'"✗ wrong place"$'\n'"✗ refused (exit 2, "[0-9]+"s)" ]]
  [ "$(grep -c 'checks\? failed' <<<"${stderr}")" -eq 0 ]
  [[ "${stderr}" != *"failed (exit"* ]]
}

@test "fail_usage under Actions: the ::error:: line, then the result line inside the group" {
  mk 'banner Title; fail_usage "wrong place"'
  GITHUB_ACTIONS=true run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"::group::"*Title*"::error::wrong place"*"✗ refused (exit 2, "*"::endgroup::"* ]]
}

@test "-q keeps the failures and the result line only" {
  mk 'quiet=1; pass a; fail "b is wrong"; summary'
  run "${T}"
  [ "${status}" -eq 1 ]
  [[ "${output}" != *"✓ a"* ]]
  [[ "${output}" == *"✗ b is wrong"* ]]
  [[ "${output}" == *"1 of 2 checks failed"* ]]
}

@test "a script that dies still ends with a result line" {
  mk 'die oops'
  run "${T}"
  [[ "${output}" == *"✗"*failed* ]]
}

ALL_SCRIPTS() { find "${ROOT}/scripts" -name '*.sh' | sort; }

@test "every script answers -h with its usage and exit 0" {
  while read -r s; do
    # skipped by path, not by mode (a script that lost its execute bit must fail here, and tests/script-headers.bats checks the bit): the skeleton
    # (a template; tests/skeleton.bats runs it with bash -h) and the libraries other than common.sh (sourced, never run; common.sh is executable on
    # purpose and still answers here and in the test below)
    case ${s} in */scripts/scripts-skeleton.sh | */scripts/lib/ovh-env.sh | */scripts/lib/post.sh | */scripts/lib/redaction.sh | */scripts/lib/rolling.sh) continue ;; esac
    run --separate-stderr "${s}" -h
    [ "${status}" -eq 0 ] || { echo "${s} -h: status ${status}"; return 1; }
    [[ "${output}" == *"Usage:"* ]] || { echo "${s} -h: no Usage"; return 1; }
    [[ "${output}" == *"Exit codes"* ]] || { echo "${s} -h: no exit codes"; return 1; }
    run --separate-stderr "${s}" --help
    [ "${status}" -eq 0 ] || { echo "${s} --help: status ${status}"; return 1; }
  done < <(ALL_SCRIPTS)
}

@test "every script answers an unknown option with the usage on stderr and exit 2" {
  while read -r s; do
    # skipped by path, not by mode (a script that lost its execute bit must fail here, and tests/script-headers.bats checks the bit): the skeleton
    # (a template; tests/skeleton.bats runs it with bash -h) and the libraries other than common.sh (sourced, never run; common.sh is executable on
    # purpose and still answers here and in the test below)
    case ${s} in */scripts/scripts-skeleton.sh | */scripts/lib/ovh-env.sh | */scripts/lib/post.sh | */scripts/lib/redaction.sh | */scripts/lib/rolling.sh) continue ;; esac
    run --separate-stderr "${s}" --no-such-option
    [ "${status}" -eq 2 ] || { echo "${s} --no-such-option: status ${status}"; return 1; }
    [[ "${stderr}" == *"Usage:"* ]] || { echo "${s}: no usage on stderr"; return 1; }
  done < <(ALL_SCRIPTS)
}

@test "every lab script refuses with exit 2 under CI=true, and under GITHUB_ACTIONS=true" {
  while read -r s args; do
    # shellcheck disable=SC2086 # the words are separate arguments
    CI=true run "${ROOT}/scripts/${s}" ${args}
    [ "${status}" -eq 2 ] || { echo "CI=true ${s}: status ${status}: ${output}"; return 1; }
    [[ "${output}" == *CI* ]] || { echo "${s}: the refusal does not say CI"; return 1; }
    # shellcheck disable=SC2086
    GITHUB_ACTIONS=true run "${ROOT}/scripts/${s}" ${args}
    [ "${status}" -eq 2 ] || { echo "GITHUB_ACTIONS=true ${s}: status ${status}"; return 1; }
  done <<'EOS'
machines.sh up
machines.sh down
cluster.sh up
cluster.sh down
down.sh
stop.sh
start.sh
status.sh
gitops.sh status
gitops.sh up
gitops.sh down
EOS
}

@test "check scripts never call need_lab" {
  run ! grep -rn 'need_lab' "${ROOT}/scripts/check"
}

@test "every script sources lib/common.sh and defines no die, refuse, bad or say of its own" {
  while read -r s; do
    # openbao-apply.sh and openbao-snapshot.sh run in Pods on images with a POSIX sh and no library
    case ${s} in */lib/common.sh | */openbao-apply.sh | */openbao-snapshot.sh) continue ;; esac
    grep -q 'lib/common.sh' "${s}" || { echo "${s} does not source lib/common.sh"; return 1; }
    ! grep -nE '^(die|refuse|bad|say)\(\)' "${s}" || { echo "${s} defines its own"; return 1; }
  done < <(ALL_SCRIPTS)
  [ ! -e "${ROOT}/scripts/lib.sh" ]
}

@test "the library is executable as a script: -h says it is a library" {
  run "${LIB}" -h
  [ "${status}" -eq 0 ]
  [[ "${output}" == *Usage:* ]]
}

@test "is_on: 1, true, yes and on are on; 0, false, no, off, empty and unset are off" {
  mk 'if is_on SW; then echo on; else echo off; fi'
  for v in 1 true yes on; do
    SW="${v}" run "${T}"
    [ "${status}" -eq 0 ]
    [ "${output}" = on ]
  done
  for v in 0 false no off ''; do
    SW="${v}" run "${T}"
    [ "${status}" -eq 0 ]
    [ "${output}" = off ]
  done
  unset SW
  run "${T}"
  [ "${output}" = off ]
}

@test "is_on NAME DEFAULT: unset is the default, set (even empty) is the value" {
  mk 'if is_on SW 1; then echo on; else echo off; fi'
  unset SW
  run "${T}"
  [ "${output}" = on ]
  SW=0 run "${T}"
  [ "${output}" = off ]
  SW='' run "${T}"
  [ "${output}" = off ]
}

@test "is_on: any other value is one ✗ line naming the variable and the value, exit 2" {
  mk 'is_on SW; echo ran'
  SW=maybe run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${output}" != *ran* ]]
  [[ "${stderr}" == *"✗ SW=maybe: use 1 or 0"* ]]
  [ "$(grep -c '✗' <<<"${stderr}")" -eq 1 ]
}

@test "DRY_RUN=0 means off: run executes the command; DRY_RUN=true means on" {
  mk 'run touch "$1"'
  DRY_RUN=0 run "${T}" "${BATS_TEST_TMPDIR}/made"
  [ "${status}" -eq 0 ]
  [ -e "${BATS_TEST_TMPDIR}/made" ]
  rm "${BATS_TEST_TMPDIR}/made"
  DRY_RUN=true run "${T}" "${BATS_TEST_TMPDIR}/made"
  [ "${status}" -eq 0 ]
  [ ! -e "${BATS_TEST_TMPDIR}/made" ]
}

@test "ORRERY_YES=true confirms and ORRERY_YES=0 does not; a wrong DRY_RUN value stops with exit 2" {
  mk 'confirm "Go?"; echo confirmed'
  ORRERY_YES=true run "${T}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *confirmed* ]]
  ORRERY_YES=0 run "${T}" </dev/null
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"Refusing without a terminal"* ]]
  mk 'run true; echo ran'
  DRY_RUN=2 run "${T}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"✗ DRY_RUN=2: use 1 or 0"* ]]
}

# --- break-glass, policy refusal and the private directory (hardening task 5) ----------------------------------------------

@test "confirm_break_glass: ORRERY_YES=1 alone exits 2 naming ORRERY_BREAK_GLASS and the operation; a wrong name exits 2" {
  mk 'confirm_break_glass etcd-recover; echo went-on'
  ORRERY_YES=1 run "${T}" < /dev/null
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"ORRERY_BREAK_GLASS=etcd-recover"* ]]
  [[ "${output}" != *went-on* ]]
  ORRERY_YES=1 ORRERY_BREAK_GLASS=wrong run "${T}" < /dev/null
  [ "${status}" -eq 2 ]
  [[ "${output}" != *went-on* ]]
  ORRERY_BREAK_GLASS=certs-rotate run "${T}" < /dev/null
  [ "${status}" -eq 2 ]
}

@test "confirm_break_glass: the exact name passes; on a terminal the operation's name is typed (yes does not do)" {
  mk 'confirm_break_glass etcd-recover; echo went-on'
  ORRERY_BREAK_GLASS=etcd-recover run "${T}" < /dev/null
  [ "${status}" -eq 0 ]
  [[ "${output}" == *went-on* ]]
  run on_tty "${T}" <<< "etcd-recover"
  [[ "${output}" == *went-on* ]]
  run on_tty "${T}" <<< "yes"
  [[ "${output}" != *went-on* ]]
}

@test "confirm: a wrong answer is refused without repeating it, so a secret pasted at the prompt is not printed" {
  mk 'confirm "Delete the thing?"; echo went-on'
  run on_tty "${T}" <<< "SENTINEL-answer-7f3"
  [ "${status}" -eq 1 ]
  [[ "${output}" != *went-on* ]]
  refusal="$(grep 'not confirmed' <<<"${output}")"
  [[ "${refusal}" == *"not confirmed (the answer was not yes); nothing was changed"* ]]
  [[ "${refusal}" != *SENTINEL-answer-7f3* ]]
}

@test "confirm_break_glass: a wrong answer is refused without repeating it" {
  mk 'confirm_break_glass etcd-recover; echo went-on'
  run on_tty "${T}" <<< "SENTINEL-answer-7f3"
  [ "${status}" -eq 1 ]
  [[ "${output}" != *went-on* ]]
  refusal="$(grep 'not confirmed' <<<"${output}")"
  [[ "${refusal}" == *"not confirmed (the answer was not etcd-recover); nothing was changed"* ]]
  [[ "${refusal}" != *SENTINEL-answer-7f3* ]]
}

@test "refuse_policy: ✗ the message, the result line, exit 3" {
  mk 'refuse_policy "the plan is outside the policy"; echo went-on'
  run "${T}"
  [ "${status}" -eq 3 ]
  [[ "${output}" == *"✗ the plan is outside the policy"* ]]
  [[ "${output}" == *"1 of 1 check failed"* ]]
  [[ "${output}" != *went-on* ]]
}

@test "orrery_tmpdir: a private directory under XDG_RUNTIME_DIR (else the state directory), removed at exit" {
  mk 'orrery_tmpdir d; printf "%s\n" "${d}" >"'"${BATS_TEST_TMPDIR}"'/dir"; [ "$(stat -c %a "${d}")" = 700 ]; : >"${d}/f"'
  export HOME="${BATS_TEST_TMPDIR}/home" XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run"
  mkdir -p "${XDG_RUNTIME_DIR}"
  run "${T}"
  [ "${status}" -eq 0 ]
  [[ "$(<"${BATS_TEST_TMPDIR}/dir")" == "${XDG_RUNTIME_DIR}"/orrery-* ]]
  [ ! -e "$(<"${BATS_TEST_TMPDIR}/dir")" ]
  unset XDG_RUNTIME_DIR
  run "${T}"
  [ "${status}" -eq 0 ]
  [[ "$(<"${BATS_TEST_TMPDIR}/dir")" == "${HOME}/.local/state/orrery/local/orrery-"* ]]
  [ ! -e "$(<"${BATS_TEST_TMPDIR}/dir")" ]
}

# --- usability: short usage errors, ~ paths, a stopped lab -------------------------------------------------------------------

# test_home: a HOME of this test, never the real one.
test_home() {
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}"
}

@test "a usage error prints the message, the Usage: lines and a pointer to -h, never the whole help" {
  local s n=0 first last
  test_home
  while read -r s; do
    case ${s} in */scripts/scripts-skeleton.sh | */scripts/lib/ovh-env.sh | */scripts/lib/post.sh | */scripts/lib/redaction.sh | */scripts/lib/rolling.sh) continue ;; esac
    run --separate-stderr "${s}" --no-such-option
    [ "${status}" -eq 2 ] || { echo "${s}: status ${status}"; return 1; }
    first="$(sed -n 1p <<<"${stderr}")"
    last="$(tail -n1 <<<"${stderr}")"
    [[ "${first}" == *"--no-such-option"* ]] || { echo "${s}: first line: ${first}"; return 1; }
    [[ "${stderr}" == *$'\n'"Usage: "* ]] || { echo "${s}: no Usage: block"; return 1; }
    [[ "${last}" == "Run ${s} -h for the full help." ]] || { echo "${s}: last line: ${last}"; return 1; }
    [[ "${stderr}" != *"Common options:"* && "${stderr}" != *"Exit codes:"* && "${stderr}" != *"Examples:"* ]] || { echo "${s}: the whole help"; return 1; }
    n=$((n + 1))
  done < <(ALL_SCRIPTS)
  [ "${n}" -ge 30 ]
}

@test "expand_home turns a leading ~ into HOME" {
  mk 'HOME=/h/me; expand_home "~/a/b"; expand_home "~"'
  run "${T}"
  [ "${output}" == $'/h/me/a/b\n/h/me' ]
}

@test "expand_home leaves other paths alone" {
  mk 'HOME=/h/me; for p in /abs/p rel/p "~user/x" "/a/~/b" "a~b" "" "~x"; do expand_home "${p}"; done'
  run "${T}"
  [ "${output}" == $'/abs/p\nrel/p\n~user/x\n/a/~/b\na~b\n\n~x' ]
}

@test "need_file: a path that still starts with a literal ~ says the shell did not expand it" {
  test_home
  mk 'need_file "~/no/such"'
  run --separate-stderr "${T}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *'~/no/such is missing (the shell did not expand ~: use $HOME)'* ]]
  mk 'need_file /no/such'
  run --separate-stderr "${T}"
  [[ "${stderr}" == *"/no/such is missing"* && "${stderr}" != *"did not expand"* ]]
}

@test "a wrong-environment refusal names the command to run, with make and without" {
  test_home
  ORRERY_ENV=local run -2 --separate-stderr "${ROOT}/scripts/ovh-check.sh"
  [[ "${stderr}" == *"run it as: ORRERY_ENV=ovh scripts/ovh-check.sh"* ]]
  ORRERY_ENV=local ORRERY_MAKE_TARGET=ovh-check run -2 --separate-stderr "${ROOT}/scripts/ovh-check.sh"
  [[ "${stderr}" == *"run it as: ORRERY_ENV=ovh make ovh-check"* ]]
  ORRERY_ENV=ovh ORRERY_MAKE_TARGET=start run -2 --separate-stderr "${ROOT}/scripts/start.sh"
  [[ "${stderr}" == *"run it as: ORRERY_ENV=local make start"* ]]
  ORRERY_ENV=ovh run -2 --separate-stderr "${ROOT}/scripts/start.sh"
  [[ "${stderr}" == *"run it as: ORRERY_ENV=local scripts/start.sh"* ]]
}

@test "after a refusal the result line says refused, never N of M checks failed" {
  test_home
  ORRERY_ENV=local run -2 --separate-stderr "${ROOT}/scripts/ovh-check.sh"
  [[ "${stderr}" =~ "✗ refused (exit 2, "[0-9]+"s)" ]]
  [[ "${stderr}" != *"checks failed"* && "${stderr}" != *"check failed"* ]]
}
