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

# two_cas: a lab CA the stub kubectl gives and a root in the config folder, each with one leaf: lab.leaf and root.leaf.
two_cas() {
  local d="${BATS_TEST_TMPDIR}/pki" ca
  mkdir -p "${d}" "${HOME}/.config/orrery/local"
  for ca in lab root; do
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 30 -subj "/CN=${ca} CA" -addext basicConstraints=critical,CA:TRUE \
      -keyout "${d}/${ca}.key" -out "${d}/${ca}.crt" 2>/dev/null
    openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=leaf -keyout /dev/null -out "${d}/csr" 2>/dev/null
    openssl x509 -req -in "${d}/csr" -CA "${d}/${ca}.crt" -CAkey "${d}/${ca}.key" -set_serial 1 -days 3 -out "${d}/${ca}.leaf" 2>/dev/null
  done
  cp "${d}/root.crt" "${HOME}/.config/orrery/local/openbao-ca-root.crt"
  export STUB_CA_FILE="${d}/lab.crt" STUB_LEAF_FILE="${d}/lab.leaf"
  PKI="${d}"
}

@test "the export says how many certificates it wrote, and whose" {
  run "${ROOT}/scripts/ca.sh" export
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"wrote 1 CA certificate (made-up lab CA) to ${OUT}"* ]]
  two_cas
  run "${ROOT}/scripts/ca.sh" export
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"wrote 2 CA certificates (lab CA; root CA) to ${OUT}"* ]]
}

@test "the export holds both CAs as long as the lab CA signs a certificate in use" {
  two_cas
  run "${ROOT}/scripts/ca.sh" export
  [ "${status}" -eq 0 ]
  [ "$(cat "${OUT}")" = "$(cat "${PKI}/lab.crt" "${PKI}/root.crt")" ]
  # one of two is enough, whatever the order
  STUB_CERTIFICATES='gateway-system orrery-gateway-tls\napp not-made-yet' STUB_LEAF_FILE="${PKI}/root.leaf" run "${ROOT}/scripts/ca.sh" export
  [ "${status}" -eq 0 ]
  [ "$(grep -c BEGIN "${OUT}")" = 2 ]
}

@test "the export leaves the lab CA out when it signs only OpenBao's own certificate, and takes it in again after the way back" {
  two_cas
  STUB_LEAF_FILE="${PKI}/root.leaf" run "${ROOT}/scripts/ca.sh" export
  [ "${status}" -eq 0 ]
  [ "$(cat "${OUT}")" = "$(cat "${PKI}/root.crt")" ]
  [[ "${output}" == *"lab CA is left out"*"wrote 1 CA certificate (root CA)"* ]]
  run "${ROOT}/scripts/ca.sh" export
  [ "${status}" -eq 0 ]
  [ "$(grep -c BEGIN "${OUT}")" = 2 ]
}

@test "on the way back the export takes the lab CA in before it signs: the issuer orrery-ca names it" {
  two_cas
  STUB_LEAF_FILE="${PKI}/root.leaf" STUB_ISSUER_CA=orrery-ca run "${ROOT}/scripts/ca.sh" export
  [ "${status}" -eq 0 ]
  [ "$(grep -c BEGIN "${OUT}")" = 2 ]
}

@test "the export keeps both CAs while the Gateway's certificate does not exist, and the old file when the Certificates cannot be listed" {
  two_cas
  unset STUB_LEAF_FILE
  run "${ROOT}/scripts/ca.sh" export
  [ "${status}" -eq 0 ]
  [ "$(grep -c BEGIN "${OUT}")" = 2 ]
  echo old >"${OUT}"
  STUB_CERTIFICATES_FAIL=1 run "${ROOT}/scripts/ca.sh" export
  [ "${status}" -ne 0 ]
  [ "$(cat "${OUT}")" = old ]
}

@test "export refuses a root certificate file that holds a private key, and writes nothing" {
  two_cas
  cat "${PKI}/root.crt" - >"${HOME}/.config/orrery/local/openbao-ca-root.crt" < <(printf -- '-----%s PRIVATE KEY-----\n' BEGIN; echo ZmFrZQ==; printf -- '-----%s PRIVATE KEY-----\n' END)
  run "${ROOT}/scripts/ca.sh" export
  [ "${status}" -ne 0 ]
  [ ! -e "${OUT}" ]
  rm "${HOME}/.config/orrery/local/openbao-ca-root.crt"
  echo rubbish >"${HOME}/.config/orrery/local/openbao-ca-root.crt"
  run "${ROOT}/scripts/ca.sh" export
  [ "${status}" -ne 0 ]
  [ ! -e "${OUT}" ]
}
