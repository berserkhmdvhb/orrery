# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0

# scripts/ovh-allowlist-check.sh with tofu and the connect step stubbed. The stub connect answers (refused, exit 1) unless the last
# `tofu ovh plan` carried the TEST-NET owner list, when it sits silent (exit 124, as `timeout` does). The floating IP is 198.51.100.9
# here; it must never appear in the output.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES
  # no waiting between tries, and no retry window unless a test sets one
  export ORRERY_ALLOWLIST_PAUSE_SECONDS=0 ORRERY_ALLOWLIST_SETTLE_SECONDS=0 ORRERY_ALLOWLIST_RESTORE_PAUSE_SECONDS=0
  export ORRERY_ENV=ovh
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.config/orrery" "${HOME}/.local/state/orrery/local"
  printf 'fixture-pass\n' > "${HOME}/.config/orrery/state-passphrase"
  chmod 600 "${HOME}/.config/orrery/state-passphrase"
  export ORRERY_OVH_OPENSTACK_ENV_FILE="${BATS_TEST_TMPDIR}/ovh-openstack.env" ORRERY_OVH_ENV_FILE="${BATS_TEST_TMPDIR}/ovh.env"
  cat > "${ORRERY_OVH_OPENSTACK_ENV_FILE}" <<'EOS'
OS_AUTH_URL=https://auth.example.invalid/v3
OS_IDENTITY_API_VERSION=3
OS_USER_DOMAIN_NAME=Default
OS_PROJECT_DOMAIN_NAME=Default
OS_PROJECT_ID=abc123
OS_USERNAME=user-1
OS_PASSWORD=s3cr3t-pw-VALUE
OS_REGION_NAME=GRA11
EOS
  printf 'OWNER_CIDRS=192.0.2.7/32,198.51.100.0/24\n' > "${ORRERY_OVH_ENV_FILE}"
  chmod 600 "${ORRERY_OVH_OPENSTACK_ENV_FILE}" "${ORRERY_OVH_ENV_FILE}"
  printf '#!/bin/bash\necho preflight >> "$BATS_TEST_TMPDIR/calls"\n' > "${BATS_TEST_TMPDIR}/preflight"
  # the connect stub: argv is HOST PORT; it records the port only
  cat > "${BATS_TEST_TMPDIR}/connect" <<'EOS'
#!/bin/bash
echo "connect $2" >> "$BATS_TEST_TMPDIR/calls"
# STUB_SILENT_PORT: this port never answers; STUB_OPEN_PORT: this port answers even under the TEST-NET list
[ "$2" != "${STUB_SILENT_PORT:-}" ] || exit 124
# STUB_SILENT_FIRST=PORT:N: that port is silent for its first N connects, then answers
if [ "$2" = "${STUB_SILENT_FIRST%%:*}" ] && ! grep -q 192.0.2.1/32 "$BATS_TEST_TMPDIR/applied-owner"; then
  echo x >> "$BATS_TEST_TMPDIR/silentfirst"
  [ "$(wc -l < "$BATS_TEST_TMPDIR/silentfirst")" -gt "${STUB_SILENT_FIRST##*:}" ] || exit 124
  echo "bash: /dev/tcp/$1/$2: Connection refused" >&2
  exit 1
fi
[ "$2" != "${STUB_OPEN_PORT:-}" ] || { echo "bash: /dev/tcp/$1/$2: Connection refused" >&2; exit 1; }
last=$(cat "$BATS_TEST_TMPDIR/applied-owner" 2>/dev/null || true)
# STUB_ERR_MSG: stderr text with exit 1 (as bash prints it, with the address); STUB_ERR_PHASE: testnet or plain (default: both)
if [ -n "${STUB_ERR_MSG:-}" ]; then
  case "$last" in *192.0.2.1/32*) ph=testnet ;; *) ph=plain ;; esac
  if [ -z "${STUB_ERR_PHASE:-}" ] || [ "$STUB_ERR_PHASE" = "$ph" ]; then
    echo "bash: connect: $STUB_ERR_MSG: /dev/tcp/$1/$2" >&2
    echo "bash: /dev/tcp/$1/$2: $STUB_ERR_MSG" >&2
    exit 1
  fi
fi
case "$last" in *192.0.2.1/32*) exit 124 ;; esac
echo "bash: /dev/tcp/$1/$2: Connection refused" >&2
exit "${STUB_ANSWER_CODE:-1}"
EOS
  chmod +x "${BATS_TEST_TMPDIR}/preflight" "${BATS_TEST_TMPDIR}/connect"
  export ORRERY_PREFLIGHT_FILE="${BATS_TEST_TMPDIR}/preflight" ORRERY_ALLOWLIST_CONNECT="${BATS_TEST_TMPDIR}/connect"
  export STUB_API_JSON='"198.51.100.9"'
  export STUB_PLAN_JSON='{"resource_changes":[{"address":"openstack_lb_listener_v2.this[\"80\"]","type":"openstack_lb_listener_v2","change":{"actions":["update"]}}]}'
  : > "${BATS_TEST_TMPDIR}/calls"
}

calls() { cat "${BATS_TEST_TMPDIR}/calls"; }
absent() { if grep -qE "$1" "${BATS_TEST_TMPDIR}/calls"; then echo "unexpected call: $1"; return 1; fi; }
# line_of PATTERN: the line number of the last call matching it (0 when none)
line_of() { grep -nE "$1" "${BATS_TEST_TMPDIR}/calls" | tail -n 1 | cut -d: -f1 || true; }

@test "ovh-allowlist-check: ports answer, time out under TEST-NET, answer again: passes, and restores the real addresses" {
  ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 0 ]
  # 6 ports in each of 3 phases
  [ "$(calls | grep -c '^connect ')" = 18 ]
  for p in 6443 80 443 50001 50002 50003; do [ "$(calls | grep -c "^connect ${p}\$")" = 3 ]; done
  [ "$(grep -c '✓' <<<"${output}")" -ge 18 ]
  # the preflight first, then every plan is listeners-only apart from the first one, all with servers_enabled=false
  [ "$(line_of '^preflight')" -lt "$(line_of '/ovh plan ')" ]
  # (the verify plans, one after each apply, are counted in the test below)
  [ "$(calls | grep '/ovh plan ' | grep -vc '/verify')" = 3 ]
  [ "$(calls | grep '/ovh plan ' | grep -v '/verify' | grep -c 'servers_enabled=false')" = 3 ]
  [ "$(calls | grep '/ovh plan ' | grep -v '/verify' | grep -c '192.0.2.1/32')" = 1 ]
  [ "$(calls | grep -c '/ovh apply ')" = 3 ]
  # the last plan is the one that restores the real list: it has no TEST-NET variable
  [ "$(line_of '/ovh plan ')" -gt "$(line_of '/ovh plan .*192.0.2.1/32')" ]
  [ "$(calls | grep '/ovh plan ' | tail -n 1 | grep -c '192.0.2.1')" = 0 ]
  grep -q 'image_id=unchanged-placeholder$' "${BATS_TEST_TMPDIR}/ovh-tfenv"
  absent 'image'
  [[ "${output}" != *"198.51.100.9"* && "${output}" != *"192.0.2.7"* && "${output}" != *"s3cr3t"* ]]
}

@test "ovh-allowlist-check: each apply is followed by a verify plan with that plan's arguments; a listener step with no change has none" {
  ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 0 ]
  [ "$(calls | grep -c '/ovh plan .*-out=.*/verify')" = 3 ]
  [ "$(calls | grep '/ovh plan .*-out=.*/verify' | grep -c 'servers_enabled=false')" = 3 ]
  [ "$(calls | grep -c '/ovh plan .*-out=.*/verify.*192.0.2.1/32')" = 1 ]
  export STUB_PLAN_JSON='{"resource_changes":[]}'
  : > "${BATS_TEST_TMPDIR}/calls"
  ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "$(calls | grep -c '/ovh plan .*-out=.*/verify')" = 1 ] # phase 1 only: the two listener steps had nothing to apply
}

@test "ovh-allowlist-check: a port that answers under 192.0.2.1/32 exits 1 with the message, after restoring the real addresses" {
  STUB_OPEN_PORT=50002 ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"OVHcloud does not enforce the load balancer's allow-list: do not create servers."* ]]
  # the restore ran: a plan and an apply after the TEST-NET apply, with the real list
  [ "$(calls | grep -c '/ovh apply ')" = 3 ]
  [ "$(line_of '/ovh plan ')" -gt "$(line_of '/ovh plan .*192.0.2.1/32')" ]
  [ "$(line_of '/ovh apply ')" -gt "$(line_of '/ovh plan .*192.0.2.1/32')" ]
  [[ "${output}" != *"198.51.100.9"* && "${output}" != *"192.0.2.7"* ]]
}

@test "ovh-allowlist-check: a port silent before the TEST-NET step fails, and never starts phase 3" {
  STUB_SILENT_PORT=443 ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 1 ]
  absent '192.0.2.1'
  [ "$(calls | grep -c '/ovh apply ')" = 1 ]
  [[ "${output}" == *"443"* ]]
}

@test "ovh-allowlist-check: a port silent for its first connects is retried in phase 2 until it answers" {
  STUB_SILENT_FIRST=6443:2 ORRERY_ALLOWLIST_SETTLE_SECONDS=30 ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"port 6443 answers (after"* ]]
}

@test "ovh-allowlist-check: a port that never answers fails phase 2 at the deadline, and never starts phase 3" {
  STUB_SILENT_PORT=443 ORRERY_ALLOWLIST_SETTLE_SECONDS=1 ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"port 443 stayed silent until the 1 s deadline"* ]]
  absent '192.0.2.1'
}

@test "ovh-allowlist-check: phase 3 is single-shot: one connect per port, even with a long settle time" {
  STUB_OPEN_PORT=50002 ORRERY_ALLOWLIST_SETTLE_SECONDS=30 ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"does not enforce"* ]]
  # phase 2 and phase 3: one connect each
  [ "$(calls | grep -c '^connect 50002$')" = 2 ]
  [ "$(calls | grep -c '^connect ')" = 12 ]
}

@test "ovh-allowlist-check: a non-integer ORRERY_ALLOWLIST_SETTLE_SECONDS or PAUSE is a usage error, with no tofu call" {
  ORRERY_ALLOWLIST_SETTLE_SECONDS=abc ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 2 ]
  ORRERY_ALLOWLIST_PAUSE_SECONDS=-1 ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 2 ]
  absent '/ovh '
}

@test "ovh-allowlist-check: after the deadline each remaining port still gets one try" {
  cat > "${BATS_TEST_TMPDIR}/connect" <<'EOS'
#!/bin/bash
echo "connect $2" >> "$BATS_TEST_TMPDIR/calls"
case "$2" in 6443|80) exit 124 ;; esac
echo "bash: /dev/tcp/$1/$2: Connection refused" >&2
exit 1
EOS
  ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"port 6443 stayed silent until the 0 s deadline (1 try)"* ]]
  [[ "${output}" == *"port 80 stayed silent until the 0 s deadline (1 try)"* ]]
  [ "$(calls | grep -c '^connect 443$')" = 1 ]
}

@test "ovh-allowlist-check: a failure in phase 3 (the TEST-NET apply) still restores the real addresses" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs" # a retried command fails here on purpose: no real pauses
  STUB_FAIL_ARGS='plan .*192.0.2.1/32' ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -ne 0 ]
  [ "$(line_of '/ovh plan ')" -gt "$(line_of '/ovh plan .*192.0.2.1/32')" ]
  [ "$(calls | grep '/ovh plan ' | tail -n 1 | grep -c '192.0.2.1')" = 0 ]
  [ "$(calls | grep -c '/ovh apply ')" = 2 ]
}

@test "ovh-allowlist-check: Connection refused on stderr is answered, and no line shows the address" {
  STUB_ERR_MSG="Connection refused" ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  # refused under the real list; under TEST-NET the stub is refused too, so phase 3 fails as "does not enforce"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"does not enforce"* && "${output}" != *"198.51.100.9"* ]]
  STUB_ERR_MSG="Connection refused" STUB_ERR_PHASE=plain ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"198.51.100.9"* ]]
}

@test "ovh-allowlist-check: no route in phase 2 is a reason-only fail, and phase 3 never starts" {
  STUB_ERR_MSG="No route to host" ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"could not test port 6443 from this computer (no-route)"* ]]
  [[ "${output}" != *"198.51.100.9"* ]]
  absent '192.0.2.1'
  [ "$(calls | grep -c '/ovh apply ')" = 1 ]
}

@test "ovh-allowlist-check: unreachable in phase 3 is a reason-only fail, not 'does not enforce', and the real addresses are restored" {
  STUB_ERR_MSG="Network is unreachable" STUB_ERR_PHASE=testnet ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"could not test port 50001 from this computer (unreachable)"* ]]
  [[ "${output}" != *"does not enforce"* && "${output}" != *"198.51.100.9"* ]]
  [ "$(calls | grep -c '/ovh apply ')" = 3 ]
  [ "$(calls | grep '/ovh plan ' | tail -n 1 | grep -c '192.0.2.1')" = 0 ]
}

@test "ovh-allowlist-check: under TEST-NET, one port that answers is 'does not enforce' even when others could not be tested" {
  STUB_OPEN_PORT=50002 STUB_ERR_MSG="Network is unreachable" STUB_ERR_PHASE=testnet ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"phase 3: port 50002 answered"* ]]
  [[ "${output}" == *"could not test port 50001 from this computer (unreachable)"* ]]
  [[ "${output}" == *"OVHcloud does not enforce the load balancer's allow-list: do not create servers."* ]]
  [[ "${output}" != *"phase 3 is not proven"* && "${output}" != *"198.51.100.9"* ]]
  [ "$(calls | grep -c '/ovh apply ')" = 3 ]
}

@test "ovh-allowlist-check: any other connect failure is the reason other" {
  STUB_ERR_MSG="Name or service not known" ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"(other)"* && "${output}" != *"198.51.100.9"* ]]
}

@test "ovh-allowlist-check: a port that stays silent after the restore fails" {
  # silent under the real list too, but only from the third phase: the stub answers the first six connects, then goes silent
  cat > "${BATS_TEST_TMPDIR}/connect" <<'EOS'
#!/bin/bash
echo "connect $2" >> "$BATS_TEST_TMPDIR/calls"
n=$(grep -c '^connect ' "$BATS_TEST_TMPDIR/calls")
[ "$n" -le 12 ] && [ "$n" -gt 6 ] && exit 124
[ "$n" -gt 12 ] && [ "$2" = 6443 ] && exit 124
echo "bash: /dev/tcp/$1/$2: Connection refused" >&2
exit 1
EOS
  ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"6443"* ]]
  [[ "${output}" != *"198.51.100.9"* ]]
}

@test "ovh-allowlist-check: a refused connection and a connected one both count as answered" {
  STUB_ANSWER_CODE=0 ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 0 ]
  STUB_ANSWER_CODE=7 ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 0 ]
}

@test "ovh-allowlist-check: phase 1 refuses a plan that deletes anything (servers_enabled=false would remove the servers)" {
  STUB_PLAN_JSON='{"resource_changes":[{"address":"openstack_compute_instance_v2.this[\"orrery-ovh-cp1\"]","type":"openstack_compute_instance_v2","change":{"actions":["delete"]}}]}' ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *'openstack_compute_instance_v2.this["orrery-ovh-cp1"]'* ]]
  absent ' apply'
  absent '^connect '
}

@test "ovh-allowlist-check: no connection and no change without a confirmation" {
  run "${ROOT}/scripts/ovh-allowlist-check.sh" < /dev/null
  [ "${status}" -ne 0 ]
  absent ' apply'
  absent '^connect '
}

@test "ovh-allowlist-check: only under ORRERY_ENV=ovh, and not in CI" {
  ORRERY_ENV=local run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -ne 0 ]
  CI=true run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 2 ]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "ovh-allowlist-check: the default connect is a 5 s timeout around /dev/tcp, and 124 alone means silent" {
  grep -q "timeout 5 bash -c 'exec 3<>/dev/tcp/" "${ROOT}/scripts/ovh-allowlist-check.sh"
  grep -q 'ORRERY_ALLOWLIST_CONNECT' "${ROOT}/scripts/ovh-allowlist-check.sh"
  grep -q '124' "${ROOT}/scripts/ovh-allowlist-check.sh"
}

@test "ovh-allowlist-check -h prints the usage" {
  run "${ROOT}/scripts/ovh-allowlist-check.sh" -h
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Usage"* && "${output}" == *"ORRERY_ALLOWLIST_CONNECT"* ]]
}

@test "ovh-allowlist-check: the TEST-NET value goes through an owner file for plan and apply, never a -var" {
  ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"Mismatch"* ]]
  absent '-var owner_cidrs'
  [[ "${output}" == *"phase 3: all 6 listeners hold only 192.0.2.1/32"* ]]
  [[ "${output}" == *"phase 4: no listener holds only 192.0.2.1/32"* ]]
}

@test "ovh-allowlist-check: a failed phase 3 apply is 'not proven', never 'does not enforce', and restores" {
  STUB_FAIL_APPLY=2 ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"phase 3 is not proven"* && "${output}" != *"does not enforce"* ]]
  [ "$(calls | grep -c '^connect ')" = 6 ]
  # the restore ran: a third plan and apply, with the real list
  [ "$(calls | grep '/ovh plan ' | grep -vc '/verify')" = 3 ]
  [ "$(calls | grep '/ovh plan ' | tail -n 1 | grep -c '192.0.2.1')" = 0 ]
  [[ "${output}" != *"198.51.100.9"* && "${output}" != *"192.0.2.7"* ]]
}

@test "ovh-allowlist-check: a listener that does not hold 192.0.2.1/32 after the apply is 'not proven', and no port is judged in phase 3" {
  STUB_LISTENER_REAL=443 ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"phase 3 is not proven: listener 443 does not hold 192.0.2.1/32 after the apply"* ]]
  [[ "${output}" != *"does not enforce"* && "${output}" != *"phase 3: port"* ]]
  [ "$(calls | grep -c '^connect ')" = 6 ]
  [ "$(calls | grep -c '/ovh apply ')" = 3 ]
  [[ "${output}" != *"198.51.100.9"* && "${output}" != *"192.0.2.7"* ]]
}

@test "ovh-allowlist-check: a restore that fails once is retried, and the run passes" {
  STUB_FAIL_RESTORE=1 ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"restore try 1 of 3 failed"* && "${output}" != *"restore try 2 of 3 failed"* ]]
  [[ "${output}" != *"198.51.100.9"* && "${output}" != *"192.0.2.7"* ]]
}

@test "ovh-allowlist-check: a restore that fails 3 times is 'phase 4 is not proven'" {
  STUB_FAIL_RESTORE=3 ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"restore try 1 of 3 failed"* && "${output}" == *"restore try 2 of 3 failed"* ]]
  [[ "${output}" == *"phase 4 is not proven"* ]]
}

@test "ovh-allowlist-check: the TEST-NET apply is not retried" {
  STUB_FAIL_APPLY=2 ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"phase 3 is not proven"* && "${output}" != *"restore try"* ]]
  [ "$(calls | grep -c '/ovh plan .*192.0.2.1/32')" = 1 ]
}

@test "ovh-allowlist-check: ORRERY_ALLOWLIST_RESTORE_TRIES=0 or abc, or a bad RESTORE_PAUSE, is a usage error, with no tofu call" {
  ORRERY_ALLOWLIST_RESTORE_TRIES=0 ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 2 ]
  ORRERY_ALLOWLIST_RESTORE_TRIES=abc ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 2 ]
  ORRERY_ALLOWLIST_RESTORE_PAUSE_SECONDS=-1 ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 2 ]
  absent '/ovh '
}

@test "ovh-allowlist-check: the old ORRERY_ALLOWLIST_SETTLE still works as ORRERY_ALLOWLIST_SETTLE_SECONDS, with the ⚠ once" {
  unset ORRERY_ALLOWLIST_SETTLE_SECONDS
  ORRERY_ALLOWLIST_SETTLE=abc ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"ORRERY_ALLOWLIST_SETTLE_SECONDS must be a non-negative integer"* ]]
  [ "$(grep -cF '⚠ ORRERY_ALLOWLIST_SETTLE is now ORRERY_ALLOWLIST_SETTLE_SECONDS; ORRERY_ALLOWLIST_SETTLE stops working on 2027-01-15' <<<"${output}")" -eq 1 ]
}

@test "ovh-allowlist-check: the old ORRERY_ALLOWLIST_PAUSE still works as ORRERY_ALLOWLIST_PAUSE_SECONDS, with the ⚠ once" {
  unset ORRERY_ALLOWLIST_PAUSE_SECONDS
  ORRERY_ALLOWLIST_PAUSE=-1 ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"ORRERY_ALLOWLIST_PAUSE_SECONDS must be a non-negative integer"* ]]
  [ "$(grep -cF '⚠ ORRERY_ALLOWLIST_PAUSE is now ORRERY_ALLOWLIST_PAUSE_SECONDS; ORRERY_ALLOWLIST_PAUSE stops working on 2027-01-15' <<<"${output}")" -eq 1 ]
}

@test "ovh-allowlist-check: the old ORRERY_ALLOWLIST_RESTORE_PAUSE still works as ORRERY_ALLOWLIST_RESTORE_PAUSE_SECONDS, with the ⚠ once" {
  unset ORRERY_ALLOWLIST_RESTORE_PAUSE_SECONDS
  ORRERY_ALLOWLIST_RESTORE_PAUSE=-1 ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"ORRERY_ALLOWLIST_RESTORE_PAUSE_SECONDS must be a non-negative integer"* ]]
  [ "$(grep -cF '⚠ ORRERY_ALLOWLIST_RESTORE_PAUSE is now ORRERY_ALLOWLIST_RESTORE_PAUSE_SECONDS; ORRERY_ALLOWLIST_RESTORE_PAUSE stops working on 2027-01-15' <<<"${output}")" -eq 1 ]
}

@test "ovh-allowlist-check: the read-back finds the listeners whether the state names them api (before the move) or this" {
  STUB_LISTENER_NAME=api ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"not proven"* ]]
}

@test "ovh-allowlist-check: a plan of only moved resources (no-op with previous_address) is no change, not 'also changes'" {
  export STUB_PLAN_JSON='{"resource_changes":[{"address":"openstack_networking_network_v2.this","previous_address":"openstack_networking_network_v2.net","type":"openstack_networking_network_v2","change":{"actions":["no-op"]}},{"address":"openstack_lb_listener_v2.this[\"80\"]","previous_address":"openstack_lb_listener_v2.api[\"80\"]","type":"openstack_lb_listener_v2","change":{"actions":["no-op"]}}]}'
  # Every plan of the run is the moves-only one, so the stub state never gets the TEST-NET list and phase 3 cannot pass: only phases 1 and 2 are asserted.
  ORRERY_YES=1 run "${ROOT}/scripts/ovh-allowlist-check.sh"
  [[ "${output}" == *"==> phase 2"*"phase 2: port 50003 answers"* ]]
  [[ "${output}" != *"also changes"* && "${output}" != *"refus"* ]]
  [ "$(calls | grep -c '/ovh apply ')" -ge 1 ]
}
