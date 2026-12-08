#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# scripts/probe.sh run SECONDS: five requests a second through the Gateway, a ✓ or ✗ line per second, a result line, exit 1 on any failure.
# A curl stub in a per-test bin answers from STUB_CODES (one code per call, 200 once the list runs out) or, with STUB_UNREACHABLE=1, as an
# unreachable Gateway does: it prints 000 and exits 7.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  cat > "${BATS_TEST_TMPDIR}/bin/curl" <<'EOS'
#!/bin/bash
printf 'curl %s\n' "$*" >> "$BATS_TEST_TMPDIR/calls"
n=$(wc -l < "$BATS_TEST_TMPDIR/calls")
if [ -n "${STUB_UNREACHABLE:-}" ]; then printf 000; exit 7; fi
read -r -a codes <<< "${STUB_CODES:-}"
printf '%s' "${codes[n - 1]:-200}"
EOS
  chmod +x "${BATS_TEST_TMPDIR}/bin/curl"
  export PATH="${BATS_TEST_TMPDIR}/bin:${ROOT}/.tools/bin:${PATH}"
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.local/state/orrery"
  : > "${HOME}/.local/state/orrery/orrery-ca.crt"
  : > "${BATS_TEST_TMPDIR}/calls"
  export NO_COLOR=1
  unset CI GITHUB_ACTIONS PROBE_ADDR PROBE_HOST PROBE_CACERT
}

@test "all 200s give a ✓ line and exit 0" {
  run "${ROOT}/scripts/probe.sh" run 2
  [ "${status}" -eq 0 ]
  [ "$(grep -c '^✓ [0-9:]* 5/5$' <<< "${output}")" -eq 2 ]
  [[ "${output}" != *"✗"* ]]
  [ "$(wc -l < "${BATS_TEST_TMPDIR}/calls")" -eq 10 ]
  [[ "${output}" == *"10 requests, 0 failed"* ]]
}

@test "one 503 gives a ✗ line and exit 1, with the count in the result line" {
  STUB_CODES="200 200 503 200 200" run "${ROOT}/scripts/probe.sh" run 1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ "*" 4/5 (503 ×1)"* ]]
  [[ "${output}" == *"5 requests, 1 failed"* ]]
  [[ "${output}" == *"503 ×1"* ]]
  [[ "${output}" == *"longest failed run 1 s"* ]]
}

@test "an unreachable Gateway gives ✗ and 000, not silence" {
  STUB_UNREACHABLE=1 run "${ROOT}/scripts/probe.sh" run 1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ "*" 0/5 (000 ×5)"* ]]
  [[ "${output}" == *"5 requests, 5 failed"* ]]
}

@test "a 429 counts as a failure and is shown" {
  STUB_CODES="429" run "${ROOT}/scripts/probe.sh" run 1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"(429 ×1)"* ]]
}

@test "the longest run of failed seconds is the window" {
  STUB_CODES="200 200 200 200 200 503 200 200 200 200 503 200 200 200 200 503 200 200 200 200 200 200 200 200 200" run "${ROOT}/scripts/probe.sh" run 5
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"longest failed run 3 s"* ]]
}

@test "requests alternate /api/v1/health and /, through --resolve, the CA and a 1 s timeout" {
  PROBE_ADDR=192.0.2.7 PROBE_HOST=h.test run "${ROOT}/scripts/probe.sh" run 1
  [ "${status}" -eq 0 ]
  c="${BATS_TEST_TMPDIR}/calls"
  grep -qF -- "--cacert ${HOME}/.local/state/orrery/orrery-ca.crt" "${c}"
  grep -qF -- "--resolve h.test:443:192.0.2.7" "${c}"
  grep -qF -- "--max-time 1" "${c}"
  [ "$(grep -c 'https://h.test/api/v1/health' "${c}")" -eq 3 ]
  [ "$(grep -c 'https://h.test/$' "${c}")" -eq 2 ]
}

@test "the address defaults to the Gateway manifest's first spec address" {
  run "${ROOT}/scripts/probe.sh" run 1
  [ "${status}" -eq 0 ]
  want="$(yq 'select(.kind == "Gateway") | .spec.addresses[0].value' "${ROOT}/gitops/gateway/gateway.yaml")"
  [ -n "${want}" ]
  grep -qF -- "--resolve app.orrery.test:443:${want}" "${BATS_TEST_TMPDIR}/calls"
}

@test "five requests a second: one second takes about a second" {
  start=${EPOCHREALTIME/./}
  run "${ROOT}/scripts/probe.sh" run 1
  elapsed=$((${EPOCHREALTIME/./} - start))
  [ "${elapsed}" -ge 900000 ]
  [ "${elapsed}" -lt 1600000 ]
}

@test "a missing CA file dies and says run make ca-cert" {
  rm "${HOME}/.local/state/orrery/orrery-ca.crt"
  run "${ROOT}/scripts/probe.sh" run 1
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"make ca-cert"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "SECONDS must be a positive integer" {
  for bad in 0 -1 abc 1.5 ''; do
    run "${ROOT}/scripts/probe.sh" run "${bad}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"Usage:"* ]]
  done
  run "${ROOT}/scripts/probe.sh" run
  [ "${status}" -eq 2 ]
}

@test "-h prints the usage and exits 0" {
  run "${ROOT}/scripts/probe.sh" -h
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Usage:"* ]]
}
