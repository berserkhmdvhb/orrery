#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# The runbooks cannot drift: every link and anchor resolves, every `make` target and `scripts/` path they name exists, every
# script they name answers -h, and every record has the sections of records/TEMPLATE.md. tests/docs_check.py does the reading;
# the negative tests run it on a copy of the docs with one fault added.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  export PATH="${ROOT}/.tools/bin:${PATH}"
  CHECK=(python3 -I "${ROOT}/tests/docs_check.py")
}

# copy: a throwaway tree with the docs, the records, the Makefile and the script names, for the negative tests.
copy() {
  C="${BATS_TEST_TMPDIR}/copy"
  mkdir -p "${C}"
  cp -r "${ROOT}/README.md" "${ROOT}/Makefile" "${ROOT}/docs" "${ROOT}/records" "${C}/"
  ln -s "${ROOT}/scripts" "${C}/scripts"
}

@test "every relative link and anchor in the runbooks resolves" {
  run "${CHECK[@]}" "${ROOT}" links
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "every make target the runbooks name exists in the Makefile" {
  run "${CHECK[@]}" "${ROOT}" targets
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "every scripts/ path the runbooks name exists" {
  run "${CHECK[@]}" "${ROOT}" scripts
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "every script the runbooks name answers -h with exit 0" {
  while read -r s; do
    run "${ROOT}/${s}" -h
    [ "${status}" -eq 0 ] || { echo "${s} -h exited ${status}"; false; }
  done < <("${CHECK[@]}" "${ROOT}" scripts-named)
}

@test "every record has the sections of records/TEMPLATE.md" {
  run "${CHECK[@]}" "${ROOT}" records
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "a broken relative link fails" {
  copy
  printf '\nSee [nothing](no-such-page.md).\n' >> "${C}/docs/operations/setup.md"
  run "${CHECK[@]}" "${C}" links
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"broken link no-such-page.md"* ]]
}

@test "a broken anchor fails" {
  copy
  printf '\nSee [nothing](build.md#no-such-heading).\n' >> "${C}/docs/operations/setup.md"
  run "${CHECK[@]}" "${C}" links
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"broken anchor build.md#no-such-heading"* ]]
}

@test "a link inside a code block or code span is not checked" {
  copy
  printf '\n`[x](gone.md)`\n\n```\n[y](gone.md)\n```\n' >> "${C}/docs/operations/setup.md"
  run "${CHECK[@]}" "${C}" links
  [ "${status}" -eq 0 ]
}

@test "an unknown make target fails" {
  copy
  printf '\nRun `make no-such-target` now.\n' >> "${C}/docs/operations/setup.md"
  run "${CHECK[@]}" "${C}" targets
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"unknown make target no-such-target"* ]]
}

@test "a missing scripts/ path fails" {
  copy
  printf '\nRun `scripts/no-such.sh` now.\n' >> "${C}/docs/operations/setup.md"
  run "${CHECK[@]}" "${C}" scripts
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no such path scripts/no-such.sh"* ]]
}

@test "a record missing a TEMPLATE section fails" {
  copy
  grep -v '^## What to remember' "${C}/records/data-disk.md" > "${C}/records/x.md"
  mv "${C}/records/x.md" "${C}/records/data-disk.md"
  run "${CHECK[@]}" "${C}" records
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"data-disk.md: missing section What to remember"* ]]
}
