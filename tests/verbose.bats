# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# S95: verbose mode. -v, ORRERY_VERBOSE=1 and make V=1 print each read command as a masked ▷ line (run_read); the writes already print ▶ (run).

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  LIB="${ROOT}/scripts/lib/common.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES ORRERY_VERBOSE ORRERY_RUN_ID ORRERY_MAKE_TARGET ORRERY_LOG_ENABLED ORRERY_LOG_ACTIVE ORRERY_TTY2 XDG_RUNTIME_DIR
  export HOME="${BATS_TEST_TMPDIR}/home" TMPDIR="${BATS_TEST_TMPDIR}/tmp" ORRERY_BANNER=off LC_ALL=C.UTF-8
  mkdir -p "${HOME}" "${TMPDIR}"
  T="${BATS_TEST_TMPDIR}/t.sh"
}

# mk BODY: a scratch script that sources the library, parses its arguments, then runs BODY.
mk() {
  printf '#!/bin/bash\nsource "%s"\nusage() { printf "Usage: t.sh [-v]\\n\\n"; help_common; }\nparse_args "$@"\n%s\n' "${LIB}" "$1" >"${T}"
  chmod +x "${T}"
}

@test "with -v every read prints a masked ▷ line on stderr before it runs" {
  mkdir -p "${HOME}/.local/state/orrery/ovh"
  printf '{"api_address":"203.0.113.9"}\n' >"${HOME}/.local/state/orrery/ovh/endpoints.json"
  mk 'run_read printf "%s\n" "https://203.0.113.9:6443"'
  ORRERY_ENV=ovh run --separate-stderr "${T}"
  quiet_out="${output}"
  [ "${quiet_out}" = "https://203.0.113.9:6443" ]
  ORRERY_ENV=ovh run --separate-stderr "${T}" -v
  [ "${status}" -eq 0 ]
  [ "${output}" = "${quiet_out}" ]
  [ "${stderr}" = "▷ printf %s\\\\n https://<api>:6443" ]
  ORRERY_ENV=ovh ORRERY_VERBOSE=1 run --separate-stderr "${T}"
  [[ "${stderr}" == "▷ printf"* ]]
  ORRERY_ENV=ovh run --separate-stderr "${T}" --verbose
  [[ "${stderr}" == "▷ printf"* ]]
}

@test "without -v no ▷ line is printed" {
  mk 'run_read printf "%s\n" hi'
  run --separate-stderr "${T}"
  [ "${output}" = hi ]
  [ -z "${stderr}" ]
  ORRERY_VERBOSE=0 run --separate-stderr "${T}"
  [ -z "${stderr}" ]
}

@test "-q and -v together are a usage error, exit 2" {
  mk 'echo ran'
  run --separate-stderr "${T}" -q -v
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"-q and -v cannot be used together"* ]]
  [[ "${stderr}" == *"Usage: t.sh"* ]]
  [[ "${stderr}" != *"Common options:"* ]]
  [[ "${output}" != *ran* ]]
  run --separate-stderr "${T}" --quiet --verbose
  [ "${status}" -eq 2 ]
}

@test "make <target> V=1 runs the script with ORRERY_VERBOSE=1" {
  run make -C "${ROOT}" -pn help V=1
  grep -q '^ORRERY_VERBOSE := 1$' <<<"${output}"
  run make -C "${ROOT}" -pn help V=0
  run ! grep -q '^ORRERY_VERBOSE :=' <<<"${output}"
  run --separate-stderr make -C "${ROOT}" -n help V=maybe
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"V=maybe: use 1 or 0"* ]]
}

@test "image fetch shows the factory request with -v, and -n prints the download without running it" {
  export ORRERY_IMAGE_DIR="${BATS_TEST_TMPDIR}/image" ORRERY_CACHE_DIR="${BATS_TEST_TMPDIR}/cache"
  mkdir -p "${ORRERY_IMAGE_DIR}"
  cp "${ROOT}/image/schematic.yaml" "${ORRERY_IMAGE_DIR}/"
  printf 'v1.14.7\n' >"${ORRERY_IMAGE_DIR}/talos-version"
  : >"${BATS_TEST_TMPDIR}/calls"
  : >"${BATS_TEST_TMPDIR}/downloads"
  run --separate-stderr "${ROOT}/scripts/image.sh" -v -n
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"▷ curl --fail --silent --show-error --proto =https --proto-redir =https --connect-timeout 10 --max-time 60 -X POST "* ]]
  [[ "${stderr}" == *"▶ curl "*"--location -o "*"metal-amd64.qcow2"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/downloads" ]
  [ ! -e "${ORRERY_IMAGE_DIR}/image.sha256" ]
  [ ! -e "${ORRERY_CACHE_DIR}" ] # -n creates nothing
  [[ "${stderr}" == *"▶ mkdir -p "* && "${stderr}" == *"▶ chmod 700 "* ]]
  [ -z "${output}" ]
  # without -v the POST is silent
  run --separate-stderr "${ROOT}/scripts/image.sh" -n
  [[ "${stderr}" != *"▷"* ]]
  [[ "${stderr}" == *"▶ curl "* ]]
}

@test "the read wrapper runs under DRY_RUN and keeps the command's exit status" {
  mk 'run_read bash -c "echo ran; exit 7"'
  DRY_RUN=1 run --separate-stderr "${T}"
  [ "${output}" = ran ]
  [ "${status}" -eq 7 ]
}

@test "a ▷ line survives the command's own 2>/dev/null" {
  mk 'run_read bash -c "echo out; echo err >&2" 2>/dev/null; echo "rc=$?"'
  run --separate-stderr "${T}" -v
  [ "${output}" = $'out\nrc=0' ]
  [ "${#stderr_lines[@]}" -eq 1 ] # the ▷ line only: the command's own stderr went to /dev/null
  [[ "${stderr}" == "▷ bash -c "* ]]
}

@test "a captured 2>&1 never holds the ▷ line: the capture is the same with and without -v" {
  mk 'x=$(run_read bash -c "echo out; echo err >&2" 2>&1); printf "[%s]\n" "${x}"'
  run --separate-stderr "${T}"
  plain="${output}"
  [ "${plain}" = $'[out\nerr]' ]
  run --separate-stderr "${T}" -v
  [ "${output}" = "${plain}" ]
  [[ "${stderr}" == "▷ bash -c "* ]]
}

@test "with -t the ▷ line is timestamped like the rest" {
  mk 'start_output; run_read true; echo done'
  run --separate-stderr "${T}" -v -t
  [ "${status}" -eq 0 ]
  [[ "${stderr}" =~ ^[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z\ ▷\ true$ ]]
}

@test "with a run log the ▷ line is in the log" {
  mk 'run_log_start demo; run_read true; echo done'
  ORRERY_LOG_ENABLED=1 run --separate-stderr "${T}" -v
  [[ "${stderr}" == *"▷ true"* ]]
  grep -qF "▷ true" "${HOME}"/.local/state/orrery/local/logs/*-demo.log
}

@test "-q wins over ORRERY_VERBOSE=1 from the environment: no ▷ line, exit 0" {
  mk 'run_read printf "%s\n" hi; echo "v=${ORRERY_VERBOSE:-unset}"'
  ORRERY_VERBOSE=1 run --separate-stderr "${T}" -q
  [ "${status}" -eq 0 ]
  [ "${output}" = $'hi\nv=unset' ]
  [ -z "${stderr}" ]
}

@test "retry runs a read through run_read: each attempt prints its own ▷ line with -v, none without" {
  mk 'retry --attempts 2 --delay 1 --timeout 5 -- run_read bash -c "echo try; exit 3" || echo "rc=$?"'
  run --separate-stderr "${T}" -v
  [ "$(grep -c '^▷ bash -c ' <<<"${stderr}")" -eq 2 ]
  [ "$(grep -c '^try$' <<<"${output}")" -eq 2 ]
  [[ "${output}" == *"rc=3" ]]
  run --separate-stderr "${T}"
  [[ "${stderr}" != *"▷"* ]]
}

@test "retry refuses a write: retry … -- run CMD exits 2 with its message, and CMD never runs" {
  mk 'retry --timeout 5 -- run touch "'"${BATS_TEST_TMPDIR}"'/made"'
  run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"a write is never retried"* ]]
  [ ! -e "${BATS_TEST_TMPDIR}/made" ]
}

@test "V=1 in the environment turns verbose on through make, like V=1 on the command line" {
  V=1 run make -C "${ROOT}" -pn help
  grep -q '^ORRERY_VERBOSE := 1$' <<<"${output}"
  V=0 run make -C "${ROOT}" -pn help
  run ! grep -q '^ORRERY_VERBOSE :=' <<<"${output}"
  V=maybe run --separate-stderr make -C "${ROOT}" -n help
  [ "${status}" -eq 2 ]
}

@test "another per-target variable from the environment is still blanked" {
  NODE=cp1 run make -C "${ROOT}" -pn help
  grep -q '^NODE := *$' <<<"${output}"
}

@test "a ▷ line shows a path under the repository root as scripts/..." {
  mk 'run_read printf "%s\n" "'"${ROOT}"'/scripts/virt.sh" list --all'
  ORRERY_VERBOSE=1 run --separate-stderr "${T}"
  [ "${stderr}" = "▷ printf %s\\\\n scripts/virt.sh list --all" ]
}

@test "a ▶ line shows a path under the repository root as scripts/..., and the command still gets the full path" {
  mk 'run printf "%s\n" "'"${ROOT}"'/scripts/virt.sh"'
  run --separate-stderr "${T}"
  [ "${output}" = "${ROOT}/scripts/virt.sh" ]
  [ "${stderr}" = "▶ printf %s\\\\n scripts/virt.sh" ]
}

@test "a path outside the root, or with the root not as a prefix, is printed unchanged" {
  mk 'run_read printf "%s\n" /etc/hosts "x'"${ROOT}"'/scripts/a" "'"${ROOT}"'"'
  ORRERY_VERBOSE=1 run --separate-stderr "${T}"
  [ "${stderr}" = "▷ printf %s\\\\n /etc/hosts x${ROOT}/scripts/a ${ROOT}" ]
}

@test "a secret inside a path argument is still masked when the path is shortened" {
  mk 'redaction::add sekrit-value-1; run_read true "'"${ROOT}"'/scripts/sekrit-value-1.txt"'
  ORRERY_VERBOSE=1 run --separate-stderr "${T}"
  [[ "${stderr}" != *sekrit-value-1* ]]
  [[ "${stderr}" == "▷ true 'scripts/"* ]]
  [[ "${stderr}" == *"***"* ]]
}

@test "a path argument equal to the root and a slash is printed unchanged, not as an empty argument" {
  mk 'run_read printf "%s\n" "'"${ROOT}"'/"'
  ORRERY_VERBOSE=1 run --separate-stderr "${T}"
  [ "${stderr}" = "▷ printf %s\\\\n ${ROOT}/" ]
}

@test "the error line of a failing command shows a path under the root as scripts/..." {
  mk 'run false "'"${ROOT}"'/scripts/virt.sh" list'
  run --separate-stderr "${T}"
  [ "${status}" -ne 0 ]
  [[ "${stderr}" == *"command failed (exit 1): false scripts/virt.sh list"* ]]
  [[ "${stderr}" != *"${ROOT}/scripts"* ]]
}

@test "BATS_JOBS reaches scripts-check from the environment and from the command line, and an empty value is no setting" {
  BATS_JOBS=3 run make -C "${ROOT}" -pn scripts-check
  grep -q '^BATS_JOBS = 3$' <<<"${output}"
  run make -C "${ROOT}" -pn scripts-check BATS_JOBS=2
  grep -q '^BATS_JOBS = 2$' <<<"${output}"
  BATS_JOBS='' run make -C "${ROOT}" -pn scripts-check
  run ! grep -q '^BATS_JOBS = [0-9]' <<<"${output}"
}
