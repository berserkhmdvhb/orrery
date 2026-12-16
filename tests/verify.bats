#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031,SC2089,SC2090 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0

# Hardening task 7b: `tofu.sh ROOT verify ARGS...` is a second plan with the same arguments, read back after every apply; apply_flow runs it
# itself. tofu is the stub of tests/stubs (STUB_VERIFY_PLAN_JSON is what `show -json` prints for the plan file named verify).

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  TOFU="${ROOT}/scripts/tofu.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES ORRERY_ENV ORRERY_NODES_FILE STUB_PLAN_JSON STUB_VERIFY_PLAN_JSON STUB_FAIL_ARGS STUB_SENTINEL
  export HOME="${BATS_TEST_TMPDIR}/home" XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run"
  mkdir -p "${HOME}/.config/orrery" "${XDG_RUNTIME_DIR}"
  chmod 700 "${XDG_RUNTIME_DIR}"
  printf 'fixture-pass\n' > "${HOME}/.config/orrery/state-passphrase"
  chmod 600 "${HOME}/.config/orrery/state-passphrase"
  : > "${BATS_TEST_TMPDIR}/calls"
  CHANGE='{"resource_changes":[{"address":"libvirt_domain.this[\"cp1\"]","type":"libvirt_domain","change":{"actions":["update"]}}]}'
  CREATE='{"resource_changes":[{"address":"libvirt_domain.this[\"cp1\"]","type":"libvirt_domain","change":{"actions":["create"]}}]}'
}

calls() { cat "${BATS_TEST_TMPDIR}/calls"; }

@test "verify with no changes: a check mark, exit 0, and the plan and show of a file named verify" {
  run "${TOFU}" machines verify -var x=1
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ a second plan shows no changes (machines)"* ]]
  calls | grep -q 'machines plan -input=false -no-color -var x=1 -out=.*/verify$'
  calls | grep -q 'machines show -json .*/verify$'
}

@test "verify with changes on machines: ✗, the address, exit 1" {
  STUB_VERIFY_PLAN_JSON="${CHANGE}" run "${TOFU}" machines verify
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ applied, but a second plan still shows changes (machines)"* ]]
  [[ "${output}" == *'libvirt_domain.this["cp1"]'* ]]
}

@test "verify with changes on talos: ⚠ with the timed-rebuild text, the address, exit 0" {
  STUB_VERIFY_PLAN_JSON="${CHANGE}" run "${TOFU}" talos verify
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠ applied, but a second plan still shows changes (talos); talos reports this until the timed rebuild proves its second plan clean"* ]]
  [[ "${output}" == *'libvirt_domain.this["cp1"]'* ]]
  [[ "${output}" != *"✗"* ]]
}

@test "verify --strict on talos: changes are ✗ and exit 1; no changes is ✓; --strict never reaches tofu" {
  STUB_VERIFY_PLAN_JSON="${CHANGE}" run "${TOFU}" talos verify --strict -var x=1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ applied, but a second plan still shows changes (talos)"* ]]
  [[ "${output}" == *'libvirt_domain.this["cp1"]'* ]]
  [[ "${output}" != *"timed rebuild"* ]]
  : > "${BATS_TEST_TMPDIR}/calls"
  run "${TOFU}" talos verify --strict
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ a second plan shows no changes (talos)"* ]]
  run ! grep -e '--strict' "${BATS_TEST_TMPDIR}/calls"
  calls | grep -q 'talos plan -input=false -no-color -out=.*/verify$'
}

@test "verify on ovh with changes: ✗, exit 1, and a registered value in an address is masked" {
  export ORRERY_ENV=ovh STUB_SENTINEL=1
  export ORRERY_OVH_OPENSTACK_ENV_FILE="${BATS_TEST_TMPDIR}/os.env" ORRERY_OVH_ENV_FILE="${BATS_TEST_TMPDIR}/ovh.env"
  cat > "${ORRERY_OVH_OPENSTACK_ENV_FILE}" <<'EOS'
OS_AUTH_URL=https://SENTINEL-AUTH-HOST.invalid/v3
OS_IDENTITY_API_VERSION=3
OS_USER_DOMAIN_NAME=Default
OS_PROJECT_DOMAIN_NAME=Default
OS_PROJECT_ID=SENTINEL-PROJECT-ID
OS_USERNAME=SENTINEL-USER-NAME
OS_PASSWORD=SENTINEL-PASS-WORD
OS_REGION_NAME=GRA11
EOS
  printf 'OWNER_CIDRS=203.0.113.77/32,198.51.100.0/24\n' > "${ORRERY_OVH_ENV_FILE}"
  chmod 600 "${ORRERY_OVH_OPENSTACK_ENV_FILE}" "${ORRERY_OVH_ENV_FILE}"
  STUB_VERIFY_PLAN_JSON='{"resource_changes":[{"address":"openstack_lb_listener_v2.this[\"203.0.113.77/32\"]","type":"x","change":{"actions":["update"]}}]}' \
    run --separate-stderr "${TOFU}" ovh verify
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ applied, but a second plan still shows changes (ovh)"* ]]
  [[ "${stderr}" == *"openstack_lb_listener_v2.this"* ]]
  run ! grep -qE 'SENTINEL|203\.0\.113\.77' <<<"${output}${stderr}"
}

@test "a verify plan that fails: ✗ the second plan failed, exit 1" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs" # the plan is retried (3 tries) and fails on purpose: no real 10 s and 20 s pauses
  STUB_FAIL_ARGS='-out=.*/verify' run "${TOFU}" machines verify
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ the second plan failed (machines)"* ]]
}

@test "verify under DRY_RUN=1: the skipped line, no plan recorded" {
  DRY_RUN=1 run "${TOFU}" machines verify
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"verify skipped (DRY_RUN)"* ]]
  run ! grep -E ' plan ' "${BATS_TEST_TMPDIR}/calls"
}

@test "apply_flow: after the apply, the verify plan runs with the same -var arguments" {
  STUB_PLAN_JSON="${CREATE}" ORRERY_YES=1 run "${TOFU}" machines apply -var x=1
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ a second plan shows no changes (machines)"* ]]
  [ "$(calls | grep -n ' apply ' | head -1 | cut -d: -f1)" -lt "$(calls | grep -n -- '-out=.*/verify' | head -1 | cut -d: -f1)" ]
  calls | grep -q 'machines plan -input=false -no-color -var x=1 -out=.*/verify$'
}

@test "apply_flow destroy: the verify plan carries -destroy" {
  STUB_PLAN_JSON="${CREATE}" ORRERY_YES=1 run "${TOFU}" machines destroy
  [ "${status}" -eq 0 ]
  calls | grep -q 'machines plan -input=false -no-color -destroy -out=.*/verify$'
}

@test "apply_flow: a verify with changes on machines exits 1, after the apply ran" {
  STUB_PLAN_JSON="${CREATE}" STUB_VERIFY_PLAN_JSON="${CHANGE}" ORRERY_YES=1 run "${TOFU}" machines apply
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ applied, but a second plan still shows changes (machines)"* ]]
  calls | grep -q ' apply '
  [ "$(calls | grep -n ' apply ' | head -1 | cut -d: -f1)" -lt "$(calls | grep -n -- '-out=.*/verify' | head -1 | cut -d: -f1)" ]
}

@test "apply_flow: no changes runs no apply and no verify; a failed apply runs no verify" {
  ORRERY_YES=1 run "${TOFU}" machines apply
  [ "${status}" -eq 0 ]
  run ! grep -E '/verify' "${BATS_TEST_TMPDIR}/calls"
  STUB_PLAN_JSON="${CREATE}" STUB_FAIL_APPLY=1 ORRERY_YES=1 run "${TOFU}" machines apply
  [ "${status}" -ne 0 ]
  run ! grep -E '/verify' "${BATS_TEST_TMPDIR}/calls"
}

@test "a saved plan applied straight (a plan file as the last argument) runs no verify by itself" {
  : > "${BATS_TEST_TMPDIR}/saved.plan"
  run "${TOFU}" machines apply "${BATS_TEST_TMPDIR}/saved.plan"
  [ "${status}" -eq 0 ]
  run ! grep -E '/verify' "${BATS_TEST_TMPDIR}/calls"
}
