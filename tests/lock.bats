#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# Task 4c: env_lock, the run lock of a mutating target. A test only signals a process it started itself; the holder that is killed has no
# child of its own unless the test wants one (a child keeps the lock, on purpose).

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  LIB="${ROOT}/scripts/lib/common.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES ORRERY_BANNER_SHOWN ORRERY_RUN_ID ORRERY_MAKE_TARGET ORRERY_LOG_ENABLED ORRERY_LOG_ACTIVE ORRERY_LOG_REGS ORRERY_TTY2 ORRERY_ENV ORRERY_LOCK_HELD
  export HOME="${BATS_TEST_TMPDIR}/home" TMPDIR="${BATS_TEST_TMPDIR}/tmp" XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run" ORRERY_BANNER=off
  mkdir -p "${HOME}/.local/state/orrery/local" "${TMPDIR}" "${XDG_RUNTIME_DIR}"
  chmod 700 "${XDG_RUNTIME_DIR}"
  STATE="${HOME}/.local/state/orrery/local"
  H="${BATS_TEST_TMPDIR}/holder.sh"
  S="${BATS_TEST_TMPDIR}/second.sh"
  M="${BATS_TEST_TMPDIR}/marker"
  F="${BATS_TEST_TMPDIR}/fifo"
  mkfifo "${F}"
}

teardown() {
  [ -z "${PID:-}" ] || kill "${PID}" 2>/dev/null || true
  [ ! -s "${BATS_TEST_TMPDIR}/orphan" ] || kill "$(<"${BATS_TEST_TMPDIR}/orphan")" 2>/dev/null || true
}

# mk FILE BODY: a scratch script that sources the library, parses its arguments, then runs BODY.
mk() {
  printf '#!/bin/bash\nsource "%s"\nparse_args "$@"\n%s\n' "${LIB}" "$2" >"$1"
  chmod +x "$1"
}

# hold [EXTRA]: a holder script (run id aaa111) takes the lock, runs EXTRA, writes the marker and waits on a FIFO (a builtin: no child).
# Started in the background; PID is its pid.
hold() {
  mk "${H}" 'env_lock holder-target
'"${1:-}"'
: >"'"${M}"'"
read -r -t 30 <>"'"${F}"'" || true'
  ORRERY_RUN_ID=aaa111 "${H}" >"${BATS_TEST_TMPDIR}/out" 2>"${BATS_TEST_TMPDIR}/err" &
  PID=$!
  local i
  for ((i = 0; i < 100; i++)); do
    [[ -e "${M}" ]] && return 0
    sleep 0.1
  done
  return 1
}

# second [RUN_ID]: the second run asks for the lock; RC and ERR hold the outcome.
second() {
  mk "${S}" 'env_lock second-target
echo second-got-it'
  RC=0
  ERR=$(ORRERY_RUN_ID="${1:-bbb222}" "${S}" 2>&1 >/dev/null) || RC=$?
}

@test "a run takes the lock: mode 600, holding its pid, target, run id and UTC start time" {
  mk "${S}" 'env_lock my-target
cat "$(orrery_state_dir)/.lock"
stat -c %a "$(orrery_state_dir)/.lock"'
  ORRERY_RUN_ID=cafe01 run --separate-stderr "${S}"
  [ "${status}" -eq 0 ]
  [[ "${lines[0]}" =~ ^pid=[0-9]+\ target=my-target\ run=cafe01\ started=[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9:]{8}Z$ ]]
  [ "${lines[1]}" = 600 ]
}

@test "a second run while the holder lives: one ✗ line naming the target, run id, start and pid, exit 2, no expanded home" {
  hold
  second
  [ "${RC}" -eq 2 ]
  [ "$(grep -c 'another orrery run holds' <<<"${ERR}")" -eq 1 ]
  [[ "$(grep 'another orrery run holds' <<<"${ERR}")" == *'✗'* ]]
  [[ "${ERR}" == *"another orrery run holds the local lock"* ]]
  [[ "${ERR}" == *"pid=${PID} target=holder-target run=aaa111 started="* ]]
  [[ "${ERR}" != *"${HOME}"* ]]
  [[ "${ERR}" == *"~/.local/state/orrery/local/.lock"* ]]
  [[ "${ERR}" != *second-got-it* ]]
  [[ "${ERR}" != *"a child of that run"* ]] # the holder's pid is alive
}

@test "a child script of the holder, in the same run, passes; a different run is refused although it inherits the holder's variable" {
  mk "${BATS_TEST_TMPDIR}/child.sh" 'env_lock child-target
echo child-ok >"'"${BATS_TEST_TMPDIR}"'/child"'
  hold '"'"${BATS_TEST_TMPDIR}"'/child.sh"'
  [ "$(<"${BATS_TEST_TMPDIR}/child")" = child-ok ]
  # a different run that inherited ORRERY_LOCK_HELD from somewhere else
  mk "${S}" 'env_lock second-target'
  RC=0
  ERR=$(ORRERY_RUN_ID=bbb222 ORRERY_LOCK_HELD=aaa111 "${S}" 2>&1) || RC=$?
  [ "${RC}" -eq 2 ]
  [[ "${ERR}" == *"another orrery run holds"* ]]
}

@test "the lock goes with the process, SIGKILL included: the next run is not refused" {
  hold
  kill -KILL "${PID}"
  wait "${PID}" || true
  PID=''
  second
  [ "${RC}" -eq 0 ]
  mk "${S}" 'env_lock second-target
cat "$(orrery_state_dir)/.lock"'
  ORRERY_RUN_ID=bbb222 run --separate-stderr "${S}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"target=second-target run=bbb222"* ]]
}

@test "an orphaned child of a killed holder keeps the lock, and the message says so; it frees when the child ends" {
  hold 'sleep 30 &
echo $! >"'"${BATS_TEST_TMPDIR}"'/orphan"'
  kill -KILL "${PID}"
  wait "${PID}" || true
  gone="${PID}"
  PID=''
  second
  [ "${RC}" -eq 2 ]
  [[ "${ERR}" == *"pid=${gone} "* ]]
  [[ "${ERR}" == *"if that pid is gone, a child of that run is still running: ps -eo pid,etime,args | grep -E 'tofu|talosctl|kubectl'"* ]]
  o=$(<"${BATS_TEST_TMPDIR}/orphan")
  kill "${o}"
  for ((i = 0; i < 50; i++)); do kill -0 "${o}" 2>/dev/null || break; sleep 0.1; done
  second
  [ "${RC}" -eq 0 ]
}

@test "an empty lock file: the holder has not written yet" {
  : >"${STATE}/.lock"
  chmod 600 "${STATE}/.lock"
  mk "${H}" 'exec 9>>"$(orrery_state_dir)/.lock"; flock -n 9
: >"'"${M}"'"
read -r -t 30 <>"'"${F}"'" || true'
  "${H}" >/dev/null 2>&1 &
  PID=$!
  for ((i = 0; i < 100; i++)); do [[ -e "${M}" ]] && break; sleep 0.1; done
  second
  [ "${RC}" -eq 2 ]
  [[ "${ERR}" == *"details not written yet"* ]]
}

@test "a refused run still shows its banner and leaves a log naming the holder" {
  hold
  mk "${S}" 'run_log_start second-target
run_banner "second"
env_lock second-target'
  RC=0
  ERR=$(ORRERY_BANNER=box ORRERY_RUN_ID=bbb222 "${S}" 2>&1 >/dev/null) || RC=$?
  [ "${RC}" -eq 2 ]
  [[ "${ERR}" == *"run bbb222"* ]]
  [[ "${ERR}" == *"another orrery run holds"* ]]
  grep -q "pid=${PID} target=holder-target" "${STATE}"/logs/*bbb222-second-target.log
}

@test "a missing flock exits 127 with the install hint" {
  mk "${S}" 'command() { if [[ "${2:-}" == flock ]]; then return 1; fi; builtin command "$@"; }
env_lock t'
  run -127 --separate-stderr "${S}"
  [[ "${stderr}" == *"flock not found; install util-linux (it ships flock)"* ]]
}

@test "DRY_RUN=1 takes no lock" {
  hold
  mk "${S}" 'env_lock second-target
echo second-got-it'
  DRY_RUN=1 ORRERY_RUN_ID=bbb222 run --separate-stderr "${S}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *second-got-it* ]]
}

@test "the mutating targets call env_lock after run_banner, and no read-only script does" {
  for f in machines cluster down gitops certs etcd upgrade nodes state; do
    grep -q 'env_lock' "${ROOT}/scripts/${f}.sh"
  done
  n=$(grep -c 'env_lock' "${ROOT}/scripts/machines.sh")
  [ "${n}" -eq 2 ]
  n=$(grep -c 'env_lock' "${ROOT}/scripts/gitops.sh")
  [ "${n}" -eq 2 ]
  # scripts-skeleton.sh (the template, scripts.md "Writing a script") calls env_lock to show the mutating shape; openbao-trial.sh makes kind
  # clusters under fixed names, so two runs must not overlap
  run grep -l 'env_lock' "${ROOT}"/scripts/*.sh "${ROOT}"/scripts/check/*.sh
  [ "$(printf '%s\n' "${output}" | sed 's|.*/||' | sort | tr '\n' ' ')" = "certs.sh cluster.sh down.sh etcd.sh gitops.sh machines.sh nodes.sh openbao-ca.sh openbao-rehearsal.sh openbao-trial.sh scripts-skeleton.sh state.sh upgrade.sh " ]
  # each call comes after its run_banner
  for f in machines cluster down gitops certs etcd upgrade nodes state; do
    awk '/run_banner/ { b = 1 } /^[[:space:]]*(\[\[.*\|\| )?env_lock/ && !b { bad = 1 } END { exit bad }' "${ROOT}/scripts/${f}.sh"
  done
}
