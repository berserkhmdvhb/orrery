#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# scripts/backup-key.sh and scripts/etcd.sh: encrypted etcd snapshots and recovery from them, with stubs for talosctl, age and kubectl
# (tests/stubs/etcd). The destructive call sequence of `recover` is pinned by tests/golden/etcd-recover.calls. Review Focus 5: a failing
# age or talosctl leaves no plaintext (the stubbed $XDG_RUNTIME_DIR is empty afterwards) and the output never holds the snapshot or the key.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  ETCD="${ROOT}/scripts/etcd.sh"
  KEYGEN="${ROOT}/scripts/backup-key.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs/etcd"
  unset CI GITHUB_ACTIONS DRY_RUN NO_COLOR
  export ORRERY_BREAK_GLASS=etcd-recover ORRERY_NODE_POLL_SECONDS=0 ORRERY_NODE_TIMEOUT_SECONDS=2 ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh"
  export ORRERY_NODES_FILE="${BATS_TEST_DIRNAME}/fixtures/nodes-etcd.json" STUB_NODE_COUNT=5
  export HOME="${BATS_TEST_TMPDIR}/home"
  export XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run"
  KEY="${HOME}/.config/orrery/backup-age.key"
  OUTDIR="${HOME}/.local/state/orrery/local/etcd"
  mkdir -p "${HOME}/.local/state/orrery/local" "${HOME}/.config/orrery" "${XDG_RUNTIME_DIR}"
  chmod 700 "${XDG_RUNTIME_DIR}"
  printf '# created: stub\nAGE-SECRET-KEY-STUBSECRET\n' > "${KEY}"
  chmod 600 "${KEY}"
  SNAP="${BATS_TEST_TMPDIR}/snap.db.age"
  printf 'age-encryption.org/v1\n-> X25519 stub\nCIPHERTEXT\n' > "${SNAP}"
  : > "${BATS_TEST_TMPDIR}/calls"
}

calls() { cat "${BATS_TEST_TMPDIR}/calls"; }
# the calls that matter to a recovery: every age and talosctl call (kubectl only waits)
tcalls() { calls | grep -E '^(age|talosctl) '; }
norm() { sed -e "s#${XDG_RUNTIME_DIR}/orrery-etcd\.[A-Za-z0-9]*#<PLAIN>#g" -e "s#${BATS_TEST_TMPDIR}#<TMP>#g" -e "s#${ROOT}#<REPO>#g"; }
golden() {
  local f="${BATS_TEST_DIRNAME}/golden/$1"
  if [ -n "${UPDATE_GOLDEN:-}" ]; then norm > "${f}"; return 0; fi
  norm | diff -u "${f}" -
}
# no_call PATTERN: no recorded call matches the ERE. every LINEPATTERN TEXT: every recorded call matching the ERE holds the fixed TEXT. (A bare
# `! cmd` in a test body never fails it, so the negations are functions: their status is the test's.)
no_call() { ! calls | grep -qE "$@"; }
every() { ! calls | grep -E -- "$1" | grep -qvF -- "$2"; }
# nothing that changes the cluster ran, and no plaintext is left
untouched() { ! calls | grep -qE ' (reset|bootstrap) |^age -d '; }
no_plaintext() { [ -z "$(ls -A "${XDG_RUNTIME_DIR}")" ]; }
# the output holds neither the snapshot's bytes, nor the key, nor its recipient
no_secret() {
  [[ "${output}" != *SNAPSHOT-SECRET-BYTES* && "${output}" != *AGE-SECRET-KEY* && "${output}" != *age1stubrecipient* ]]
}

# --- backup-key.sh keygen ---------------------------------------------------------------------------------------------------

@test "keygen writes the key with mode 0600, and prints neither the key nor the recipient" {
  rm "${KEY}"
  run "${KEYGEN}" keygen
  echo "${output}"
  [ "${status}" -eq 0 ]
  [ "$(stat -c %a "${KEY}")" = 600 ]
  grep -q 'AGE-SECRET-KEY' "${KEY}"
  no_secret
  [[ "${output}" == *"✓"* ]]
}

@test "keygen refuses to overwrite an existing key, and leaves it as it was" {
  before=$(sha256sum "${KEY}")
  run "${KEYGEN}" keygen
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"already exists"* ]]
  [ "$(sha256sum "${KEY}")" = "${before}" ]
  no_call '^age-keygen -o'
}

@test "keygen: a failing age-keygen prints ✗, leaves no key file, and never prints the key" {
  rm "${KEY}"
  STUB_KEYGEN_FAILS=1 run "${KEYGEN}" keygen
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ age-keygen failed (exit 3); nothing was written"* ]]
  [ ! -e "${KEY}" ]
  no_secret
}

@test "backup-key.sh: -h exits 0, an unknown subcommand exits 2" {
  run "${KEYGEN}" -h
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Usage: scripts/backup-key.sh"* ]]
  run "${KEYGEN}" frobnicate
  [ "${status}" -eq 2 ]
}

# --- etcd.sh snapshot -------------------------------------------------------------------------------------------------------

@test "snapshot: talosctl into the runtime dir, age to the recipient, a 0600 .db.age with the age header, the path printed, no plaintext left" {
  run --separate-stderr "${ETCD}" snapshot
  echo "${stderr}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == "${OUTDIR}/"[0-9]*T*Z.db.age ]]
  [ "$(stat -c %a "${output}")" = 600 ]
  [ "$(head -n 1 "${output}")" = "age-encryption.org/v1" ]
  [ "$(find "${OUTDIR}" -type f | wc -l)" -eq 1 ]
  no_plaintext
  tcalls | grep -q "^talosctl --talosconfig ${HOME}/.local/state/orrery/local/talosconfig --nodes 10.231.0.11 --endpoints 10.231.0.11 etcd snapshot ${XDG_RUNTIME_DIR}/orrery-etcd\."
  tcalls | grep -q '^age -r age1stubrecipient -o '
  no_call '^age -d'
  output="${stderr}" no_secret
}

@test "snapshot takes the first control plane whose etcd answers, names it (not its IP), and fails with ✗ and no files when none answers" {
  STUB_STATUS_FAILS=10.231.0.11 run --separate-stderr "${ETCD}" snapshot
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"the snapshot comes from it"* && "${stderr}" == *"etcd answers on orrery-cp2: "* ]]
  [[ "$(grep "etcd answers on" <<<"${stderr}")" != *10.231.* ]]
  tcalls | grep -q -- '--nodes 10.231.0.12 --endpoints 10.231.0.12 etcd snapshot '
  no_call -- '--nodes 10.231.0.11 .* etcd snapshot'
  rm -rf "${OUTDIR}"; : > "${BATS_TEST_TMPDIR}/calls"
  STUB_STATUS_FAILS="10.231.0.11 10.231.0.12 10.231.0.13" run "${ETCD}" snapshot
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"✗"* ]]
  no_call ' etcd snapshot '
  no_plaintext
  [ -z "$(ls -A "${OUTDIR}" 2>/dev/null)" ]
}

@test "snapshot: the output (stdout and stderr) never holds the snapshot's bytes, the key or the recipient" {
  run "${ETCD}" snapshot
  [ "${status}" -eq 0 ]
  no_secret
}

@test "snapshot with no key file fails with ✗ naming make backup-keygen, and runs no talosctl" {
  rm "${KEY}"
  run "${ETCD}" snapshot
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"✗"* && "${output}" == *"make backup-keygen"* ]]
  [ -z "$(tcalls)" ]
  no_plaintext
}

@test "snapshot: a key file with the wrong mode is refused" {
  chmod 644 "${KEY}"
  run "${ETCD}" snapshot
  [ "${status}" -ne 0 ]
  [ -z "$(tcalls)" ]
}

@test "snapshot refuses with ✗ when XDG_RUNTIME_DIR is unset or not a directory, with no fallback to /tmp" {
  unset XDG_RUNTIME_DIR
  run "${ETCD}" snapshot
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"✗"* && "${output}" == *XDG_RUNTIME_DIR* ]]
  [ -z "$(tcalls)" ]
  XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/not-there" run "${ETCD}" snapshot
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"✗"* ]]
  [ -z "$(tcalls)" ]
}

@test "snapshot: a failing age leaves no plaintext and no .db.age, and the output has no secret" {
  STUB_AGE_FAILS=1 run "${ETCD}" snapshot
  echo "${output}"
  [ "${status}" -ne 0 ]
  no_plaintext
  [ -z "$(ls -A "${OUTDIR}" 2>/dev/null)" ]
  no_secret
}

@test "snapshot: a failing talosctl leaves no plaintext and no .db.age, and age never ran" {
  STUB_SNAPSHOT_FAILS=1 run "${ETCD}" snapshot
  [ "${status}" -ne 0 ]
  no_plaintext
  [ -z "$(ls -A "${OUTDIR}" 2>/dev/null)" ]
  no_call '^age '
  no_secret
}

@test "snapshot: an interrupt (TERM) leaves no plaintext" {
  # a talosctl that hangs after writing the plaintext
  mkdir "${BATS_TEST_TMPDIR}/slow"
  printf '#!/bin/bash\ncase "$*" in *"etcd status"*) exit 0 ;; esac\nout="${@: -1}"\necho SNAPSHOT-SECRET-BYTES > "$out"\nexec sleep 30\n' > "${BATS_TEST_TMPDIR}/slow/talosctl"
  chmod +x "${BATS_TEST_TMPDIR}/slow/talosctl"
  PATH="${BATS_TEST_TMPDIR}/slow:${PATH}" "${ETCD}" snapshot > /dev/null 2>&1 &
  pid=$!
  for _ in $(seq 50); do [ -n "$(ls -A "${XDG_RUNTIME_DIR}")" ] && break; sleep 0.1; done
  [ -n "$(ls -A "${XDG_RUNTIME_DIR}")" ]
  kill -TERM "${pid}"
  pkill -TERM -P "${pid}" || true
  wait "${pid}" || true
  no_plaintext
}

# --- etcd.sh recover --------------------------------------------------------------------------------------------------------

@test "recover: the call sequence is the golden (decrypt, reset every control plane, wait, one bootstrap --recover-from, wait)" {
  run "${ETCD}" recover --snapshot-file "${SNAP}"
  echo "${output}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓"* ]]
  tcalls | golden etcd-recover.calls
}

@test "recover: only EPHEMERAL is wiped, only on the control planes, and bootstrap always has --recover-from, on one node" {
  run "${ETCD}" recover --snapshot-file "${SNAP}"
  [ "${status}" -eq 0 ]
  [ "$(tcalls | grep -c ' reset ')" -eq 3 ]
  every ' reset ' ' --system-labels-to-wipe EPHEMERAL --graceful=false --reboot --wait=false'
  no_call -- '--user-disks-to-wipe|--wipe-mode|--system-labels-to-wipe (STATE|META)|--system-labels-to-wipe [A-Z]+,'
  no_call '10\.231\.0\.2[12]'
  [ "$(tcalls | grep -c ' bootstrap')" -eq 1 ]
  tcalls | grep ' bootstrap' | grep -q -- "--recover-from ${XDG_RUNTIME_DIR}/orrery-etcd\."
  tcalls | grep ' bootstrap' | grep -q -- '--nodes 10.231.0.11 '
  # the resets all come before the bootstrap
  [ "$(tcalls | grep -nE ' bootstrap' | cut -d: -f1)" -gt "$(tcalls | grep -n ' reset ' | tail -n 1 | cut -d: -f1)" ]
}

@test "recover: every talosctl call names --talosconfig and every kubectl call --kubeconfig, never the default files" {
  run "${ETCD}" recover --snapshot-file "${SNAP}"
  [ "${status}" -eq 0 ]
  every '^talosctl ' "--talosconfig ${HOME}/.local/state/orrery/local/talosconfig "
  every '^kubectl ' "--kubeconfig ${HOME}/.local/state/orrery/local/kubeconfig "
  calls | grep -q '^kubectl '
}

@test "recover: no plaintext is left, and the output never holds the snapshot's bytes or the key" {
  run "${ETCD}" recover --snapshot-file "${SNAP}"
  [ "${status}" -eq 0 ]
  no_plaintext
  no_secret
}

@test "recover refuses without confirmation (no terminal, no ORRERY_BREAK_GLASS), changing nothing" {
  unset ORRERY_BREAK_GLASS
  run "${ETCD}" recover --snapshot-file "${SNAP}"
  [ "${status}" -eq 2 ]
  untouched
  no_plaintext
}

@test "recover is break-glass: ORRERY_YES=1 alone and a wrong ORRERY_BREAK_GLASS exit 2 with the hint, the exact name passes" {
  ORRERY_BREAK_GLASS='' ORRERY_YES=1 run "${ETCD}" recover --snapshot-file "${SNAP}" < /dev/null
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"ORRERY_BREAK_GLASS=etcd-recover"* ]]
  untouched
  ORRERY_BREAK_GLASS=wrong ORRERY_YES=1 run "${ETCD}" recover --snapshot-file "${SNAP}" < /dev/null
  [ "${status}" -eq 2 ]
  untouched
  run "${ETCD}" recover --snapshot-file "${SNAP}"
  [ "${status}" -eq 0 ]
}

@test "recover refuses outside the lab (CI is set), changing nothing" {
  CI=true run "${ETCD}" recover --snapshot-file "${SNAP}"
  [ "${status}" -eq 2 ]
  untouched
}

@test "recover refuses a --snapshot-file that is missing, not an age file, or unreadable, changing nothing" {
  run "${ETCD}" recover --snapshot-file "${BATS_TEST_TMPDIR}/nope.db.age"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"✗"* ]]
  untouched
  echo "SNAPSHOT-SECRET-BYTES" > "${BATS_TEST_TMPDIR}/plain.db"
  run "${ETCD}" recover --snapshot-file "${BATS_TEST_TMPDIR}/plain.db"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"✗"* && "${output}" == *"age"* ]]
  no_secret
  untouched
  chmod 000 "${SNAP}"
  if [ ! -r "${SNAP}" ]; then
    run "${ETCD}" recover --snapshot-file "${SNAP}"
    [ "${status}" -ne 0 ]
    untouched
  fi
  chmod 600 "${SNAP}"
}

@test "recover refuses with no --snapshot-file (usage, exit 2), and with no key file" {
  run "${ETCD}" recover
  [ "${status}" -eq 2 ]
  rm "${KEY}"
  run "${ETCD}" recover --snapshot-file "${SNAP}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"make backup-keygen"* ]]
  untouched
}

@test "recover refuses with ✗ when XDG_RUNTIME_DIR is unset, changing nothing" {
  unset XDG_RUNTIME_DIR
  run "${ETCD}" recover --snapshot-file "${SNAP}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"✗"* ]]
  untouched
}

@test "recover: a failing age (wrong key) stops before any reset and leaves no plaintext" {
  STUB_AGE_FAILS=1 run "${ETCD}" recover --snapshot-file "${SNAP}"
  [ "${status}" -ne 0 ]
  no_call ' (reset|bootstrap) '
  no_plaintext
  no_secret
}

@test "recover: a failing reset stops before the bootstrap and leaves no plaintext" {
  STUB_RESET_FAILS=1 run "${ETCD}" recover --snapshot-file "${SNAP}"
  [ "${status}" -ne 0 ]
  no_call ' bootstrap'
  no_plaintext
  no_secret
}

@test "recover: a failing bootstrap leaves no plaintext, and the bootstrap is not retried on another node" {
  STUB_BOOTSTRAP_FAILS=1 run "${ETCD}" recover --snapshot-file "${SNAP}"
  [ "${status}" -ne 0 ]
  [ "$(tcalls | grep -c ' bootstrap')" -eq 1 ]
  no_plaintext
  no_secret
}

@test "recover: nodes that never get Ready, or an etcd that never has all its members, time out with no plaintext left" {
  STUB_NOT_READY=1 run "${ETCD}" recover --snapshot-file "${SNAP}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"timed out"* ]]
  no_plaintext
  STUB_MEMBERS=orrery-cp1 run "${ETCD}" recover --snapshot-file "${SNAP}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"timed out"* ]]
  no_plaintext
}

@test "recover: a wait that runs out of time exits 124" {
  STUB_NOT_READY=1 run "${ETCD}" recover --snapshot-file "${SNAP}"
  [ "${status}" -eq 124 ]
  [[ "${output}" == *"timed out"* ]]
  no_plaintext
}

@test "recover keeps waiting while a member is a learner, or a control plane is not a member, until it times out" {
  STUB_LEARNER=orrery-cp2 run "${ETCD}" recover --snapshot-file "${SNAP}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"timed out"* && "${output}" == *"none a learner"* ]]
  no_plaintext
  STUB_MEMBERS="orrery-cp1 orrery-cp3" run "${ETCD}" recover --snapshot-file "${SNAP}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"timed out"* ]]
  STUB_MEMBERS="orrery-cp1 orrery-cp1 orrery-cp3" run "${ETCD}" recover --snapshot-file "${SNAP}"
  [ "${status}" -ne 0 ]
  no_plaintext
}

@test "recover: DRY_RUN=1 prints the commands, runs no reset or bootstrap, and leaves no plaintext" {
  DRY_RUN=1 run "${ETCD}" recover --snapshot-file "${SNAP}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"▶"* ]]
  untouched
  no_plaintext
}

# --- make -------------------------------------------------------------------------------------------------------------------

@test "make etcd-recover without SNAPSHOT_FILE prints the usage and exits 2; the targets are in make help" {
  run make -C "${ROOT}" etcd-recover
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"Usage: scripts/etcd.sh"* ]]
  run make -C "${ROOT}" -n etcd-recover SNAPSHOT_FILE=x.db.age
  [[ "${output}" == *"scripts/etcd.sh recover"* ]]
  run make -C "${ROOT}" help
  [[ "${output}" == *"backup-keygen"* && "${output}" == *"etcd-snapshot"* && "${output}" == *"etcd-recover"* ]]
  run make -C "${ROOT}" -n backup-keygen etcd-snapshot
  [[ "${output}" == *"scripts/backup-key.sh keygen"* && "${output}" == *"scripts/etcd.sh snapshot"* ]]
}

@test "etcd: a node name with a quote reaches yq intact (strenv), not as yq syntax" {
  printf '{"a\\"b": {"role": "controlplane"}}\n' > "${BATS_TEST_TMPDIR}/nodes-quote.json"
  ORRERY_NODES_FILE="${BATS_TEST_TMPDIR}/nodes-quote.json" run "${ETCD}" snapshot
  [ "${status}" -ne 0 ]
  [[ "${output}" == *'a"b is not in '* ]]
}

@test "the old positional FILE of recover and make etcd-recover FILE= still work, each with the ⚠ once" {
  unset ORRERY_RENAMES_WARNED
  run --separate-stderr "${ETCD}" recover "${SNAP}"
  [ "${status}" -eq 0 ]
  [[ "${output}${stderr}" == *"✓"* ]]
  [ "$(grep -cF '⚠ recover FILE is now recover --snapshot-file FILE; recover FILE stops working on 2027-01-15' <<< "${stderr}")" -eq 1 ]
  run --separate-stderr make -C "${ROOT}" -n etcd-recover FILE=x.db.age
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'scripts/etcd.sh recover --snapshot-file "x.db.age"'* ]]
  [ "$(grep -cF '⚠ FILE is now SNAPSHOT_FILE; FILE stops working on 2027-01-15' <<< "${stderr}")" -eq 1 ]
}

@test "recover without --snapshot-file names the make variable too" {
  run -2 --separate-stderr "${ROOT}/scripts/etcd.sh" recover
  [[ "${stderr}" == *"recover needs --snapshot-file FILE (with make: SNAPSHOT_FILE=FILE)"* ]]
}
