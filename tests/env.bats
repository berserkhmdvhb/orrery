# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0
setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  export PATH="${ROOT}/tests/stubs:${ROOT}/.tools/bin:${PATH}"
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.config/orrery"
  printf 'fixture-pass\n' > "${HOME}/.config/orrery/state-passphrase"
  chmod 600 "${HOME}/.config/orrery/state-passphrase"
  COMMON="${BATS_TEST_DIRNAME}/../scripts/lib/common.sh"
  TOFU="${BATS_TEST_DIRNAME}/../scripts/tofu.sh"
  : > "${BATS_TEST_TMPDIR}/calls"
  unset ORRERY_ENV
}

state() { bash -c 'source "$1"; orrery_state_dir' _ "${COMMON}"; }

@test "ORRERY_ENV unset gives today's state directory" {
  run state
  [ "${status}" -eq 0 ]
  [ "${output}" = "${HOME}/.local/state/orrery" ]
}

@test "ORRERY_ENV=laptop gives today's state directory" {
  ORRERY_ENV=laptop run state
  [ "${status}" -eq 0 ]
  [ "${output}" = "${HOME}/.local/state/orrery" ]
}

@test "ORRERY_ENV=ovh gives the ovh state directory" {
  ORRERY_ENV=ovh run state
  [ "${status}" -eq 0 ]
  [ "${output}" = "${HOME}/.local/state/orrery/ovh" ]
}

@test "any other ORRERY_ENV fails with a ✗ line" {
  ORRERY_ENV=prod run state
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"✗"*"ORRERY_ENV"*prod* ]]
}

@test "tofu.sh keeps the laptop state path" {
  ORRERY_ENV=laptop run "${TOFU}" machines plan
  [ "${status}" -eq 0 ]
  grep -q -- "path=${HOME}/.local/state/orrery/machines.tfstate" "${BATS_TEST_TMPDIR}/calls"
}

@test "tofu.sh accepts the root ovh: a missing directory is its own ✗ line, not the unknown-root message" {
  run "${TOFU}" ovh plan
  [ "${status}" -ne 0 ]
  [[ "${output}" != *"root must be"* ]]
  [[ "${output}" == *"✗"*"/ovh"* ]]
}

@test "tofu.sh still rejects an unknown root" {
  run "${TOFU}" nope plan
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"root must be"* ]]
}

@test "machines.sh picks the root ovh when ORRERY_ENV=ovh" {
  grep -q 'orrery_machines_root' "${BATS_TEST_DIRNAME}/../scripts/machines.sh"
  ORRERY_ENV=ovh run bash -c 'source "$1"; orrery_machines_root' _ "${COMMON}"
  [ "${output}" = ovh ]
  run bash -c 'source "$1"; orrery_machines_root' _ "${COMMON}"
  [ "${output}" = machines ]
}
