#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# scripts/drill.sh images (make admission-check): four server-side dry runs against `app`. kubectl is the stub of tests/stubs/drill, which
# answers with the wording Kyverno gave live: nothing here touches a cluster.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  D="${ROOT}/scripts/drill.sh"
  export PATH="${ROOT}/tests/stubs/drill:${ROOT}/.tools/bin:${PATH}"
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.local/state/orrery"
  : > "${HOME}/.local/state/orrery/kubeconfig"
  : > "${BATS_TEST_TMPDIR}/calls"
  export NO_COLOR=1
  unset CI GITHUB_ACTIONS DRY_RUN STUB_WRONG STUB_REASON STUB_NO_BACKEND STUB_NO_KYVERNO
}

@test "the three refused and the template backend admitted: four ✓, exit 0" {
  run --separate-stderr "${D}" images
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"✓ an unsigned image by digest is refused"* ]]
  [[ "${stderr}" == *"✓ an image signed by another identity (Kyverno's own) by digest is refused"* ]]
  [[ "${stderr}" == *"✓ an image by tag is refused"* ]]
  [[ "${stderr}" == *"✓ the template's backend by digest is admitted"* ]]
  [[ "${stderr}" == *"4 checks passed"* ]]
}

@test "every call is a server-side dry run against the orrery kubeconfig, and nothing is created" {
  run --separate-stderr "${D}" images
  [ "${status}" -eq 0 ]
  [ "$(grep -c -- '--dry-run=server' "${BATS_TEST_TMPDIR}/calls")" -eq 4 ]
  run ! grep -q -v -- "--kubeconfig ${HOME}/.local/state/orrery/kubeconfig" "${BATS_TEST_TMPDIR}/calls"
  run ! grep -E 'kubectl .*(apply|delete|patch)' "${BATS_TEST_TMPDIR}/calls"
  # the digests come from the live cluster, and every dry run targets namespace app
  grep -q 'image: ghcr.io/lodestar-platform/fullstack_template/backend@sha256:ee72e2e7' "${BATS_TEST_TMPDIR}/stdin"
  grep -q 'image: reg.kyverno.io/kyverno/kyverno@sha256:9de49c54' "${BATS_TEST_TMPDIR}/stdin"
  [ "$(grep -c 'namespace: app$' "${BATS_TEST_TMPDIR}/stdin")" -eq 4 ]
}

@test "an unsigned image that is admitted: ✗ naming the case, exit 1" {
  STUB_WRONG=unsigned run --separate-stderr "${D}" images
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ an unsigned image by digest was admitted"* ]]
  [[ "${stderr}" == *"✓ an image by tag is refused"* ]]
}

@test "Kyverno's own image admitted: ✗ naming the case" {
  STUB_WRONG=other run --separate-stderr "${D}" images
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ an image signed by another identity (Kyverno's own) by digest was admitted"* ]]
}

@test "an image by tag admitted: ✗ naming the case" {
  STUB_WRONG=tag run --separate-stderr "${D}" images
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ an image by tag was admitted"* ]]
}

@test "the template's backend refused: ✗ naming the case, with the answer" {
  STUB_WRONG=backend run --separate-stderr "${D}" images
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ the template's backend by digest was refused: "*"must be in the allowlist"* ]]
}

@test "a refusal for another reason (here Pod Security) is not the expected one: ✗ with the message" {
  STUB_REASON=other run --separate-stderr "${D}" images
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ an unsigned image by digest was refused for another reason: "*"PodSecurity"* ]]
}

@test "a digest that cannot be read from the cluster is an error, not a pass" {
  STUB_NO_BACKEND=1 run --separate-stderr "${D}" images
  [ "${status}" -ne 0 ]
  [[ "${stderr}" == *"backend"* ]]
}

@test "DRY_RUN=1 prints the four dry-run commands and runs none" {
  DRY_RUN=1 run --separate-stderr "${D}" images
  [ "${status}" -eq 0 ]
  [ "$(grep -c -- '--dry-run=server' <<<"${stderr}")" -eq 4 ]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "--help, no subcommand and an unknown one" {
  run --separate-stderr "${D}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"drill.sh images"* ]]
  run --separate-stderr "${D}"
  [ "${status}" -eq 2 ]
  run --separate-stderr "${D}" bogus
  [ "${status}" -eq 2 ]
}
