#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

# tests/lib/stub-path.bash: a bats file run alone reaches only stubs, never the pinned real tools (docs/operations/scripts.md, "Tests").
# Why it exists: records/findings.md, "A bats file run alone called the real kubectl".

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
}

@test "no bats file puts a stubs dir on PATH by hand" {
  run grep -nE '^[[:space:]]*(export )?PATH=.*/stubs' "${BATS_TEST_DIRNAME}"/*.bats
  [ "${status}" -eq 1 ]
  [ -z "${output}" ]
}

@test "every bats file that calls stub_path loads the shared setup" {
  for f in "${BATS_TEST_DIRNAME}"/*.bats; do
    [ "${f}" = "${BATS_TEST_FILENAME}" ] && continue
    if grep -q '^[[:space:]]*stub_path ' "${f}"; then grep -q '^load lib/stub-path$' "${f}" || { echo "${f}"; return 1; }; fi
  done
}

@test "on a bare PATH the stubs come before the real tools, after common.sh is sourced" {
  run env -i PATH=/usr/bin:/bin BATS_TEST_DIRNAME="${BATS_TEST_DIRNAME}" ROOT="${ROOT}" bash -c '
    source "${BATS_TEST_DIRNAME}/lib/stub-path.bash"
    stub_path "${BATS_TEST_DIRNAME}/stubs"
    source "${ROOT}/scripts/lib/common.sh"
    for t in kubectl tofu talosctl; do command -v "${t}"; done'
  [ "${status}" -eq 0 ]
  [ "${#lines[@]}" -eq 3 ]
  for l in "${lines[@]}"; do [[ "${l}" == "${ROOT}/tests/stubs/"* ]]; done
}

@test "under stub_path, git refuses every transport but local files, so a missed stub never reaches the network" {
  load lib/stub-path
  stub_path "${BATS_TEST_TMPDIR}"
  run git ls-remote git@github.com:someone/thing.git main
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"transport 'ssh' not allowed"* ]]
  run git ls-remote https://github.com/someone/thing.git main
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"transport 'https' not allowed"* ]]
}
