#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# scripts/drill.sh check-images (make drill-check-images): five server-side dry runs against `app`, each line naming the rule that decided it. kubectl is
# the stub of tests/stubs/drill, which answers with the wording Kyverno gave live: nothing here touches a cluster.

bats_require_minimum_version 1.5.0

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  D="${ROOT}/scripts/drill.sh"
  stub_path "${ROOT}/tests/stubs/drill"
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.local/state/orrery/local"
  : > "${HOME}/.local/state/orrery/local/kubeconfig"
  : > "${BATS_TEST_TMPDIR}/calls"
  export NO_COLOR=1
  unset CI GITHUB_ACTIONS DRY_RUN STUB_WRONG STUB_SWAP STUB_REASON STUB_NO_BACKEND STUB_NO_KYVERNO ORRERY_SIGNATURE_CASE_DIGEST
}

@test "every case as it must be: five ✓, each naming its rule, exit 0" {
  run --separate-stderr "${D}" check-images
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"✓ an unsigned public image by digest is refused by the allowlist rule"* ]]
  [[ "${stderr}" == *"✓ Kyverno's own image (signed by another identity) by digest is refused by the allowlist rule (the identity rule is not reached)"* ]]
  [[ "${stderr}" == *"✓ a digest of the template's path signed by a main-branch build is refused by the signature rule"* ]]
  [[ "${stderr}" == *"✓ the template's backend by tag is admitted (mutateDigest pinned it): "*"backend:latest@sha256:ee72e2e7"* ]]
  [[ "${stderr}" == *"✓ the template's backend by digest is admitted"* ]]
  [[ "${stderr}" == *"5 checks passed"* ]]
}

@test "every call is a server-side dry run against the orrery kubeconfig, and nothing is created" {
  run --separate-stderr "${D}" check-images
  [ "${status}" -eq 0 ]
  [ "$(grep -c -- '--dry-run=server' "${BATS_TEST_TMPDIR}/calls")" -eq 5 ]
  run ! grep -q -v -- "--kubeconfig ${HOME}/.local/state/orrery/local/kubeconfig" "${BATS_TEST_TMPDIR}/calls"
  run ! grep -E 'kubectl .*(apply|delete|patch)' "${BATS_TEST_TMPDIR}/calls"
  # the digests come from the live cluster, and every dry run targets namespace app
  grep -q 'image: ghcr.io/lodestar-platform/fullstack_template/backend@sha256:ee72e2e7' "${BATS_TEST_TMPDIR}/stdin"
  grep -q 'image: reg.kyverno.io/kyverno/kyverno@sha256:9de49c54' "${BATS_TEST_TMPDIR}/stdin"
  grep -q 'image: ghcr.io/lodestar-platform/fullstack_template/backend:latest' "${BATS_TEST_TMPDIR}/stdin"
  [ "$(grep -c 'namespace: app$' "${BATS_TEST_TMPDIR}/stdin")" -eq 5 ]
}

@test "an unsigned public image that is admitted: ✗ naming the case, exit 1" {
  STUB_WRONG=unsigned run --separate-stderr "${D}" check-images
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ an unsigned public image by digest was admitted"* ]]
  [[ "${stderr}" == *"✓ the template's backend by digest is admitted"* ]]
}

@test "Kyverno's own image admitted: ✗ naming the case" {
  STUB_WRONG=other run --separate-stderr "${D}" check-images
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ Kyverno's own image (signed by another identity) by digest was admitted"* ]]
}

@test "the template's path digest admitted: ✗ naming the case" {
  STUB_WRONG=signature run --separate-stderr "${D}" check-images
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ a digest of the template's path signed by a main-branch build was admitted"* ]]
}

@test "the backend by tag returned with a tag, not a digest: ✗ not pinned" {
  STUB_WRONG=tag run --separate-stderr "${D}" check-images
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ the template's backend by tag was admitted but its image is not pinned to a digest"* ]]
}

@test "the template's backend refused: ✗ naming the case, with the answer" {
  STUB_WRONG=backend run --separate-stderr "${D}" check-images
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ the template's backend by digest was refused: "*"must be in the allowlist"* ]]
}

@test "a refusal by the other rule is a ✗: the signature rule's message for an unsigned public image" {
  STUB_SWAP=1 run --separate-stderr "${D}" check-images
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ an unsigned public image by digest was refused by the other rule, not the allowlist rule: "*"valid keyless signature"* ]]
}

@test "a refusal for another reason (here Pod Security) is not the expected one: ✗ with the message" {
  STUB_REASON=other run --separate-stderr "${D}" check-images
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ an unsigned public image by digest was refused for another reason: "*"PodSecurity"* ]]
}

@test "no digest for the template's path: the case is skipped with its reason, and is not counted" {
  ORRERY_SIGNATURE_CASE_DIGEST='' run --separate-stderr "${D}" check-images
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"– skipped: "*"without a release signature (a main-branch build qualifies), and publishing one to the owner's registry needs their approval"* ]]
  [[ "${stderr}" == *"4 checks passed"* ]]
  [ "$(grep -c -- '--dry-run=server' "${BATS_TEST_TMPDIR}/calls")" -eq 4 ]
}

@test "a bad ORRERY_SIGNATURE_CASE_DIGEST is a usage error" {
  ORRERY_SIGNATURE_CASE_DIGEST=nope run --separate-stderr "${D}" check-images
  [ "${status}" -eq 2 ]
}

@test "a digest that cannot be read from the cluster is an error, not a pass" {
  STUB_NO_BACKEND=1 run --separate-stderr "${D}" check-images
  [ "${status}" -ne 0 ]
  [[ "${stderr}" == *"backend"* ]]
}

@test "DRY_RUN=1 prints the five dry-run commands and runs none" {
  DRY_RUN=1 run --separate-stderr "${D}" check-images
  [ "${status}" -eq 0 ]
  [ "$(grep -c -- '--dry-run=server' <<<"${stderr}")" -eq 5 ]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "--help, no subcommand and an unknown one" {
  run --separate-stderr "${D}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"drill.sh check-images"* ]]
  run --separate-stderr "${D}"
  [ "${status}" -eq 2 ]
  run --separate-stderr "${D}" bogus
  [ "${status}" -eq 2 ]
}

@test "the old subcommand images still works as check-images, with the ⚠ once" {
  unset ORRERY_RENAMES_WARNED
  run --separate-stderr "${D}" images
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"5 checks passed"* ]]
  [ "$(grep -cF '⚠ images is now check-images; images stops working on 2027-01-15' <<<"${stderr}")" -eq 1 ]
}

@test "the two refusals the check looks for are stable parts of the policy app-images' own messages" {
  msgs="$(yq '.spec.validations[].message' "${ROOT}/gitops/policies/app-images.yaml" | tr '\n' ' ')"
  for v in r_allow r_sig; do
    m="$(sed -n "s/^${v}=['\"]\(.*\)['\"]\$/\1/p" "${ROOT}/scripts/drill.sh")"
    [ -n "${m}" ]
    [[ "${msgs}" == *"${m}"* ]]
  done
}
