#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  F="${BATS_TEST_DIRNAME}/fixtures/compare/base.yaml"
  A="${BATS_TEST_TMPDIR}/a"
  B="${BATS_TEST_TMPDIR}/b"
  mkdir -p "${A}" "${B}"
  cp "${F}" "${A}/n1.yaml"
  cp "${F}" "${B}/n1.yaml"
}

cmp_() { run python3 -I "${ROOT}/scripts/compare-configs.py" "$@"; }

@test "identical configs: exit 0 and a summary" {
  cmp_ "${A}" "${B}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == "summary: 0 structural differences, 0 redacted value differs (1 nodes)" ]]
}

@test "a token difference is reported as redacted, never printed, exit 0" {
  sed -i 's/fake-token-aaaa/fake-token-bbbb/' "${B}/n1.yaml"
  cmp_ "${A}" "${B}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"n1 /v1alpha1/spec/v1alpha1/machine/token redacted value differs"* ]]
  [[ "${output}" != *fake-token* ]]
}

@test "localAPIServerPort is not redacted: a difference is 'value differs', exit 1" {
  sed -i 's/7445/7446/' "${B}/n1.yaml"
  cmp_ "${A}" "${B}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"localAPIServerPort value differs"* ]]
}

@test "an extra document is 'only in B', exit 1" {
  printf '  ---\n  apiVersion: v1alpha1\n  kind: ExtraConfig\n  name: x\n' >> "${B}/n1.yaml"
  cmp_ "${A}" "${B}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"/spec/ExtraConfig/name only in B"* ]]
}

@test "timestamps are ignored by default and shown with --with-timestamps" {
  sed -i 's/created: 2000/created: 2001/' "${B}/n1.yaml"
  cmp_ "${A}" "${B}"
  [ "${status}" -eq 0 ]
  cmp_ "${A}" "${B}" --with-timestamps
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"/metadata/created value differs"* ]]
}

@test "usage and input errors exit 2" {
  cmp_ "${A}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"Usage: python3 -I scripts/compare-configs.py"* ]]
  cmp_ "${A}" "${BATS_TEST_TMPDIR}/missing"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"non-empty set of node files"* ]]
  rm "${B}/n1.yaml"; cp "${F}" "${B}/other.yaml"
  cmp_ "${A}" "${B}"
  [ "${status}" -eq 2 ]
}

# python3 -I ignores PYTHONPATH, so block the import through sys.modules: `import yaml` then raises ImportError.
cmp_noyaml() {
  run python3 -I -c 'import runpy, sys; sys.modules["yaml"] = None; sys.argv = sys.argv[1:]; runpy.run_path(sys.argv[0], run_name="__main__")' \
    "${ROOT}/scripts/compare-configs.py" "$@"
}

@test "JSON input works when PyYAML cannot be imported" {
  mkdir -p "${BATS_TEST_TMPDIR}/ja" "${BATS_TEST_TMPDIR}/jb"
  cp "${BATS_TEST_DIRNAME}/fixtures/compare/base.json" "${BATS_TEST_TMPDIR}/ja/n1.json"
  sed 's/fake-token-aaaa/fake-token-bbbb/' "${BATS_TEST_DIRNAME}/fixtures/compare/base.json" > "${BATS_TEST_TMPDIR}/jb/n1.json"
  cmp_noyaml "${BATS_TEST_TMPDIR}/ja" "${BATS_TEST_TMPDIR}/jb"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"/machine/token redacted value differs"* ]]
}

@test "YAML input without PyYAML exits 2 and says so" {
  cmp_noyaml "${A}" "${B}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"PyYAML is needed"* ]]
}
