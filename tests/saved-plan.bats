#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031,SC2089,SC2090 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0

# Hardening task 5: tofu.sh apply and destroy run from a saved plan with orrery's own confirm (no tofu prompt, no `yes |`), and the plan's
# summary shows addresses and counts, never a value. tofu is the stub of tests/stubs (STUB_PLAN_JSON is what `show -json` of a plan prints).

load lib/stub-path

SENTINEL="SENTINEL-PLANNED-VALUE-9c2e"

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  TOFU="${ROOT}/scripts/tofu.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES ORRERY_ENV ORRERY_NODES_FILE STUB_PLAN_JSON
  export HOME="${BATS_TEST_TMPDIR}/home" XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run"
  mkdir -p "${HOME}/.config/orrery" "${XDG_RUNTIME_DIR}"
  chmod 700 "${XDG_RUNTIME_DIR}"
  printf 'fixture-pass\n' > "${HOME}/.config/orrery/state-passphrase"
  chmod 600 "${HOME}/.config/orrery/state-passphrase"
  : > "${BATS_TEST_TMPDIR}/calls"
  # one of each kind of change, and a value the summary must never print
  PLAN="{\"resource_changes\":[
    {\"address\":\"libvirt_domain.this[\\\"cp1\\\"]\",\"type\":\"libvirt_domain\",\"change\":{\"actions\":[\"create\"],\"after\":{\"token\":\"${SENTINEL}\"}}},
    {\"address\":\"libvirt_volume.base\",\"type\":\"libvirt_volume\",\"change\":{\"actions\":[\"update\"],\"after\":{\"token\":\"${SENTINEL}\"}}},
    {\"address\":\"libvirt_pool.this\",\"type\":\"libvirt_pool\",\"change\":{\"actions\":[\"delete\",\"create\"],\"after\":{\"token\":\"${SENTINEL}\"}}},
    {\"address\":\"libvirt_network.old\",\"type\":\"libvirt_network\",\"change\":{\"actions\":[\"delete\"]}},
    {\"address\":\"libvirt_network.same\",\"type\":\"libvirt_network\",\"change\":{\"actions\":[\"no-op\"]}}]}"
  export PLAN
}

calls() { cat "${BATS_TEST_TMPDIR}/calls"; }
# on_tty CMD...: CMD with a terminal on stdin and stderr (script(1)); the answers come from this test's stdin.
on_tty() { script -qec "$(printf '%q ' "$@")" /dev/null; }

@test "tofu.sh apply with a saved plan file as the last argument passes it straight to tofu: no plan, no show, no question" {
  : > "${BATS_TEST_TMPDIR}/saved.plan"
  run "${TOFU}" machines apply "${BATS_TEST_TMPDIR}/saved.plan" < /dev/null
  [ "${status}" -eq 0 ]
  calls | grep -qF "machines apply ${BATS_TEST_TMPDIR}/saved.plan"
  run ! grep -E ' (plan|show) ' "${BATS_TEST_TMPDIR}/calls"
}

@test "the summary: one line per change with its sign and address, a count line, never a value; ORRERY_YES=1 applies without stdin" {
  STUB_PLAN_JSON="${PLAN}" ORRERY_YES=1 run "${TOFU}" machines apply < /dev/null
  echo "${output}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'+ create  libvirt_domain.this["cp1"]'* ]]
  [[ "${output}" == *"~ update  libvirt_volume.base"* ]]
  [[ "${output}" == *"-/+ replace  libvirt_pool.this"* ]]
  [[ "${output}" == *"- destroy  libvirt_network.old"* ]]
  [[ "${output}" != *"libvirt_network.same"* ]]
  [[ "${output}" == *"4 changes: 1 to create, 1 to update, 1 to destroy, 1 to replace"* ]]
  [[ "${output}" == *"apply these 4 changes to machines (local)?"* ]]
  [[ "${output}" != *"${SENTINEL}"* ]]
  calls | grep -q 'machines plan -input=false -no-color .*-out=.*/plan$'
  calls | grep -q 'machines apply .*/plan$'
}

@test "the plan's own text (which carries values) is never printed on success: only the apply's output shows" {
  STUB_SENTINEL=1 STUB_PLAN_JSON="${PLAN}" ORRERY_YES=1 run "${TOFU}" machines apply < /dev/null
  [ "${status}" -eq 0 ]
  # the stub prints it for init and for apply; a third copy would be the plan's text
  [ "$(grep -c 'remote_ip_prefix' <<<"${output}")" = 2 ]
}

@test "no changes: a check mark, no prompt, no apply (even with no terminal and no ORRERY_YES)" {
  run "${TOFU}" machines apply < /dev/null
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"No changes"* ]]
  [[ "${output}" != *"apply these"* ]]
  run ! grep -E ' apply ' "${BATS_TEST_TMPDIR}/calls"
}

@test "no terminal and no ORRERY_YES: exit 2 after the summary, nothing applied" {
  STUB_PLAN_JSON="${PLAN}" run "${TOFU}" machines apply < /dev/null
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"4 changes"* && "${output}" == *ORRERY_YES* ]]
  run ! grep -E ' apply ' "${BATS_TEST_TMPDIR}/calls"
}

@test "a stale plan: exit 1 with the message, once" {
  STUB_STALE=1 STUB_PLAN_JSON="${PLAN}" ORRERY_YES=1 run "${TOFU}" machines apply < /dev/null
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"the state changed since the plan; run the target again"* ]]
}

@test "a failing apply keeps its exit code; a failing plan prints its text and applies nothing" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs" # a retried command fails here on purpose: no real pauses
  STUB_FAIL_ARGS=' apply ' STUB_PLAN_JSON="${PLAN}" ORRERY_YES=1 run "${TOFU}" machines apply < /dev/null
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"tofu apply failed"* ]]
  : > "${BATS_TEST_TMPDIR}/calls"
  STUB_FAIL_ARGS=' plan ' ORRERY_YES=1 run "${TOFU}" machines apply < /dev/null
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"tofu plan failed"* ]]
  run ! grep -E ' apply ' "${BATS_TEST_TMPDIR}/calls"
}

@test "-var arguments reach the plan and not the apply; destroy plans with -destroy" {
  STUB_PLAN_JSON="${PLAN}" ORRERY_YES=1 run "${TOFU}" machines destroy -var a=b -var c=d < /dev/null
  [ "${status}" -eq 0 ]
  calls | grep -q 'machines plan -input=false -no-color -destroy -var a=b -var c=d -out='
  calls | grep -qE 'machines apply [^ ]*/plan$'
  run ! grep -E ' apply .*-var' "${BATS_TEST_TMPDIR}/calls"
}

@test "an interactive confirm on a terminal: type yes and it applies; anything else applies nothing" {
  STUB_PLAN_JSON="${PLAN}" run on_tty "${TOFU}" machines apply <<< "yes"
  [[ "${output}" == *"Type yes to continue"* ]]
  calls | grep -q 'machines apply '
  : > "${BATS_TEST_TMPDIR}/calls"
  STUB_PLAN_JSON="${PLAN}" run on_tty "${TOFU}" machines apply <<< "y"
  run ! grep -E ' apply ' "${BATS_TEST_TMPDIR}/calls"
}

# ovh_fixture: the credentials and the owner file (SENTINEL values); the ovh root's apply and destroy run through the output filter.
ovh_fixture() {
  export ORRERY_ENV=ovh STUB_SENTINEL=1
  mkdir -p "${HOME}/.local/state/orrery/ovh"
  cat > "${HOME}/.config/orrery/ovh-openstack.env" <<'EOS'
OS_AUTH_URL=https://SENTINEL-AUTH-HOST.invalid/v3
OS_IDENTITY_API_VERSION=3
OS_USER_DOMAIN_NAME=Default
OS_PROJECT_DOMAIN_NAME=Default
OS_PROJECT_ID=SENTINEL-PROJECT-ID
OS_USERNAME=SENTINEL-USER-NAME
OS_PASSWORD=SENTINEL-PASS-WORD
OS_REGION_NAME=GRA11
EOS
  printf 'OWNER_CIDRS=203.0.113.77/32,198.51.100.0/24\n' > "${HOME}/.config/orrery/ovh.env"
  chmod 600 "${HOME}"/.config/orrery/*.env
}

@test "ovh: an interactive apply or destroy asks orrery's own question once and never waits on a tofu prompt" {
  ovh_fixture
  for action in apply destroy; do
    : > "${BATS_TEST_TMPDIR}/calls"
    STUB_PLAN_JSON="${PLAN}" run on_tty "${TOFU}" ovh "${action}" <<< "yes"
    echo "${action}: ${output}"
    [ "$(grep -c 'Type yes to continue' <<<"${output}")" = 1 ]
    [[ "${output}" != *"Only 'yes' will be accepted"* && "${output}" != *"Enter a value"* ]]
    # tofu was given the saved plan and nothing that could make it ask
    calls | grep -qE 'ovh apply [^ ]*/plan$'
    run ! grep -E ' apply .*(-auto-approve|-input=true)' "${BATS_TEST_TMPDIR}/calls"
    [[ "${output}" != *SENTINEL* && "${output}" != *203.0.113.77* ]]
  done
}

@test "a TERM during the apply leaves no plan directory once the script has exited" {
  env --default-signal=INT,TERM,HUP true 2>/dev/null || skip "env --default-signal is missing"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  printf '#!/bin/bash\ncase " $* " in *" apply "*) : > "%s/started"; sleep 2 ;; *" show "*) printf "%%s\\n" "$STUB_PLAN_JSON" ;; esac\nexit 0\n' "${BATS_TEST_TMPDIR}" > "${BATS_TEST_TMPDIR}/bin/tofu"
  chmod +x "${BATS_TEST_TMPDIR}/bin/tofu"
  stub_path "${BATS_TEST_TMPDIR}/bin"
  STUB_PLAN_JSON="${PLAN}" ORRERY_YES=1 env --default-signal=INT,TERM,HUP "${TOFU}" machines apply > "${BATS_TEST_TMPDIR}/out" 2>&1 < /dev/null &
  pid=$!
  for _ in $(seq 100); do [ -e "${BATS_TEST_TMPDIR}/started" ] && break; sleep 0.1; done
  [ -e "${BATS_TEST_TMPDIR}/started" ]
  kill -TERM "${pid}"
  rc=0
  wait "${pid}" || rc=$?
  [ "${rc}" -eq 143 ]
  run compgen -G "${XDG_RUNTIME_DIR}/orrery-*"
  [ "${status}" -ne 0 ]
}

@test "no script, doc or Makefile line pipes yes into a command (records/ is history and excluded)" {
  cd "${ROOT}"
  run grep -rnE "\byes( yes)? *\| *(make|bash|sh|scripts/|\./)" scripts docs Makefile README.md
  [ "${status}" -eq 1 ]
}

# --- moves, imports and forgets are changes (a moved block's move is a no-op action with previous_address) -----------------------

@test "a moves-only plan is listed, asked about and applied (not No changes)" {
  J='{"resource_changes":[{"address":"a.new","previous_address":"a.old","type":"a","change":{"actions":["no-op"],"after":{"t":"'"${SENTINEL}"'"}}}]}'
  STUB_PLAN_JSON="${J}" ORRERY_YES=1 run "${TOFU}" machines apply < /dev/null
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"> move  a.old → a.new"* ]]
  [[ "${output}" == *"1 changes: 0 to create, 0 to update, 0 to destroy, 0 to replace, 1 to move"* ]]
  [[ "${output}" != *"No changes"* && "${output}" != *"${SENTINEL}"* ]]
  calls | grep -qE 'machines apply [^ ]*/plan$'
}

@test "an imports-only plan is listed, asked about and applied" {
  J='{"resource_changes":[{"address":"a.b","type":"a","change":{"actions":["no-op"],"importing":{"id":"'"${SENTINEL}"'"}}}]}'
  STUB_PLAN_JSON="${J}" ORRERY_YES=1 run "${TOFU}" machines apply < /dev/null
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"< import  a.b"* && "${output}" == *"1 to import"* && "${output}" != *"${SENTINEL}"* ]]
  calls | grep -qE 'machines apply [^ ]*/plan$'
}

@test "a forget is listed" {
  J='{"resource_changes":[{"address":"a.b","type":"a","change":{"actions":["forget"]}}]}'
  STUB_PLAN_JSON="${J}" ORRERY_YES=1 run "${TOFU}" machines apply < /dev/null
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"! forget  a.b"* && "${output}" == *"1 to forget"* ]]
}

@test "a move plus an update on one resource is one line, counted once; the count line adds up" {
  J='{"resource_changes":[
    {"address":"a.new","previous_address":"a.old","type":"a","change":{"actions":["update"],"after":{"t":"'"${SENTINEL}"'"}}},
    {"address":"b.new","previous_address":"b.old","type":"b","change":{"actions":["no-op"]}},
    {"address":"c.x","type":"c","change":{"actions":["no-op"],"importing":{"id":"i"}}},
    {"address":"d.x","type":"d","change":{"actions":["create"]}},
    {"address":"e.x","type":"e","change":{"actions":["forget"]}},
    {"address":"f.x","type":"f","change":{"actions":["create","update"]}},
    {"address":"g.same","previous_address":"g.same","type":"g","change":{"actions":["no-op"]}}]}'
  STUB_PLAN_JSON="${J}" ORRERY_YES=1 run "${TOFU}" machines apply < /dev/null
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"~ update  a.new (moved from a.old)"* ]]
  [ "$(grep -c 'a\.new' <<<"${output}")" = 1 ]
  [[ "${output}" == *"6 changes: 1 to create, 1 to update, 0 to destroy, 0 to replace, 1 to move, 1 to import, 1 to forget, 1 other"* ]]
  [[ "${output}" == *"apply these 6 changes"* ]]
  [[ "${output}" != *"g.same"* && "${output}" != *"${SENTINEL}"* ]]
}
