#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# scripts/ca.sh export: the lab CA certificate (public part only) from the cluster to a file the host can trust.

bats_require_minimum_version 1.5.0

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}"
  export ORRERY_KUBECONFIG_FILE="${BATS_TEST_TMPDIR}/kubeconfig"
  : > "${ORRERY_KUBECONFIG_FILE}"
  unset CI GITHUB_ACTIONS
  : > "${BATS_TEST_TMPDIR}/calls"
  OUT="${HOME}/.local/state/orrery/local/orrery-ca.crt"
}

@test "export writes the CA certificate, mode 644, and no key" {
  run "${ROOT}/scripts/ca.sh" export
  [ "${status}" -eq 0 ]
  [ -f "${OUT}" ]
  [ "$(stat -c %a "${OUT}")" = 644 ]
  [ "$(head -n 1 "${OUT}")" = "-----BEGIN CERTIFICATE-----" ]
  [ "$(grep -c 'BEGIN' "${OUT}")" -eq 1 ]
  run ! grep -q 'PRIVATE KEY' "${OUT}"
}

@test "export reads through the explicit kubeconfig and never asks for tls.key" {
  run "${ROOT}/scripts/ca.sh" export
  [ "${status}" -eq 0 ]
  grep -qF -- "--kubeconfig ${ORRERY_KUBECONFIG_FILE}" "${BATS_TEST_TMPDIR}/calls"
  run ! grep -q 'tls\.key' "${BATS_TEST_TMPDIR}/calls"
}

@test "export refuses data that holds a private key, and writes nothing" {
  STUB_CA_WITH_KEY=1 run "${ROOT}/scripts/ca.sh" export
  [ "${status}" -ne 0 ]
  [ ! -e "${OUT}" ]
  [[ "${output}" != *"PRIVATE KEY-----"* ]]
}

@test "export falls back to tls.crt when ca.crt is empty" {
  STUB_CA_EMPTY=1 run "${ROOT}/scripts/ca.sh" export
  [ "${status}" -eq 0 ]
  [ "$(head -n 1 "${OUT}")" = "-----BEGIN CERTIFICATE-----" ]
}

@test "export fails and keeps the old file when the Secret cannot be read" {
  mkdir -p "$(dirname "${OUT}")"
  echo old > "${OUT}"
  STUB_CA_MISSING=1 run "${ROOT}/scripts/ca.sh" export
  [ "${status}" -ne 0 ]
  [ "$(cat "${OUT}")" = old ]
}

@test "export leaves no temporary file behind" {
  run "${ROOT}/scripts/ca.sh" export
  [ "${status}" -eq 0 ]
  [ "$(ls "$(dirname "${OUT}")")" = orrery-ca.crt ]
}

@test "ca.sh answers -h, and refuses an unknown subcommand" {
  run "${ROOT}/scripts/ca.sh" -h
  [ "${status}" -eq 0 ]
  run "${ROOT}/scripts/ca.sh" nope
  [ "${status}" -ne 0 ]
}

@test "the export holds both CAs during the move" {
  mkdir -p "${HOME}/.config/orrery/local"
  printf -- '-----BEGIN CERTIFICATE-----\nbmV3IHJvb3Q=\n-----END CERTIFICATE-----\n' >"${HOME}/.config/orrery/local/openbao-ca-root.crt"
  run "${ROOT}/scripts/ca.sh" export
  [ "${status}" -eq 0 ]
  [ "$(grep -c -- '-----BEGIN CERTIFICATE-----' "${OUT}")" -eq 2 ]
  grep -qx 'bmV3IHJvb3Q=' "${OUT}"
  [ "$(head -n 1 "${OUT}")" = "-----BEGIN CERTIFICATE-----" ]
}

@test "export refuses a root certificate file that holds a private key, and writes nothing" {
  mkdir -p "${HOME}/.config/orrery/local"
  printf -- '-----BEGIN PRIVATE KEY-----\nZmFrZQ==\n-----END PRIVATE KEY-----\n' >"${HOME}/.config/orrery/local/openbao-ca-root.crt"
  run "${ROOT}/scripts/ca.sh" export
  [ "${status}" -ne 0 ]
  [ ! -e "${OUT}" ]
}
