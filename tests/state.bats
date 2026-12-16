#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# Task 10c1: scripts/state.sh move (make state-move). Every test runs with a fake HOME holding the old layout: local's files at the root of
# ~/.local/state/orrery, ovh/ beside them, the bundles at the root of ~/.config/orrery. The script never reads a file's contents.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  STATE="${ROOT}/scripts/state.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES ORRERY_ENV ORRERY_RENAMES_WARNED ORRERY_RUN_ID ORRERY_LOCK_HELD ORRERY_LOG_ACTIVE
  export HOME="${BATS_TEST_TMPDIR}/home" TMPDIR="${BATS_TEST_TMPDIR}/tmp" XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run" ORRERY_BANNER=off
  mkdir -p "${HOME}" "${TMPDIR}" "${XDG_RUNTIME_DIR}"
  chmod 700 "${XDG_RUNTIME_DIR}"
  SR="${HOME}/.local/state/orrery"
  CF="${HOME}/.config/orrery"
  mkdir -p "${SR}/logs" "${SR}/host" "${SR}/etcd" "${SR}/drills" "${SR}/ovh" "${CF}"
  for f in kubeconfig kubeconfig.pre-rotate talosconfig talos.tfstate talos.tfstate.pre-import machines.tfstate machines.tfstate.backup orrery-ca.crt \
    logs/20261201T000000Z-aaaaaa-up.log host/watch-1.tsv etcd/20261201T000000Z.db.age drills/writer-aaaaaa.acks .lock; do
    printf 'content of %s\n' "${f}" >"${SR}/${f}"
  done
  printf 'ovh talosconfig\n' >"${SR}/ovh/talosconfig"
  printf 'ovh state of its own\n' >"${SR}/ovh/talos.tfstate"
  printf 'not local state\n' >"${SR}/stranger.txt"
  printf 'local bundle\n' >"${CF}/talos-secrets.yaml.age"
  printf 'local bundle before\n' >"${CF}/talos-secrets.yaml.age.prev"
  printf 'ovh bundle\n' >"${CF}/talos-secrets-ovh.yaml.age"
  printf 'owner file\n' >"${CF}/backup-s3.env"
  H="${BATS_TEST_TMPDIR}/holder.sh"
  M="${BATS_TEST_TMPDIR}/marker"
  F="${BATS_TEST_TMPDIR}/fifo"
}

teardown() {
  # flock runs its command as a child: kill that too, or it holds the test's output open for its 30 s read and rush (bats --jobs) reports the file failed
  [ -z "${PID:-}" ] || pkill -P "${PID}" 2>/dev/null || true
  [ -z "${PID:-}" ] || kill "${PID}" 2>/dev/null || true
}

# tree: every path under HOME, sorted, with its mode and its content (for a file).
tree() { (cd "${HOME}" && find . -mindepth 1 | sort | while read -r p; do if [ -f "${p}" ]; then echo "${p} $(stat -c %a "${p}") $(cat "${p}")"; else echo "${p} $(stat -c %a "${p}")"; fi; done); }

@test "a dry run prints each move and moves nothing" {
  tree >"${BATS_TEST_TMPDIR}/before"
  DRY_RUN=1 run --separate-stderr "${STATE}" move
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"▶ mv -- ${SR}/kubeconfig ${SR}/local/kubeconfig"* ]]
  [[ "${stderr}" == *"▶ mv -- ${CF}/talos-secrets-ovh.yaml.age ${CF}/ovh/talos-secrets.yaml.age"* ]]
  [[ "${stderr}" == *"left in ~/.local/state/orrery, not local's: "*ovh* ]]
  [[ "${stderr}" == *"✓ dry run: "* ]]
  tree >"${BATS_TEST_TMPDIR}/after"
  cmp "${BATS_TEST_TMPDIR}/before" "${BATS_TEST_TMPDIR}/after"
}

@test "a full move: each file lands in local/, ovh/ is untouched, the bundles land in ~/.config/orrery/<env>/ (mode 700), the old .lock is gone" {
  (cd "${HOME}" && find .local/state/orrery/ovh -type f | sort | xargs cat) >"${BATS_TEST_TMPDIR}/ovh.before"
  run --separate-stderr "${STATE}" move
  [ "${status}" -eq 0 ]
  for f in kubeconfig kubeconfig.pre-rotate talosconfig talos.tfstate talos.tfstate.pre-import machines.tfstate machines.tfstate.backup orrery-ca.crt \
    logs/20261201T000000Z-aaaaaa-up.log host/watch-1.tsv etcd/20261201T000000Z.db.age drills/writer-aaaaaa.acks; do
    [ "$(cat "${SR}/local/${f}")" = "content of ${f}" ]
    [ ! -e "${SR}/${f}" ]
  done
  [ ! -e "${SR}/.lock" ]
  [ ! -e "${SR}/local/.lock" ]
  [ "$(stat -c %a "${SR}/local")" = 700 ]
  [ "$(cat "${CF}/local/talos-secrets.yaml.age")" = "local bundle" ]
  [ "$(cat "${CF}/local/talos-secrets.yaml.age.prev")" = "local bundle before" ]
  [ "$(cat "${CF}/ovh/talos-secrets.yaml.age")" = "ovh bundle" ]
  [ "$(stat -c %a "${CF}/local")" = 700 ] && [ "$(stat -c %a "${CF}/ovh")" = 700 ]
  [ ! -e "${CF}/talos-secrets.yaml.age" ] && [ ! -e "${CF}/talos-secrets-ovh.yaml.age" ]
  [ "$(cat "${CF}/backup-s3.env")" = "owner file" ]
  (cd "${HOME}" && find .local/state/orrery/ovh -type f | sort | xargs cat) >"${BATS_TEST_TMPDIR}/ovh.after"
  cmp "${BATS_TEST_TMPDIR}/ovh.before" "${BATS_TEST_TMPDIR}/ovh.after"
  [ "$(cat "${SR}/stranger.txt")" = "not local state" ]
  [[ "${stderr}" == *"left in ~/.local/state/orrery, not local's: "*ovh*stranger.txt* ]]
  [ "$(grep -c '✓' <<<"${stderr}")" -eq 1 ]
  [[ "${stderr}" == *"✓ moved "* ]]
}

@test "a sparse old layout moves only what is there" {
  rm -rf "${SR}" "${CF}"
  mkdir -p "${SR}" "${CF}"
  printf 'k\n' >"${SR}/kubeconfig"
  run --separate-stderr "${STATE}" move
  [ "${status}" -eq 0 ]
  [ "$(cat "${SR}/local/kubeconfig")" = k ]
  [ ! -e "${CF}/local" ] && [ ! -e "${CF}/ovh" ]
  [[ "${stderr}" == *"✓ moved 1 entries"* ]]
}

@test "after the move the scripts use the new place without a ⚠, and a second run has nothing to move (exit 0, a ✓)" {
  run --separate-stderr "${STATE}" move
  [ "${status}" -eq 0 ]
  tree >"${BATS_TEST_TMPDIR}/after1"
  run --separate-stderr "${STATE}" move
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"✓ nothing to move"* ]]
  [[ "${stderr}" != *⚠* ]]
  tree >"${BATS_TEST_TMPDIR}/after2"
  # the second run's own lock file in local/ is the only difference
  diff <(grep -v '^./.local/state/orrery/local/.lock' "${BATS_TEST_TMPDIR}/after1") <(grep -v '^./.local/state/orrery/local/.lock' "${BATS_TEST_TMPDIR}/after2")
}

@test "it refuses on a clash, a name already in local/: exit 2, the names listed, nothing moved" {
  mkdir -p "${SR}/local"
  printf 'earlier\n' >"${SR}/local/kubeconfig"
  printf 'earlier\n' >"${SR}/local/etcd"
  tree >"${BATS_TEST_TMPDIR}/before"
  run --separate-stderr "${STATE}" move
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ these names are in both ~/.local/state/orrery and ~/.local/state/orrery/local: "*kubeconfig*etcd*"nothing was moved"* ]]
  tree >"${BATS_TEST_TMPDIR}/after"
  diff <(grep -v '/local/.lock\|/ovh/.lock' "${BATS_TEST_TMPDIR}/before") <(grep -v '/local/.lock\|/ovh/.lock' "${BATS_TEST_TMPDIR}/after")
}

@test "a move that stopped half way is finished by a second run (exit 0)" {
  mkdir -p "${SR}/local"
  mv "${SR}/kubeconfig" "${SR}/talosconfig" "${SR}/logs" "${SR}/local/"
  run --separate-stderr "${STATE}" move
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"✓ moved "* ]]
  [ "$(cat "${SR}/local/kubeconfig")" = "content of kubeconfig" ]
  [ "$(cat "${SR}/local/machines.tfstate")" = "content of machines.tfstate" ]
  [ "$(cat "${SR}/local/logs/20261201T000000Z-aaaaaa-up.log")" = "content of logs/20261201T000000Z-aaaaaa-up.log" ]
  [ ! -e "${SR}/kubeconfig" ] && [ ! -e "${SR}/etcd" ] && [ ! -e "${SR}/.lock" ]
  [ "$(cat "${CF}/local/talos-secrets.yaml.age")" = "local bundle" ]
}

@test "a split state: a read-only script gets the ⚠ once, a state-changing one is refused (exit 2)" {
  mkdir -p "${SR}/local"
  mv "${SR}/kubeconfig" "${SR}/local/"
  printf '#!/bin/bash\nsource "%s"\norrery_state_dir\n' "${ROOT}/scripts/lib/common.sh" >"${BATS_TEST_TMPDIR}/ro.sh"
  printf '#!/bin/bash\nsource "%s"\nenv_lock demo\necho ran\n' "${ROOT}/scripts/lib/common.sh" >"${BATS_TEST_TMPDIR}/rw.sh"
  chmod +x "${BATS_TEST_TMPDIR}/ro.sh" "${BATS_TEST_TMPDIR}/rw.sh"
  run --separate-stderr "${BATS_TEST_TMPDIR}/ro.sh"
  [ "${status}" -eq 0 ]
  [ "$(grep -cF '⚠ the local state is split between ~/.local/state/orrery and ~/.local/state/orrery/local; make state-move finishes the move' <<<"${stderr}")" -eq 1 ]
  run --separate-stderr "${BATS_TEST_TMPDIR}/rw.sh"
  [ "${status}" -eq 2 ]
  [[ "${output}" != *ran* ]]
  [[ "${stderr}" == *"✗ the local state is split between ~/.local/state/orrery and ~/.local/state/orrery/local; make state-move finishes the move"* ]]
}

@test "it refuses while an ovh run holds ovh/.lock: exit 2, nothing moved" {
  mkfifo "${F}"
  : >"${SR}/ovh/.lock"
  flock "${SR}/ovh/.lock" bash -c ': >"$1"; read -r -t 30 <>"$2" || true' _ "${M}" "${F}" &
  PID=$!
  for _ in $(seq 100); do [ -e "${M}" ] && break; sleep 0.1; done
  [ -e "${M}" ]
  run --separate-stderr "${STATE}" move
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ another orrery run holds the ovh lock"* ]]
  [ "$(cat "${SR}/kubeconfig")" = "content of kubeconfig" ]
  [ "$(cat "${CF}/talos-secrets-ovh.yaml.age")" = "ovh bundle" ]
  [ ! -e "${SR}/local" ]
}

@test "it refuses when a bundle already exists in its new place: exit 2, nothing moved" {
  mkdir -p "${CF}/local"
  printf 'new place\n' >"${CF}/local/talos-secrets.yaml.age"
  run --separate-stderr "${STATE}" move
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ ~/.config/orrery/local/talos-secrets.yaml.age exists already"* ]]
  [ "$(cat "${SR}/kubeconfig")" = "content of kubeconfig" ]
  [ "$(cat "${CF}/talos-secrets.yaml.age")" = "local bundle" ]
}

@test "it refuses while another run holds the local lock: exit 2, nothing moved" {
  mkfifo "${F}"
  printf '#!/bin/bash\nsource "%s"\nenv_lock holder-target\n: >"%s"\nread -r -t 30 <>"%s" || true\n' "${ROOT}/scripts/lib/common.sh" "${M}" "${F}" >"${H}"
  chmod +x "${H}"
  ORRERY_RUN_ID=aaa111 "${H}" >/dev/null 2>&1 &
  PID=$!
  for _ in $(seq 100); do [ -e "${M}" ] && break; sleep 0.1; done
  [ -e "${M}" ]
  run --separate-stderr env ORRERY_RUN_ID=bbb222 "${STATE}" move
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ another orrery run holds the local lock"* ]]
  [ "$(cat "${SR}/kubeconfig")" = "content of kubeconfig" ]
  [ ! -e "${SR}/local" ]
}

@test "it refuses under ORRERY_ENV=ovh, and an unknown or missing subcommand is exit 2; --help exits 0" {
  ORRERY_ENV=ovh run --separate-stderr "${STATE}" move
  [ "${status}" -eq 2 ]
  [ "$(cat "${SR}/kubeconfig")" = "content of kubeconfig" ]
  run --separate-stderr "${STATE}" bogus
  [ "${status}" -eq 2 ]
  run --separate-stderr "${STATE}"
  [ "${status}" -eq 2 ]
  run --separate-stderr "${STATE}" --help
  [ "${status}" -eq 0 ]
}
