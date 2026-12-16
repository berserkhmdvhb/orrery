#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# run_log_start (scripts/lib/common.sh): a private, masked, timestamped log of a mutating run. Every value here is a SENTINEL under the test's own HOME and TMPDIR.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  LIB="${ROOT}/scripts/lib/common.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES ORRERY_BANNER ORRERY_BANNER_SHOWN ORRERY_RUN_ID ORRERY_MAKE_TARGET ORRERY_LOG_ENABLED ORRERY_LOG_ACTIVE ORRERY_LOG_REGS ORRERY_TTY2 ORRERY_ENV XDG_RUNTIME_DIR
  export HOME="${BATS_TEST_TMPDIR}/home" TMPDIR="${BATS_TEST_TMPDIR}/tmp" ORRERY_BANNER=off
  mkdir -p "${HOME}" "${TMPDIR}"
  LOGS="${HOME}/.local/state/orrery/local/logs"
  T="${BATS_TEST_TMPDIR}/t.sh"
  C="${BATS_TEST_TMPDIR}/child.sh"
}

teardown() { [ -z "${SLEEPER:-}" ] || kill "${SLEEPER}" 2>/dev/null || true; }

# mk BODY: a scratch script that sources the library, parses its arguments, starts the log, then runs BODY.
mk() {
  printf '#!/usr/bin/env -S --default-signal=INT,TERM,HUP bash\nsource "%s"\nparse_args "$@"\n%s\n' "${LIB}" "$1" >"${T}"
  chmod +x "${T}"
}

# one_log: the run's only log file, in LOG.
one_log() {
  local f=("${LOGS}"/*.log)
  [ "${#f[@]}" -eq 1 ]
  LOG="${f[0]}"
}

# no_private_dir: nothing of the run is left under TMPDIR.
no_private_dir() { [ -z "$(ls -A "${TMPDIR}")" ]; }

@test "the log exists: mode 600 in a 700 directory, named <UTC time>-<run id>-<target>, every line with a UTC time" {
  mk 'run_log_start demo-up; echo out-line; echo err-line >&2'
  run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  [ "${output}" = out-line ]
  [[ "${stderr}" == *err-line* ]]
  one_log
  [ "$(stat -c %a "${LOGS}")" = 700 ]
  [ "$(stat -c %a "${LOG}")" = 600 ]
  [[ "${LOG##*/}" =~ ^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{6}-demo-up\.log$ ]]
  grep -qE '^[0-9]{2}:[0-9]{2}:[0-9]{2}Z out-line$' "${LOG}"
  grep -qE '^[0-9]{2}:[0-9]{2}:[0-9]{2}Z err-line$' "${LOG}"
  no_private_dir
}

@test "the terminal is unchanged except for the closing line: stdout stays data, stderr the rest, the log named with ~ not the expanded HOME" {
  mk 'run_log_start demo; echo data; echo msg >&2'
  run --separate-stderr "${T}"
  [ "${output}" = data ]
  [ "${#stderr_lines[@]}" -eq 2 ]
  [ "${stderr_lines[0]}" = msg ]
  [[ "${stderr_lines[1]}" =~ ^log:\ ~/\.local/state/orrery/local/logs/[0-9]{8}T[0-9]{6}Z-[0-9a-f]{6}-demo\.log$ ]]
  [[ "${stderr}" != *"${HOME}"* ]]
}

@test "the closing line is the last line of the log, after output of both streams, also at exit 1 and exit 130" {
  local body rc
  for rc in 0 1 130; do
    rm -rf "${HOME}/.local"
    if [ "${rc}" = 130 ]; then body='kill -INT $$'; else body="exit ${rc}"; fi
    mk "run_log_start demo; echo a; echo b >&2; ${body}"
    run --separate-stderr "${T}"
    [ "${status}" -eq "${rc}" ]
    one_log
    [[ "$(tail -n 1 "${LOG}")" =~ ^[0-9:]{8}Z\ log:\ ~/\.local/state/orrery/local/logs/ ]]
    [ "$(grep -c 'log: ' "${LOG}")" -eq 1 ]
    [ "$(wc -l <"${LOG}")" -ge 3 ]
    no_private_dir
  done
}

@test "a value registered before the log starts, after it starts and by a child script is masked in the log, the private dir and TMPDIR hold no SENTINEL after" {
  cat >"${C}" <<EOS
#!/bin/bash
source "${LIB}"
parse_args "\$@"
run_log_start child
redaction::add SENTINEL-child-3
echo "child SENTINEL-child-3"
EOS
  chmod +x "${C}"
  mk 'redaction::add SENTINEL-before-1
run_log_start demo
echo "one SENTINEL-before-1"
redaction::add SENTINEL-after-2
echo "two SENTINEL-after-2 SENTINEL-before-1" >&2
"'"${C}"'"
echo "again SENTINEL-child-3"
sleep 0.2
echo "four SENTINEL-after-2" >&2'
  run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  one_log
  [ "$(grep -c SENTINEL "${LOG}")" -eq 0 ]
  grep -q 'one \*\*\*$' "${LOG}"
  grep -q 'two \*\*\* \*\*\*$' "${LOG}"
  grep -q 'child \*\*\*$' "${LOG}"
  grep -q 'again \*\*\*$' "${LOG}"
  grep -q 'four \*\*\*$' "${LOG}"
  [ "$(find "${LOGS}" -name '*.log' | wc -l)" -eq 1 ] # the child opened no second log
  [ "$(grep -rc SENTINEL "${LOGS}" "${TMPDIR}" | grep -vc ':0$')" -eq 0 ]
  no_private_dir
}

@test "the API address set after the log starts is shown as <api> in the log (ovh)" {
  mk 'run_log_start demo
_redaction::api_set 198.51.100.77
echo "lb 198.51.100.77:6443"'
  ORRERY_ENV=ovh run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  local olog
  olog="$(ls "${HOME}"/.local/state/orrery/ovh/logs/*.log)"
  grep -q 'lb <api>:6443$' "${olog}"
  [ "$(grep -c 198.51.100.77 "${olog}")" -eq 0 ]
}

@test "values reach the logger through a file of mode 600 in a mode-700 directory, not through argv or the environment" {
  # The scans below read every process on the machine, and bats runs other test files at the same time, so the
  # probe value is unique to this run (a fixed word could be in another test's argv or environment). It goes into
  # the script's text only: putting it in an environment variable would be the leak the test looks for.
  local probe="LeakProbe${RANDOM}${RANDOM}x${BATS_TEST_NUMBER}"
  mk 'redaction::add @PROBE@
run_log_start demo
d=${ORRERY_LOG_REGS%/*}
echo "mode $(stat -c %a "${d}") $(stat -c %a "${ORRERY_LOG_REGS}")"
! ps -eww -o args= | grep -q '[L]@PROBE_TAIL@' || echo ARGV-LEAK
! tr "\0" "\n" </proc/$$/environ | grep -q @PROBE@ || echo ENV-LEAK
for p in /proc/[0-9]*; do ! tr "\0" "\n" <"${p}/environ" 2>/dev/null | grep -q @PROBE@ || echo ENV-LEAK; done'
  sed -i -e "s/@PROBE_TAIL@/${probe#L}/g" -e "s/@PROBE@/${probe}/g" "${T}"
  run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == "mode 700 600" ]]
}

@test "colour codes are not written to the log" {
  mk 'run_log_start demo; printf "\033[31mred\033[0m text\n" >&2'
  run --separate-stderr "${T}"
  one_log
  grep -q ' red text$' "${LOG}"
  [ "$(grep -c $'\033' "${LOG}")" -eq 0 ]
}

@test "the newest 30 logs are kept" {
  mkdir -p "${LOGS}"
  local i
  for i in $(seq 1 40); do : >"${LOGS}/20260101T0000$(printf '%02d' "${i}")Z-aaaaaa-old.log"; done
  mk 'run_log_start demo'
  run --separate-stderr "${T}"
  [ "$(find "${LOGS}" -name '*.log' | wc -l)" -eq 30 ]
  [ ! -e "${LOGS}/20260101T000001Z-aaaaaa-old.log" ]
  [ -e "${LOGS}/20260101T000040Z-aaaaaa-old.log" ]
  [ -n "$(find "${LOGS}" -name '*-demo.log')" ]
}

@test "31 runs leave 30 files" {
  mk 'run_log_start demo'
  local i
  for i in $(seq 1 31); do "${T}" 2>/dev/null; sleep 0.01; done
  [ "$(find "${LOGS}" -name '*.log' | wc -l)" -eq 30 ]
}

@test "ORRERY_LOG_ENABLED=0 writes no log and leaves the output as it was" {
  mk 'run_log_start demo; echo out; echo err >&2'
  ORRERY_LOG_ENABLED=0 run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  [ "${output}" = out ]
  [ "${stderr}" = err ]
  [ ! -e "${LOGS}" ]
}

@test "a state directory that cannot be written is a warning, not a failure" {
  mkdir -p "${HOME}/.local/state/orrery"
  : >"${HOME}/.local/state/orrery/local"
  mk 'run_log_start demo; echo out'
  run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  [ "${output}" = out ]
  [[ "${stderr}" == *"no run log"* ]]
  no_private_dir
}

@test "an unknown subcommand or --help opens no log" {
  mkdir -p "${HOME}/.local/state/orrery/local"
  run --separate-stderr "${ROOT}/scripts/machines.sh" bogus
  [ "${status}" -eq 2 ]
  run --separate-stderr "${ROOT}/scripts/machines.sh" --help
  [ "${status}" -eq 0 ]
  [ ! -e "${LOGS}" ]
}

@test "a script with its own EXIT trap (upgrade.sh) still ends its log and removes the private directory when it refuses" {
  ORRERY_YES=1 run --separate-stderr "${ROOT}/scripts/upgrade.sh" talos --to-version not-a-version
  [ "${status}" -eq 1 ]
  one_log
  [[ "$(tail -n 1 "${LOG}")" =~ Z\ log:\ ~/ ]]
  no_private_dir
}

@test "display_path: ~/ under HOME, repo-relative under the repo, else unchanged" {
  mk 'display_path "${HOME}/.config/x"; display_path "${REPO_ROOT}/scripts/up.sh"; display_path /etc/hosts; display_path "${HOME}x/y"'
  run "${T}"
  [ "${lines[0]}" = "$(printf '%s/.config/x' '~')" ]
  [ "${lines[1]}" = scripts/up.sh ]
  [ "${lines[2]}" = /etc/hosts ]
  [ "${lines[3]}" = "${HOME}x/y" ]
}

@test "a script that a log started in stays a terminal for its prompts: ORRERY_TTY2 is exported only when stderr was a terminal" {
  mk 'run_log_start demo; echo "tty2=${ORRERY_TTY2:-unset}"'
  run --separate-stderr "${T}"
  [ "${output}" = tty2=unset ]
}

@test "the mutating scripts call run_log_start and no data_script does" {
  cd "${ROOT}/scripts"
  local f callers
  callers="$(grep -lE '^[^#]*run_log_start' ./*.sh | sed 's#^\./##' | tr '\n' ' ')"
  [ "${callers}" = "certs.sh cluster.sh down.sh etcd.sh gitops.sh machines.sh nodes.sh upgrade.sh " ]
  while IFS= read -r f; do
    [ "$(grep -c run_log_start "${f}")" -eq 0 ]
  done < <(grep -l '^data_script' ./*.sh check/*.sh)
}

@test "a start sweeps the private directory of a killed run (its pid is dead), and only that" {
  local dead
  sleep 0.05 &
  dead=$!
  wait "${dead}"
  sleep 30 &
  SLEEPER=$!
  mkdir -p "${TMPDIR}/orrery-run.dead" "${TMPDIR}/orrery-run.live" "${TMPDIR}/orrery-run.nopid" "${TMPDIR}/elsewhere"
  printf '%s\n' "${dead}" >"${TMPDIR}/orrery-run.dead/pid"
  printf '%s\n' "${SLEEPER}" >"${TMPDIR}/orrery-run.live/pid"
  printf '%s\n' "${dead}" >"${TMPDIR}/elsewhere/pid"
  ln -s "${TMPDIR}/elsewhere" "${TMPDIR}/orrery-run.link"
  mk 'run_log_start demo'
  run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  [ ! -e "${TMPDIR}/orrery-run.dead" ]
  [ -d "${TMPDIR}/orrery-run.live" ]
  [ -d "${TMPDIR}/orrery-run.nopid" ]
  [ -L "${TMPDIR}/orrery-run.link" ]
  [ -f "${TMPDIR}/elsewhere/pid" ]
}

@test "the private directory is under XDG_RUNTIME_DIR when it is a mode-700 directory of ours, else under TMPDIR; it holds the owner's pid" {
  local x="${BATS_TEST_TMPDIR}/xdg"
  mkdir -p "${x}"
  chmod 700 "${x}"
  mk 'run_log_start demo; echo "${ORRERY_LOG_REGS}"; cat "${ORRERY_LOG_REGS%/*}/pid"'
  XDG_RUNTIME_DIR="${x}" run --separate-stderr "${T}"
  [[ "${lines[0]}" == "${x}/orrery-run."*"/regs" ]]
  [[ "${lines[1]}" =~ ^[0-9]+$ ]]
  [ -z "$(ls -A "${x}")" ]
  chmod 755 "${x}"
  XDG_RUNTIME_DIR="${x}" run --separate-stderr "${T}"
  [[ "${lines[0]}" == "${TMPDIR}/orrery-run."*"/regs" ]]
  run --separate-stderr "${T}"
  [[ "${lines[0]}" == "${TMPDIR}/orrery-run."*"/regs" ]]
  XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/missing" run --separate-stderr "${T}"
  [[ "${lines[0]}" == "${TMPDIR}/orrery-run."*"/regs" ]]
}

@test "the old ORRERY_LOG still works as ORRERY_LOG_ENABLED, with the ⚠ once" {
  mk 'run_log_start demo; echo out; echo err >&2'
  ORRERY_LOG=0 run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  [ ! -e "${LOGS}" ]
  [ "$(grep -cF '⚠ ORRERY_LOG is now ORRERY_LOG_ENABLED; ORRERY_LOG stops working on 2027-01-15' <<<"${stderr}")" -eq 1 ]
}
