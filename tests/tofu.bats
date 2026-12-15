# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0
load lib/stub-path

setup() {
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.config/orrery"
  TOFU="${BATS_TEST_DIRNAME}/../scripts/tofu.sh"
  : > "${BATS_TEST_TMPDIR}/calls"
}

fixture() { printf 'fixture-pass\n' > "${HOME}/.config/orrery/state-passphrase"; chmod "${1:-600}" "${HOME}/.config/orrery/state-passphrase"; }

@test "refuses with exit 2 when the passphrase file is missing" {
  run "${TOFU}" machines plan
  [ "${status}" -eq 2 ]
  [[ "${output}" == *state-passphrase* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "refuses when the passphrase file is not mode 600" {
  fixture 644
  run "${TOFU}" machines plan
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"mode 600"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "inits with the state path outside the repo, then runs the command" {
  fixture
  run "${TOFU}" machines plan
  [ "${status}" -eq 0 ]
  grep -q -- "init -input=false -backend-config=path=${HOME}/.local/state/orrery/local/machines.tfstate" "${BATS_TEST_TMPDIR}/calls"
  grep -q -- "machines plan" "${BATS_TEST_TMPDIR}/calls"
  [ "$(stat -c %a "${HOME}/.local/state/orrery/local")" = 700 ]
}

@test "the passphrase reaches tofu through the environment and is never printed" {
  fixture
  run "${TOFU}" machines plan
  [ "${status}" -eq 0 ]
  grep -q passphrase-in-env "${BATS_TEST_TMPDIR}/calls"
  [[ "${output}" != *fixture-pass* ]]
  run ! grep -q 'tofu.*fixture-pass' "${BATS_TEST_TMPDIR}/calls"
}

@test "refuses a root other than machines, talos or ovh" {
  fixture
  run "${TOFU}" ../etc plan
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"machines, talos or ovh"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "tofu runs with umask 077, so state and plans are created 600" {
  fixture
  run "${TOFU}" machines plan
  [ "${status}" -eq 0 ]
  grep -q '^umask 0077$' "${BATS_TEST_TMPDIR}/calls"
}

# A copy of the scripts in a scratch repo, with a PATH that has no tofu on it.
scratch_repo() {
  mkdir -p "${BATS_TEST_TMPDIR}/repo/scripts/lib" "${BATS_TEST_TMPDIR}/repo/machines" "${BATS_TEST_TMPDIR}/bin"
  cp "${BATS_TEST_DIRNAME}/../scripts/tofu.sh" "${BATS_TEST_TMPDIR}/repo/scripts/"
  cp "${BATS_TEST_DIRNAME}/../scripts/lib/common.sh" "${BATS_TEST_DIRNAME}/../scripts/lib/ovh-env.sh" "${BATS_TEST_DIRNAME}/../scripts/lib/redaction.sh" "${BATS_TEST_TMPDIR}/repo/scripts/lib/"
  for s in id sg; do cp "${BATS_TEST_DIRNAME}/stubs/${s}" "${BATS_TEST_TMPDIR}/bin/"; done
  PATH="${BATS_TEST_TMPDIR}/bin:/usr/bin:/bin"
}

@test "uses the repo's .tools/bin/tofu when tofu is not on PATH" {
  fixture
  scratch_repo
  mkdir -p "${BATS_TEST_TMPDIR}/repo/.tools/bin"
  cp "${BATS_TEST_DIRNAME}/stubs/tofu" "${BATS_TEST_TMPDIR}/repo/.tools/bin/tofu"
  run "${BATS_TEST_TMPDIR}/repo/scripts/tofu.sh" machines plan
  [ "${status}" -eq 0 ]
  grep -q -- "machines plan" "${BATS_TEST_TMPDIR}/calls"
}

@test "says so and runs nothing when tofu is found nowhere" {
  scratch_repo
  run -127 "${BATS_TEST_TMPDIR}/repo/scripts/tofu.sh" machines plan
  [ "${status}" -eq 127 ]
  [[ "${output}" == *"tofu.sh: tofu not found; run make tools"* ]]
  [[ "${output}" != *state-passphrase* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "ORRERY_PINS_DIR reaches tofu as TF_VAR_pins_dir; unset, tofu gets none" {
  fixture
  run "${TOFU}" machines plan
  [ "${status}" -eq 0 ]
  run ! grep -q pins_dir "${BATS_TEST_TMPDIR}/calls"
  ORRERY_PINS_DIR=/some/pins run "${TOFU}" talos plan
  [ "${status}" -eq 0 ]
  grep -qx 'pins_dir=/some/pins' "${BATS_TEST_TMPDIR}/calls"
}

@test "with -v the tofu output read is a ▷ line; without -v none" {
  fixture
  run --separate-stderr "${TOFU}" -v machines output -json
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"▷ "*"tofu -chdir="*"output -json"* ]]
  run --separate-stderr "${TOFU}" machines output -json
  [[ "${stderr}" != *"▷"* ]]
}

@test "an apply of a saved plan file is shown as ▶, and -n runs it not" {
  fixture
  : > "${BATS_TEST_TMPDIR}/saved.plan"
  run --separate-stderr "${TOFU}" -n machines apply "${BATS_TEST_TMPDIR}/saved.plan"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"▶ "*"tofu -chdir="*" apply "* ]]
  run ! grep -q ' apply ' "${BATS_TEST_TMPDIR}/calls"
}

@test "the apply after the summary is shown as ▶ (the apply output is piped to a file, so on stdout), and -n runs it not" {
  fixture
  export XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run"
  mkdir -p "${XDG_RUNTIME_DIR}" && chmod 700 "${XDG_RUNTIME_DIR}"
  PLAN='{"resource_changes":[{"address":"libvirt_pool.this","type":"libvirt_pool","change":{"actions":["create"]}}]}'
  STUB_PLAN_JSON="${PLAN}" ORRERY_YES=1 run "${TOFU}" -n machines apply
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"▶ "*"tofu -chdir="*" apply "* ]]
  run ! grep -q ' apply ' "${BATS_TEST_TMPDIR}/calls"
}

@test "any other tofu command is shown as ▶, and -n runs it not" {
  fixture
  run --separate-stderr "${TOFU}" -n machines validate
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"▶ "*"tofu -chdir="*" validate"* ]]
  run ! grep -q ' validate' "${BATS_TEST_TMPDIR}/calls"
}
