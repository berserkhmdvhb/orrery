#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# scripts/probe.sh run --duration-seconds N: five requests a second through the Gateway, a ✓ or ✗ line per second, a result line, exit 1 on any failure.
# A curl stub in a per-test bin answers from STUB_CODES (one code per call, 200 once the list runs out) or, with STUB_UNREACHABLE=1, as an
# unreachable Gateway does: it prints 000 and exits 7. STUB_RCS (one curl exit code per call, 0 once the list runs out) makes a call print 000
# and exit with that code when it is not 0.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  cat > "${BATS_TEST_TMPDIR}/bin/curl" <<'EOS'
#!/bin/bash
printf 'curl %s\n' "$*" >> "$BATS_TEST_TMPDIR/calls"
n=$(wc -l < "$BATS_TEST_TMPDIR/calls")
if [ -n "${STUB_UNREACHABLE:-}" ]; then printf 000; exit 7; fi
read -r -a rcs <<< "${STUB_RCS:-}"
if [ "${rcs[n - 1]:-0}" != 0 ]; then printf 000; exit "${rcs[n - 1]}"; fi
read -r -a codes <<< "${STUB_CODES:-}"
printf '%s' "${codes[n - 1]:-200}"
EOS
  chmod +x "${BATS_TEST_TMPDIR}/bin/curl"
  export PATH="${BATS_TEST_TMPDIR}/bin:${ROOT}/.tools/bin:${PATH}"
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.local/state/orrery/local"
  : > "${HOME}/.local/state/orrery/local/orrery-ca.crt"
  : > "${BATS_TEST_TMPDIR}/calls"
  export NO_COLOR=1
  unset CI GITHUB_ACTIONS PROBE_ADDR PROBE_HOST PROBE_CACERT
}

@test "all 200s give a ✓ line and exit 0" {
  run "${ROOT}/scripts/probe.sh" run --duration-seconds 2
  [ "${status}" -eq 0 ]
  [ "$(grep -c '^✓ [0-9:]* 5/5$' <<< "${output}")" -eq 2 ]
  [[ "${output}" != *"✗"* ]]
  [ "$(wc -l < "${BATS_TEST_TMPDIR}/calls")" -eq 10 ]
  [[ "${output}" == *"10 requests, 0 failed"* ]]
}

@test "one 503 gives a ✗ line and exit 1, with the count in the result line" {
  STUB_CODES="200 200 503 200 200" run "${ROOT}/scripts/probe.sh" run --duration-seconds 1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ "*" 4/5 (503 ×1)"* ]]
  [[ "${output}" == *"5 requests, 1 failed"* ]]
  [[ "${output}" == *"503 ×1"* ]]
  [[ "${output}" == *"longest failed run 1 s"* ]]
}

@test "an unreachable Gateway gives ✗ and 000, not silence" {
  STUB_UNREACHABLE=1 run "${ROOT}/scripts/probe.sh" run --duration-seconds 1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ "*" 0/5 (000 ×5: curl 7 ×5)"* ]]
  [[ "${output}" == *"5 requests, 5 failed"* ]]
}

@test "a failed second shows curl's exit code for each 000: 7 connect failed, 28 timeout" {
  STUB_RCS="7 28 28 0 0" run "${ROOT}/scripts/probe.sh" run --duration-seconds 1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ "*" 2/5 (000 ×3: curl 7 ×1, curl 28 ×2)"* ]]
}

@test "the exit code is shown for a 000 only, beside the other codes" {
  STUB_RCS="0 52" STUB_CODES="503" run "${ROOT}/scripts/probe.sh" run --duration-seconds 1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ "*" 3/5 (000 ×1, 503 ×1: curl 52 ×1)"* ]]
}

@test "a 429 counts as a failure and is shown" {
  STUB_CODES="429" run "${ROOT}/scripts/probe.sh" run --duration-seconds 1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"(429 ×1)"* ]]
}

@test "the longest run of failed seconds is the window" {
  STUB_CODES="200 200 200 200 200 503 200 200 200 200 503 200 200 200 200 503 200 200 200 200 200 200 200 200 200" run "${ROOT}/scripts/probe.sh" run --duration-seconds 5
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"longest failed run 3 s"* ]]
}

@test "requests alternate /api/v1/health and /, through --resolve, the CA and a 1 s timeout" {
  run "${ROOT}/scripts/probe.sh" run --duration-seconds 1 --address 192.0.2.7 --host h.test
  [ "${status}" -eq 0 ]
  c="${BATS_TEST_TMPDIR}/calls"
  grep -qF -- "--cacert ${HOME}/.local/state/orrery/local/orrery-ca.crt" "${c}"
  grep -qF -- "--resolve h.test:443:192.0.2.7" "${c}"
  grep -qF -- "--max-time 1" "${c}"
  [ "$(grep -c 'https://h.test/api/v1/health' "${c}")" -eq 3 ]
  [ "$(grep -c 'https://h.test/$' "${c}")" -eq 2 ]
}

@test "the address defaults to the Gateway manifest's first spec address" {
  run "${ROOT}/scripts/probe.sh" run --duration-seconds 1
  [ "${status}" -eq 0 ]
  want="$(yq 'select(.kind == "Gateway") | .spec.addresses[0].value' "${ROOT}/gitops/gateway/gateway.yaml")"
  [ -n "${want}" ]
  grep -qF -- "--resolve app.orrery.test:443:${want}" "${BATS_TEST_TMPDIR}/calls"
}

@test "a slow request never delays the next: 15 timeouts in 3 s, not 15 s" {
  cat > "${BATS_TEST_TMPDIR}/bin/curl" <<'EOS'
#!/bin/bash
printf 'curl %s\n' "$*" >> "$BATS_TEST_TMPDIR/calls"
sleep 1
printf 000
exit 28
EOS
  start=${EPOCHREALTIME/./}
  run "${ROOT}/scripts/probe.sh" run --duration-seconds 3
  elapsed=$((${EPOCHREALTIME/./} - start))
  [ "${status}" -eq 1 ]
  [ "${elapsed}" -lt 6000000 ]
  [ "$(wc -l < "${BATS_TEST_TMPDIR}/calls")" -eq 15 ]
  [ "$(grep -c '^✗ [0-9:]* 0/5 (000 ×5: curl 28 ×5)$' <<< "${output}")" -eq 3 ]
  [[ "${output}" == *"longest failed run 3 s"* ]]
  [[ "${output}" == *"first failed "*", last failed "* ]]
}

@test "a 2 s outage in real time is a window of 2 or 3 s, never 1" {
  cat > "${BATS_TEST_TMPDIR}/bin/curl" <<'EOS'
#!/bin/bash
printf 'curl %s\n' "$*" >> "$BATS_TEST_TMPDIR/calls"
now=${EPOCHREALTIME/./}
[ -e "$BATS_TEST_TMPDIR/t0" ] || printf '%s' "$now" > "$BATS_TEST_TMPDIR/t0"
el=$((now - $(cat "$BATS_TEST_TMPDIR/t0")))
if [ "$el" -ge 2000000 ] && [ "$el" -lt 4000000 ]; then sleep 1; printf 503; else printf 200; fi
EOS
  run "${ROOT}/scripts/probe.sh" run --duration-seconds 7
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"longest failed run 2 s"* || "${output}" == *"longest failed run 3 s"* ]]
}

@test "a missing CA file dies and says run make ca-export" {
  rm "${HOME}/.local/state/orrery/local/orrery-ca.crt"
  run "${ROOT}/scripts/probe.sh" run --duration-seconds 1
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"make ca-export"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "--duration-seconds must be a positive integer" {
  for bad in 0 -1 abc 1.5 ''; do
    run "${ROOT}/scripts/probe.sh" run --duration-seconds "${bad}"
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

# ORRERY_ENV=ovh: the Gateway is behind the load balancer; its address is api_address in the state dir's endpoints.json (203.0.113.x is documentation space).
ovh_state() {
  export ORRERY_ENV=ovh
  mkdir -p "${HOME}/.local/state/orrery/ovh"
  : > "${HOME}/.local/state/orrery/ovh/orrery-ca.crt"
  printf '{"api_address": "203.0.113.9", "nodes": {"orrery-cp1": {"talos_port": 50001, "private_mac": "fa:16:3e:00:00:01"}}}\n' > "${HOME}/.local/state/orrery/ovh/endpoints.json"
}

@test "ovh: the probe targets api_address from endpoints.json on 443 with the local environment's host name, and never prints the address" {
  ovh_state
  run "${ROOT}/scripts/probe.sh" run --duration-seconds 1
  [ "${status}" -eq 0 ]
  c="${BATS_TEST_TMPDIR}/calls"
  grep -qF -- "--resolve app.orrery.test:443:203.0.113.9" "${c}"
  grep -qF -- "--cacert ${HOME}/.local/state/orrery/ovh/orrery-ca.crt" "${c}"
  grep -qF -- "https://app.orrery.test/api/v1/health" "${c}"
  [[ "${output}" != *203.0.113* ]]
}

@test "ovh: --address still wins over the state dir" {
  ovh_state
  run "${ROOT}/scripts/probe.sh" run --duration-seconds 1 --address 203.0.113.77
  [ "${status}" -eq 0 ]
  grep -qF -- "--resolve app.orrery.test:443:203.0.113.77" "${BATS_TEST_TMPDIR}/calls"
}

@test "ovh: a missing endpoints.json or an empty api_address fails without printing an address" {
  ovh_state
  printf '{"api_address": "", "nodes": {}}\n' > "${HOME}/.local/state/orrery/ovh/endpoints.json"
  run "${ROOT}/scripts/probe.sh" run --duration-seconds 1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *api_address* ]]
  rm "${HOME}/.local/state/orrery/ovh/endpoints.json"
  run "${ROOT}/scripts/probe.sh" run --duration-seconds 1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *endpoints.json* ]]
}

@test "curl exit 60 ends with one hint to run make ca-export, not one per request" {
  STUB_RCS="60 60 60 60 60 60 60 60 60 60" run "${ROOT}/scripts/probe.sh" run --duration-seconds 2
  [ "${status}" -eq 1 ]
  [ "$(grep -c 'run make ca-export' <<< "${output}")" -eq 1 ]
  [[ "${output}" == *"the CA file does not match the cluster's CA (curl 60): run make ca-export"* ]]
}

@test "no hint without a curl 60" {
  STUB_RCS="7 28 0 0 0" run "${ROOT}/scripts/probe.sh" run --duration-seconds 1
  [ "${status}" -eq 1 ]
  [[ "${output}" != *"make ca-export"* ]]
}

# --- the old forms, until 2027-01-15 (hardening task 10c3): each works and prints its ⚠ once ---------------------------------------------

@test "the old positional SECONDS still works, with the ⚠ once" {
  unset ORRERY_RENAMES_WARNED
  run --separate-stderr "${ROOT}/scripts/probe.sh" run 1
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"5 requests, 0 failed"* ]]
  [ "$(grep -cF '⚠ run SECONDS is now run --duration-seconds SECONDS; run SECONDS stops working on 2027-01-15' <<< "${stderr}")" -eq 1 ]
}

@test "the old PROBE_HOST, PROBE_ADDR and PROBE_CACERT still work as --host, --address and --ca-cert-file, each with the ⚠ once" {
  unset ORRERY_RENAMES_WARNED
  cp "${HOME}/.local/state/orrery/local/orrery-ca.crt" "${BATS_TEST_TMPDIR}/ca.crt"
  PROBE_ADDR=192.0.2.7 PROBE_HOST=h.test PROBE_CACERT="${BATS_TEST_TMPDIR}/ca.crt" run --separate-stderr "${ROOT}/scripts/probe.sh" run --duration-seconds 1
  [ "${status}" -eq 0 ]
  grep -qF -- "--resolve h.test:443:192.0.2.7" "${BATS_TEST_TMPDIR}/calls"
  grep -qF -- "--cacert ${BATS_TEST_TMPDIR}/ca.crt" "${BATS_TEST_TMPDIR}/calls"
  for v in PROBE_HOST:--host PROBE_ADDR:--address PROBE_CACERT:--ca-cert-file; do
    [ "$(grep -cF "⚠ ${v%%:*} is now " <<< "${stderr}")" -eq 1 ]
  done
}

@test "an old PROBE_HOST and a different --host stop the run: exit 2, one ✗ line naming both" {
  PROBE_HOST=a.test run --separate-stderr "${ROOT}/scripts/probe.sh" run --duration-seconds 1 --host b.test
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"PROBE_HOST and --host are both set, to different values; set only --host"* ]]
}

@test "run without --duration-seconds names the make variable too" {
  run -2 --separate-stderr "${ROOT}/scripts/probe.sh" run
  [[ "${stderr}" == *"run needs --duration-seconds N (with make: DURATION_SECONDS=N)"* ]]
}
