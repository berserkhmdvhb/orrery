#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# What etcd.sh snapshot, certs.sh bundle, nodes.sh remove, upgrade.sh talos and writer.sh check print and exit with when talosctl or kubectl
# exits 7 (characterisation tests, rule C01: they pin today's behaviour before T4 changes it). The stubs live in this test's own bin
# directory, first on PATH, with the repo's pinned tools after it (common.sh would otherwise put them first). Nothing talks to a cluster.
# The line a script closes with after an errexit death is `✗ NAME failed (exit N, Ns)` (common.sh _on_exit). Where a test says "T4 changes
# this", T4 rewrites the assertion (C03); nothing here is skipped (C05).

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  BIN="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${BIN}"
  stub_path "${BIN}" "${BATS_TEST_DIRNAME}/stubs/etcd" "${BATS_TEST_DIRNAME}/stubs/certs"
  unset CI GITHUB_ACTIONS DRY_RUN
  export NO_COLOR=1 ORRERY_YES=1 ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh"
  export HOME="${BATS_TEST_TMPDIR}/home"
  export XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run"
  STATE="${HOME}/.local/state/orrery/local"
  mkdir -p "${STATE}" "${HOME}/.config/orrery" "${XDG_RUNTIME_DIR}"
  chmod 700 "${XDG_RUNTIME_DIR}"
  : > "${BATS_TEST_TMPDIR}/calls"
}

# stub NAME BODY: an executable NAME in this test's bin directory.
stub() { printf '#!/bin/bash\n%s\n' "$2" > "${BIN}/$1"; chmod +x "${BIN}/$1"; }

# closing: the stderr line the script closes with after an errexit death; empty when there is none.
closing() { grep -E '^(.*Z )?✗ .* failed \(exit [0-9]+' <<<"${stderr}" || true; }

# Task 4b changed this assertion to the closing line (C03): remove_plaintext is an exit hook now, and _on_exit sees the run's status.
@test "etcd.sh snapshot, talosctl etcd snapshot exits 7: exit 7, the command-failed line, and the closing line" {
  printf '# c\nAGE-SECRET-KEY-STUBSECRET\n' > "${HOME}/.config/orrery/backup-age.key"
  chmod 600 "${HOME}/.config/orrery/backup-age.key"
  : > "${STATE}/talosconfig"
  # etcd status answers (the node is chosen), the snapshot itself fails
  stub talosctl 'case "$*" in *"etcd snapshot"*) exit 7 ;; esac; exec "'"${ROOT}"'/tests/stubs/etcd/talosctl" "$@"'
  ORRERY_NODES_FILE="${BATS_TEST_DIRNAME}/fixtures/nodes-etcd.json" run --separate-stderr "${ROOT}/scripts/etcd.sh" snapshot
  [ "${status}" -eq 7 ]
  [[ "${stderr}" == *"command failed (exit 7): "* ]]
  [[ "$(closing)" =~ ^✗\ (etcd|certs)\.sh\ failed\ \(exit\ 7,\ [0-9]+s\)$ ]]
  [ -z "$(ls -A "${XDG_RUNTIME_DIR}")" ]
}

# Task 4b changed this assertion to the closing line (C03); certs.sh's remove_all_plaintext is an exit hook too. `bundle` is the subcommand that dies by
# errexit on talosctl: the `get machineconfig` pipeline runs in a subshell under `if ! dry`, with no `||`.
@test "certs.sh bundle, talosctl get machineconfig exits 7: exit 7, the command-failed line, and the closing line" {
  printf '# c\nAGE-SECRET-KEY-STUBSECRET\n' > "${HOME}/.config/orrery/backup-age.key"
  chmod 600 "${HOME}/.config/orrery/backup-age.key"
  : > "${STATE}/talosconfig"
  # version answers (the first control plane is chosen), the machine config read fails
  stub talosctl 'case "$*" in *"get machineconfig"*) exit 7 ;; esac; exec "'"${ROOT}"'/tests/stubs/certs/talosctl" "$@"'
  ORRERY_NODES_FILE="${BATS_TEST_DIRNAME}/fixtures/nodes-etcd.json" run --separate-stderr "${ROOT}/scripts/certs.sh" bundle
  [ "${status}" -eq 7 ]
  [[ "${stderr}" == *"command failed (exit 7): "* ]]
  [[ "$(closing)" =~ ^✗\ (etcd|certs)\.sh\ failed\ \(exit\ 7,\ [0-9]+s\)$ ]]
  [ -z "$(ls -A "${XDG_RUNTIME_DIR}")" ]
}

# Unlike etcd.sh, nodes.sh, upgrade.sh and writer.sh print the closing line today (their EXIT traps hand _on_exit the failing status), so
# T4's assertion for them stays the same (C03).
@test "nodes.sh remove, kubectl exits 7: exit 7, closing line '✗ nodes.sh failed (exit 7, Ns)' already present today" {
  stub kubectl 'case "$*" in *readyz*) exit 0 ;; esac; exit 7'
  run --separate-stderr "${ROOT}/scripts/nodes.sh" remove orrery-w1
  [ "${status}" -eq 7 ]
  [[ "${stderr}" == *"command failed (exit 7): "*"get nodes"* ]]
  [[ "$(closing)" =~ ^✗\ nodes\.sh\ failed\ \(exit\ 7,\ [0-9]+s\)$ ]]
}

@test "upgrade.sh talos, kubectl exits 7: exit 7, closing line '✗ upgrade.sh failed (exit 7, Ns)' already present today" {
  printf 'aaaa\n' > "${BATS_TEST_TMPDIR}/schematic.id"
  stub kubectl 'case "$*" in *readyz*) exit 0 ;; esac; exit 7'
  ORRERY_IMAGE_DIR="${BATS_TEST_TMPDIR}" run --separate-stderr "${ROOT}/scripts/upgrade.sh" talos --to-version v1.9.0
  [ "${status}" -eq 7 ]
  # the read runs under retry now (the kubectl timeout), so the trap names retry's own `return "${rc}"`, not the kubectl line
  [[ "${stderr}" == *"command failed (exit 7): "* ]]
  [[ "$(closing)" =~ ^[0-9:]+Z\ ✗\ upgrade\.sh\ failed\ \(exit\ 7,\ [0-9]+s\)$ ]]
}

@test "writer.sh check, kubectl exits 7 on the primary read: exit 7, closing line '✗ writer.sh failed (exit 7, Ns)'" {
  : > "${STATE}/kubeconfig"
  printf '20261210t101500z-ab12\n1\n2\n' > "${BATS_TEST_TMPDIR}/acks"
  stub kubectl 'case "$*" in *currentPrimary*) exit 7 ;; esac; echo "app-db-credentials|app|ghcr.io/x/postgresql:16"'
  run --separate-stderr "${ROOT}/scripts/writer.sh" check --acks-file "${BATS_TEST_TMPDIR}/acks"
  [ "${status}" -eq 7 ]
  [[ "${stderr}" == *"command failed (exit 7): "* ]]
  [[ "$(closing)" =~ ^✗\ writer\.sh\ failed\ \(exit\ 7,\ [0-9]+s\)$ ]]
}
