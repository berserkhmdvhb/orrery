#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# Task 4b: the library's INT/TERM/HUP traps, exit_hook_add, cleanup_keep, the exit order (hooks, run log, cleanup), the scripts' own traps
# converted to exit hooks, and the ERR line that names the caller's frame. A test only signals a process it started itself.

load lib/stub-path

setup() {
  env --default-signal=INT true 2>/dev/null || skip "env --default-signal is missing (coreutils 8.31+): a script started with SIGINT ignored cannot trap it"
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  LIB="${ROOT}/scripts/lib/common.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES ORRERY_BANNER_SHOWN ORRERY_RUN_ID ORRERY_MAKE_TARGET ORRERY_LOG_ENABLED ORRERY_LOG_ACTIVE ORRERY_LOG_REGS ORRERY_TTY2 ORRERY_ENV
  export HOME="${BATS_TEST_TMPDIR}/home" TMPDIR="${BATS_TEST_TMPDIR}/tmp" XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run" ORRERY_BANNER=off
  mkdir -p "${HOME}/.local/state/orrery/local" "${TMPDIR}" "${XDG_RUNTIME_DIR}"
  chmod 700 "${XDG_RUNTIME_DIR}"
  T="${BATS_TEST_TMPDIR}/t.sh"
  M="${BATS_TEST_TMPDIR}/marker"
  : >"${BATS_TEST_TMPDIR}/calls"
}

# mk BODY: a scratch script that sources the library, then runs BODY.
mk() {
  printf '#!/usr/bin/env -S --default-signal=INT,TERM,HUP bash\nsource "%s"\nparse_args "$@"\n%s\n' "${LIB}" "$1" >"${T}"
  chmod +x "${T}"
}

# bg CMD...: start CMD in the background (its own child), output into files; then `until_marker` and `stop SIG` end it.
bg() {
  env --default-signal=INT,TERM,HUP "$@" >"${BATS_TEST_TMPDIR}/out" 2>"${BATS_TEST_TMPDIR}/err" &
  PID=$!
}
until_marker() {
  local i
  for ((i = 0; i < 100; i++)); do
    [[ -e "${M}" ]] && return 0
    sleep 0.1
  done
  kill "${PID}" 2>/dev/null || true
  return 1
}
# stop SIG: send SIG to the background child, wait for it; its exit status is in RC, its stderr in ERR.
stop() {
  kill -"$1" "${PID}"
  RC=0
  wait "${PID}" || RC=$?
  ERR="$(<"${BATS_TEST_TMPDIR}/err")"
}
# stub NAME BODY: an executable NAME in a per-test bin directory; the test then calls stub_path with it and the stub directory it wraps.
stub() {
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  printf '#!/bin/bash\n%s\n' "$2" >"${BATS_TEST_TMPDIR}/bin/$1"
  chmod +x "${BATS_TEST_TMPDIR}/bin/$1"
}

@test "TERM, INT and HUP: one line naming the signal, exit 143, 130 and 129; the hook ran, the temp dir is gone, the kept path stays" {
  for pair in TERM:143 INT:130 HUP:129; do
    sig="${pair%%:*}" code="${pair##*:}"
    d="${BATS_TEST_TMPDIR}/d-${sig}"
    mkdir -p "${d}"
    mkdir -p "${d}-tmp"
    mk 'k="'"${d}"'/keep"; : >"${k}"; cleanup_add "'"${d}"'-tmp"; cleanup_keep "${k}"
exit_hook_add "echo hook-ran-'"${sig}"' >>'"${BATS_TEST_TMPDIR}"'/calls"
kill -'"${sig}"' $$
sleep 5'
    run --separate-stderr "${T}"
    [ "${status}" -eq "${code}" ]
    [ "$(grep -c "stopped by SIG${sig}" <<<"${stderr}")" -eq 1 ]
    [[ "${stderr}" == *"✗ t.sh stopped by SIG${sig} (exit ${code}"* ]]
    [[ "${stderr}" != *"failed (exit"* ]]
    grep -qx "hook-ran-${sig}" "${BATS_TEST_TMPDIR}/calls"
    [ -e "${d}/keep" ]
    [ ! -e "${d}-tmp" ]
  done
}

@test "cleanup_keep: a registered directory goes, except what it holds that is kept (the kept path and its parents stay)" {
  d="${BATS_TEST_TMPDIR}/c"
  mkdir -p "${d}/sub" "${d}/other"
  : >"${d}/sub/plan"
  : >"${d}/other/x"
  mk 'cleanup_add "'"${d}"'/sub" "'"${d}"'/other"; cleanup_keep "'"${d}"'/sub/plan"; exit 0'
  run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  [ -e "${d}/sub/plan" ]
  [ ! -e "${d}/other" ]
}

@test "exit hooks run before the cleanup registry, and see the run's own status" {
  d="${BATS_TEST_TMPDIR}/h"
  mkdir -p "${d}"
  mk 'cleanup_add "'"${d}"'"
exit_hook_add "echo rc=\$? >>'"${BATS_TEST_TMPDIR}"'/calls; [ -d '"${d}"' ] && echo dir-still-there >>'"${BATS_TEST_TMPDIR}"'/calls; false"
exit_hook_add "echo second >>'"${BATS_TEST_TMPDIR}"'/calls"
exit 7'
  run --separate-stderr "${T}"
  [ "${status}" -eq 7 ]
  [[ "${stderr}" == *"✗ t.sh failed (exit 7,"* ]]
  [ ! -e "${d}" ]
  [ "$(sed -n 1p "${BATS_TEST_TMPDIR}/calls")" = rc=7 ]
  [ "$(sed -n 2p "${BATS_TEST_TMPDIR}/calls")" = dir-still-there ]
  [ "$(sed -n 3p "${BATS_TEST_TMPDIR}/calls")" = second ]
}

@test "a signal with the run log on: the hook's line, then the signal's, then the log's closing line, in the log too; the private directory is gone" {
  mk 'run_log_start demo
exit_hook_add "echo hook-line >&2"
kill -TERM $$
sleep 5'
  run --separate-stderr "${T}"
  [ "${status}" -eq 143 ]
  f=("${HOME}/.local/state/orrery/local/logs/"*.log)
  [ "${#f[@]}" -eq 1 ]
  mapfile -t L <"${f[0]}"
  n=${#L[@]}
  [[ "${L[n - 1]}" == *" log: "* ]]
  [[ "${L[n - 2]}" == *"stopped by SIGTERM"* || "${L[n - 3]}" == *"stopped by SIGTERM"* ]]
  grep -q 'hook-line' "${f[0]}"
  [ -z "$(ls -A "${TMPDIR}")" ]
  [ -z "$(ls -A "${XDG_RUNTIME_DIR}")" ]
}

@test "a failing command inside run: the ERR line names the caller's file:line and the expanded argv, never \"\$@\"" {
  mk 'f() {
  run sh -c "exit 3" a "b c"
}
f'
  run --separate-stderr "${T}"
  [ "${status}" -eq 3 ]
  [[ "${stderr}" == *"/t.sh:5: command failed (exit 3): sh -c exit\\ 3 a b\\ c"* ]]
  [[ "${stderr}" != *'"$@"'* ]]
  [[ "${stderr}" != *"common.sh"* ]]
}

@test "the argv of a failing run is masked like the printer's" {
  mk 'redaction::add SENTINEL-SECRET-VALUE
run false SENTINEL-SECRET-VALUE'
  run --separate-stderr "${T}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"/t.sh:5: command failed (exit 1): false '***'"* ]]
  [[ "$(grep 'command failed' <<<"${stderr}")" != *SENTINEL-SECRET-VALUE* ]]
}

@test "a failing plain command names its own file:line and text" {
  mk 'false plain-arg'
  run --separate-stderr "${T}"
  [[ "${stderr}" == *"/t.sh:4: command failed (exit 1): false plain-arg"* ]]
}

@test "etcd.sh: TERM while talosctl sleeps: the plaintext is scrubbed, exit 143, one signal line, the closing flows through" {
  mkdir -p "${HOME}/.config/orrery"
  printf '# c\nAGE-SECRET-KEY-STUBSECRET\n' >"${HOME}/.config/orrery/backup-age.key"
  chmod 600 "${HOME}/.config/orrery/backup-age.key"
  : >"${HOME}/.local/state/orrery/local/talosconfig"
  stub talosctl 'case "$*" in *"etcd snapshot"*) touch "'"${M}"'"; sleep 1; exit 0 ;; esac; exec "'"${ROOT}"'/tests/stubs/etcd/talosctl" "$@"'
  stub_path "${BATS_TEST_TMPDIR}/bin" "${BATS_TEST_DIRNAME}/stubs/etcd"
  export ORRERY_YES=1 ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh" ORRERY_NODES_FILE="${BATS_TEST_DIRNAME}/fixtures/nodes-etcd.json" ORRERY_LOG_ENABLED=0
  bg "${ROOT}/scripts/etcd.sh" snapshot
  until_marker
  stop TERM
  [ "${RC}" -eq 143 ]
  [[ "${ERR}" == *"stopped by SIGTERM (exit 143"* ]]
  [ -z "$(ls -A "${XDG_RUNTIME_DIR}")" ]
}

@test "certs.sh: TERM while talosctl sleeps: the plaintext is scrubbed, exit 143" {
  mkdir -p "${HOME}/.config/orrery"
  printf '# c\nAGE-SECRET-KEY-STUBSECRET\n' >"${HOME}/.config/orrery/backup-age.key"
  chmod 600 "${HOME}/.config/orrery/backup-age.key"
  : >"${HOME}/.local/state/orrery/local/talosconfig"
  stub talosctl 'case "$*" in *"get machineconfig"*) touch "'"${M}"'"; sleep 1; exit 0 ;; esac; exec "'"${ROOT}"'/tests/stubs/certs/talosctl" "$@"'
  stub_path "${BATS_TEST_TMPDIR}/bin" "${BATS_TEST_DIRNAME}/stubs/certs"
  export ORRERY_YES=1 ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh" ORRERY_NODES_FILE="${BATS_TEST_DIRNAME}/fixtures/nodes-etcd.json" ORRERY_LOG_ENABLED=0
  bg "${ROOT}/scripts/certs.sh" bundle
  until_marker
  stop TERM
  [ "${RC}" -eq 143 ]
  [[ "${ERR}" == *"stopped by SIGTERM (exit 143"* ]]
  [ -z "$(ls -A "${XDG_RUNTIME_DIR}")" ]
}

@test "nodes.sh reboot and upgrade.sh talos: TERM after the drain runs rolling::left_cordoned and names the node, exit 143" {
  export ORRERY_YES=1 ORRERY_NODE_POLL_SECONDS=0 ORRERY_NODE_TIMEOUT_SECONDS=2 ORRERY_UPGRADE_POLL_SECONDS=0 ORRERY_UPGRADE_TIMEOUT_SECONDS=2 ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh" ORRERY_LOG_ENABLED=0
  export ORRERY_IMAGE_DIR="${BATS_TEST_TMPDIR}/image"
  mkdir -p "${ORRERY_IMAGE_DIR}"
  printf 'aaaa\n' >"${ORRERY_IMAGE_DIR}/schematic.id"
  stub talosctl 'case "$*" in *" reboot"*|*" upgrade "*) touch "'"${M}"'"; sleep 1; exit 0 ;; esac; exec "'"${ROOT}"'/tests/stubs/upgrade/talosctl" "$@"'
  stub_path "${BATS_TEST_TMPDIR}/bin" "${BATS_TEST_DIRNAME}/stubs/upgrade"
  bg "${ROOT}/scripts/nodes.sh" reboot --node orrery-cp1
  until_marker
  stop TERM
  [ "${RC}" -eq 143 ]
  [[ "${ERR}" == *"orrery-cp1 is left cordoned"* ]]
  [[ "${ERR}" == *"stopped by SIGTERM (exit 143"* ]]
  rm -f "${M}"
  bg "${ROOT}/scripts/upgrade.sh" talos --to-version v1.14.7
  until_marker
  stop TERM
  [ "${RC}" -eq 143 ]
  [[ "${ERR}" == *"orrery-cp1 is left cordoned"* ]]
  [[ "${ERR}" == *"stopped by SIGTERM (exit 143"* ]]
}

@test "ovh-allowlist-check.sh: TERM during the TEST-NET phase restores the real addresses, exit 143" {
  export ORRERY_ENV=ovh ORRERY_ALLOWLIST_PAUSE_SECONDS=0 ORRERY_ALLOWLIST_SETTLE_SECONDS=0 ORRERY_ALLOWLIST_RESTORE_PAUSE_SECONDS=0 ORRERY_YES=1 ORRERY_LOG_ENABLED=0
  mkdir -p "${HOME}/.config/orrery" "${HOME}/.local/state/orrery/ovh"
  printf 'fixture-pass\n' >"${HOME}/.config/orrery/state-passphrase"
  chmod 600 "${HOME}/.config/orrery/state-passphrase"
  export ORRERY_OVH_OPENSTACK_ENV_FILE="${BATS_TEST_TMPDIR}/ovh-openstack.env" ORRERY_OVH_ENV_FILE="${BATS_TEST_TMPDIR}/ovh.env"
  printf 'OS_AUTH_URL=https://auth.example.invalid/v3\nOS_IDENTITY_API_VERSION=3\nOS_USER_DOMAIN_NAME=Default\nOS_PROJECT_DOMAIN_NAME=Default\nOS_PROJECT_ID=abc123\nOS_USERNAME=user-1\nOS_PASSWORD=s3cr3t-pw-VALUE\nOS_REGION_NAME=GRA11\n' >"${ORRERY_OVH_OPENSTACK_ENV_FILE}"
  printf 'OWNER_CIDRS=192.0.2.7/32,198.51.100.0/24\n' >"${ORRERY_OVH_ENV_FILE}"
  chmod 600 "${ORRERY_OVH_OPENSTACK_ENV_FILE}" "${ORRERY_OVH_ENV_FILE}"
  printf '#!/bin/bash\nexit 0\n' >"${BATS_TEST_TMPDIR}/preflight"
  printf '#!/bin/bash\nlast=$(cat "%s/applied-owner" 2>/dev/null || true)\ncase "$last" in *192.0.2.1/32*) touch "%s"; sleep 1; exit 124 ;; esac\necho "bash: /dev/tcp/$1/$2: Connection refused" >&2\nexit 1\n' "${BATS_TEST_TMPDIR}" "${M}" >"${BATS_TEST_TMPDIR}/connect"
  chmod +x "${BATS_TEST_TMPDIR}/preflight" "${BATS_TEST_TMPDIR}/connect"
  export ORRERY_PREFLIGHT_FILE="${BATS_TEST_TMPDIR}/preflight" ORRERY_ALLOWLIST_CONNECT="${BATS_TEST_TMPDIR}/connect"
  export STUB_API_JSON='"198.51.100.9"'
  export STUB_PLAN_JSON='{"resource_changes":[{"address":"openstack_lb_listener_v2.this[\"80\"]","type":"openstack_lb_listener_v2","change":{"actions":["update"]}}]}'
  bg "${ROOT}/scripts/ovh-allowlist-check.sh"
  until_marker
  stop TERM
  [ "${RC}" -eq 143 ]
  [[ "${ERR}" == *"stopped by SIGTERM (exit 143"* ]]
  [[ "${ERR}" == *"your real addresses are back"* ]]
  run ! grep -q 192.0.2.1/32 "${BATS_TEST_TMPDIR}/applied-owner"
}

# trap_hits: stdin is grep -rn output (file:line:text); print what sets a trap on a signal or EXIT: `trap X ...`, `trap -- X ...`, first on the line or after ; && || { ( ...
# `trap -p` and `trap - SIG` (read, remove) are not setting one. A comment line is not code.
trap_hits() {
  grep -E '(^|[:;&|{(])[[:space:]]*trap[[:space:]]+(--|[^-[:space:]])' | grep -vE '^[^:]*:[0-9]+:[[:space:]]*#' || true
}

@test "the trap matcher catches trap -- X, a trap after ; and a trap after {, and lets trap -p and trap - alone" {
  for s in "trap -- 'x' EXIT" "true; trap 'x' INT" "{ trap 'x' TERM; }" "a && trap 'x' HUP" "(trap 'x' EXIT)"; do
    [ -n "$(trap_hits <<<"f.sh:3:${s}")" ]
  done
  for s in "saved=\$(trap -p INT TERM)" "trap - ERR" "# trap 'x' EXIT" "echo trap"; do
    [ -z "$(trap_hits <<<"f.sh:3:${s}")" ]
  done
}

@test "no script sets an EXIT, INT, TERM or HUP trap except the allow-list" {
  cd "${ROOT}"
  run grep -rn 'trap' scripts --include='*.sh'
  # allow-list: lib/common.sh (the library's own), openbao-apply.sh and openbao-snapshot.sh (POSIX sh in a Pod, no library), and one line each of host.sh (a loop-local INT TERM that puts the library's back) and writer.sh (inside the drill script that runs in the pod), and openbao.sh's `trap '' INT TERM HUP`: ignoring, so that the answer with a new token is not lost and a revocation is not cut off; approve-delete.sh's `trap '' PIPE`: a closed terminal must not end it before the approval is taken back
  found="$(trap_hits <<<"${output}" | grep -vE "^scripts/(lib/common|openbao-apply|openbao-snapshot)\.sh:|^scripts/(host\.sh:[0-9]+:  trap 'stop=1' INT TERM|writer\.sh:[0-9]+:trap 'stop=1' TERM INT|openbao\.sh:[0-9]+: +trap '' INT TERM HUP|approve-delete\.sh:[0-9]+:trap '' PIPE)\$" || true)"
  [ -z "${found}" ] || { echo "${found}"; false; }
}
