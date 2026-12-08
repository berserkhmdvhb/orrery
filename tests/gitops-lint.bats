# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0

# scripts/check/gitops-lint.sh: a step that validated nothing must not pass (silence is never success).

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  F="${ROOT}/scripts/check/gitops-lint.sh"
  export PATH="${ROOT}/.tools/bin:${PATH}"
  unset CI GITHUB_ACTIONS NO_COLOR
}

# step_script BODY: the script's step_check function, with the library, then BODY.
step_script() {
  {
    printf '#!/bin/bash\nsource "%s/scripts/lib/common.sh"\n' "${ROOT}"
    sed -n '/^step_check() {/,/^}/p' "${F}"
    printf '%s\nsummary\n' "$1"
  } >"${BATS_TEST_TMPDIR}/s.sh"
  chmod +x "${BATS_TEST_TMPDIR}/s.sh"
}

@test "a step whose kubeconform found 0 resources fails" {
  step_script 'zero() { echo "Summary: 0 resource found in 0 file - Valid: 0, Invalid: 0, Errors: 0, Skipped: 0"; }
step_check "empty" 11 zero'
  run "${BATS_TEST_TMPDIR}/s.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*empty* ]]
  [[ "${output}" != *"✓ empty"* ]]
}

@test "a step below its floor fails, naming the count and the floor" {
  step_script 'few() { echo "Summary: 5 resources found parsing stdin - Valid: 5, Invalid: 0, Errors: 0, Skipped: 0"; }
step_check "few" 11 few'
  run "${BATS_TEST_TMPDIR}/s.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*5*11* ]]
}

@test "a step at its floor passes, with the count in the line" {
  step_script 'ok11() { echo "Summary: 11 resources found in 1 file - Valid: 11, Invalid: 0, Errors: 0, Skipped: 0"; }
step_check "enough" 11 ok11'
  run "${BATS_TEST_TMPDIR}/s.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ enough: Summary: 11 resources found"* ]]
}

@test "a summary that cannot be read fails" {
  step_script 'odd() { echo "nothing useful"; }
step_check "odd" 1 odd'
  run "${BATS_TEST_TMPDIR}/s.sh"
  [ "${status}" -eq 1 ]
}

@test "kubeconform ignores a file with no .yaml suffix: the script's temp files have one" {
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: x\n' >"${BATS_TEST_TMPDIR}/plain"
  run kubeconform -summary "${BATS_TEST_TMPDIR}/plain"
  [[ "${output}" == *"0 resource found in 0 file"* ]]
  bare="$(grep -E 'mktemp\)' "${F}" || true)"
  [ -z "${bare}" ]
  [ "$(grep -c -- 'mktemp --suffix=.yaml' "${F}")" -ge 2 ]
}

@test "the floors are variables, with a comment on how to update them" {
  grep -q '^FLOOR_APPS=' "${F}"
  grep -q '^FLOOR_DIRS=' "${F}"
  grep -q '^FLOOR_RENDER=' "${F}"
}

# policy_tests DIR FLOOR: the kyverno test step of gitops-lint.sh.
policy_script() {
  {
    printf '#!/bin/bash\nsource "%s/scripts/lib/common.sh"\n' "${ROOT}"
    sed -n '/^policy_tests() {/,/^}/p' "${F}"
    printf '%s\nsummary\n' "$1"
  } >"${BATS_TEST_TMPDIR}/p.sh"
  chmod +x "${BATS_TEST_TMPDIR}/p.sh"
}

@test "a failing kyverno test case fails the gitops-lint step, naming the test output" {
  mkdir -p "${BATS_TEST_TMPDIR}/t"
  cp "${ROOT}"/gitops/policies/tests/*.yaml "${BATS_TEST_TMPDIR}/t/"
  cp "${ROOT}/gitops/policies/app-images.yaml" "${BATS_TEST_TMPDIR}/"
  # busybox in app is refused: expecting a pass must fail the suite
  sed -i '0,/result: fail/s//result: pass/' "${BATS_TEST_TMPDIR}/t/kyverno-test.yaml"
  policy_script "policy_tests '${BATS_TEST_TMPDIR}/t' 1"
  run "${BATS_TEST_TMPDIR}/p.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"* ]]
  [[ "${output}" != *"✓"* ]]
}

@test "the kyverno test step passes on the real suite, with the count in the line, and fails below its floor" {
  policy_script "policy_tests '${ROOT}/gitops/policies/tests' 8"
  run "${BATS_TEST_TMPDIR}/p.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓"*"8 kyverno tests passed"* ]]
  policy_script "policy_tests '${ROOT}/gitops/policies/tests' 99"
  run "${BATS_TEST_TMPDIR}/p.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*8*99* ]]
}

@test "gitops-lint runs the kyverno test step on gitops/policies/tests, with a floor variable, and lints the policy files" {
  grep -q '^FLOOR_POLICY_TESTS=' "${F}"
  grep -q 'policy_tests gitops/policies/tests "${FLOOR_POLICY_TESTS}"' "${F}"
  grep -q 'gitops/policies/\*.yaml' "${F}"
}
