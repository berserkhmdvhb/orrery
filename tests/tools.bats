#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# scripts/check/tools.sh: the pinned toolchain. Downloads are checked against the sha256 in the pins file before anything lands.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  TOOLS="${ROOT}/scripts/check/tools.sh"
  [ "$(uname -s)-$(uname -m)" = Linux-x86_64 ] || skip "the fixtures are linux-amd64"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN
  A="${BATS_TEST_TMPDIR}/artifacts"
  mkdir -p "${A}"
  printf '#!/bin/sh\necho fake-tool\n' > "${A}/fake-bin"
  SUM="$(sha256sum "${A}/fake-bin" | cut -d' ' -f1)"
  export ORRERY_TOOL_PINS_FILE="${BATS_TEST_TMPDIR}/pins.tsv" ORRERY_TOOLS_DIR="${BATS_TEST_TMPDIR}/tools" ORRERY_TOOLS_PROTO='=file'
  pin fake 1.0 "file://${A}/fake-bin" "${SUM}"
}

# pin NAME VERSION URL SHA: the pins file, one row.
pin() { printf '# comment\n%s\t%s\tlinux-amd64\t%s\t%s\n' "$1" "$2" "$3" "$4" > "${ORRERY_TOOL_PINS_FILE}"; }

@test "list shows each pin of this platform" {
  run "${TOOLS}" list
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"fake 1.0"* ]]
}

@test "install verifies the sha256, installs, links, and ends with a result line" {
  run "${TOOLS}" install
  [ "${status}" -eq 0 ]
  [ -x "${ORRERY_TOOLS_DIR}/bin/fake" ]
  [ "$("${ORRERY_TOOLS_DIR}/bin/fake")" = fake-tool ]
  [[ "${output}" == *"✓"*fake* ]]
}

@test "a data row (platform any, no archive) installs under opt/ and links nothing into bin/; the binary row still links" {
  printf 'x: 1\n' > "${A}/data.json"
  printf '# comment\nfake\t1.0\tlinux-amd64\tfile://%s/fake-bin\t%s\nkubescape-nsa\tv2\tany\tfile://%s/data.json\t%s\n' "${A}" "${SUM}" "${A}" "$(sha256sum "${A}/data.json" | cut -d' ' -f1)" > "${ORRERY_TOOL_PINS_FILE}"
  run "${TOOLS}" install
  [ "${status}" -eq 0 ]
  [ "$(cat "${ORRERY_TOOLS_DIR}/opt/kubescape-nsa-v2/kubescape-nsa")" = 'x: 1' ]
  [ ! -e "${ORRERY_TOOLS_DIR}/bin/kubescape-nsa" ]
  [ -x "${ORRERY_TOOLS_DIR}/bin/fake" ]
}

@test "a second install says it is already there" {
  run "${TOOLS}" install
  run "${TOOLS}" install
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"already installed"* ]]
}

@test "a checksum mismatch refuses, names the tool, and installs nothing" {
  pin fake 1.0 "file://${A}/fake-bin" "$(printf '0%.0s' {1..64})"
  run "${TOOLS}" install
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"checksum mismatch"* ]]
  [[ "${output}" == *fake* ]]
  [ ! -e "${ORRERY_TOOLS_DIR}/bin/fake" ]
  [ ! -e "${ORRERY_TOOLS_DIR}/opt/fake-1.0" ]
}

@test "--dry-run and DRY_RUN=1 print the steps with a triangle, install nothing and say so" {
  run "${TOOLS}" --dry-run install
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"▶"* ]]
  [[ "${output}" == *"nothing was installed"* ]]
  [ ! -e "${ORRERY_TOOLS_DIR}/bin/fake" ]
  DRY_RUN=1 run "${TOOLS}" install
  [ "${status}" -eq 0 ]
  [ ! -e "${ORRERY_TOOLS_DIR}/bin/fake" ]
}

@test "install of a name with no pin fails naming it" {
  run "${TOOLS}" install nothing
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no pin named 'nothing'"* ]]
}

@test "a malformed pin row is refused" {
  printf 'fake\t1.0\tlinux-amd64\tfile:///x\n' > "${ORRERY_TOOL_PINS_FILE}"
  run "${TOOLS}" install
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"malformed pin"* ]]
}

@test "a pin without a sha256 is refused" {
  pin fake 1.0 "file://${A}/fake-bin" not-a-sha
  run "${TOOLS}" install
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no sha256"* ]]
}

@test "an unknown subcommand prints the usage and exits 2" {
  run "${TOOLS}" frobnicate
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"Usage:"* ]]
}

@test "the bin links are relative to .tools/bin and resolve" {
  run "${TOOLS}" install
  [ "${status}" -eq 0 ]
  [ "$(readlink "${ORRERY_TOOLS_DIR}/bin/fake")" = "../opt/fake-1.0/fake" ]
  [ -x "${ORRERY_TOOLS_DIR}/bin/fake" ]
}

@test "the links still resolve after the whole tools directory is moved" {
  run "${TOOLS}" install
  [ "${status}" -eq 0 ]
  mv "${ORRERY_TOOLS_DIR}" "${BATS_TEST_TMPDIR}/moved"
  [ "$("${BATS_TEST_TMPDIR}/moved/bin/fake")" = fake-tool ]
}

@test "a second install replaces old absolute links with relative ones" {
  run "${TOOLS}" install
  [ "${status}" -eq 0 ]
  ln -sfn "${ORRERY_TOOLS_DIR}/opt/fake-1.0/fake" "${ORRERY_TOOLS_DIR}/bin/fake"
  [[ "$(readlink "${ORRERY_TOOLS_DIR}/bin/fake")" == /* ]]
  run "${TOOLS}" install
  [ "${status}" -eq 0 ]
  [ "$(readlink "${ORRERY_TOOLS_DIR}/bin/fake")" = "../opt/fake-1.0/fake" ]
  [ -x "${ORRERY_TOOLS_DIR}/bin/fake" ]
}

@test "the pins file pins cosign, kyverno and kubectl-cnpg, each with a sha256 and an https url" {
  for t in cosign kyverno kubectl-cnpg; do
    run awk -F'\t' -v t="${t}" '$1==t && $3=="linux-amd64" && $4 ~ /^https:\/\// && $5 ~ /^[0-9a-f]{64}$/ {n++} END {exit n==1 ? 0 : 1}' "${ROOT}/tools/pins.tsv"
    [ "${status}" -eq 0 ]
  done
}

@test "the pins file pins rush 0.11.1 (the parallel runner of bats --jobs), with its sha256 and an https url" {
  run awk -F'\t' '$1=="rush" && $2=="0.11.1" && $3=="linux-amd64" && $4=="https://github.com/shenwei356/rush/releases/download/v0.11.1/rush_linux_amd64.tar.gz" && $5=="1a08baa9f2751c8581f0655fe1aa40a15595ffe70d5f3377d113060329c58fc4" {n++} END {exit n==1 ? 0 : 1}' "${ROOT}/tools/pins.tsv"
  [ "${status}" -eq 0 ]
}

@test "curl time limits: a tool download has 10 s to connect and 300 s in all" {
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  export STUB_CURL_FILE="${A}/fake-bin"
  : > "${BATS_TEST_TMPDIR}/calls"
  run "${TOOLS}" install
  [ "${status}" -eq 0 ]
  grep -qF -- 'curl -fsSL --proto =file --proto-redir =https --connect-timeout 10 --max-time 300 --retry 3 --retry-delay 5 --retry-connrefused -o ' "${BATS_TEST_TMPDIR}/calls"
}

@test "a tool download retries a transient failure with curl's own retry, and never --retry-all-errors" {
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  : > "${BATS_TEST_TMPDIR}/calls"
  STUB_CURL_FILE="${A}/fake-bin" run "${TOOLS}" install
  [ "${status}" -eq 0 ]
  grep -E '^curl ' "${BATS_TEST_TMPDIR}/calls" | grep -qF -- ' --retry 3 --retry-delay 5 --retry-connrefused '
  run ! grep -qF -- '--retry-all-errors' "${BATS_TEST_TMPDIR}/calls"
}

# curl's own --retry skips a reset connection; the script retries exit 35, 52 and 56 twice more (3 tries), 5 s apart. The nosleep stub makes the pause instant.
@test "a reset connection (curl exit 35) is retried once: the download succeeds, with the ⚠ line" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs"
  : > "${BATS_TEST_TMPDIR}/calls"
  STUB_CURL_FILE="${A}/fake-bin" STUB_CURL_EXITS="35 0" run "${TOOLS}" install
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠ download of fake reset (curl exit 35), attempt 2 of 3"* ]]
  [ "$(grep -c '^curl ' "${BATS_TEST_TMPDIR}/calls")" -eq 2 ]
  [ "$("${ORRERY_TOOLS_DIR}/bin/fake")" = fake-tool ]
}

@test "an empty reply (curl exit 52) is retried too" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs"
  : > "${BATS_TEST_TMPDIR}/calls"
  STUB_CURL_FILE="${A}/fake-bin" STUB_CURL_EXITS="52 0" run "${TOOLS}" install
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"curl exit 52"* ]]
  [ "$(grep -c '^curl ' "${BATS_TEST_TMPDIR}/calls")" -eq 2 ]
}

@test "curl exit 56 three times fails after 3 attempts, naming them, and installs nothing" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs"
  : > "${BATS_TEST_TMPDIR}/calls"
  STUB_CURL_FILE="${A}/fake-bin" STUB_CURL_EXITS="56" run "${TOOLS}" install
  [ "${status}" -eq 56 ]
  [[ "${output}" == *"attempt 2 of 3"* ]]
  [[ "${output}" == *"attempt 3 of 3"* ]]
  [[ "${output}" == *"after 3 attempts"* ]]
  [ "$(grep -c '^curl ' "${BATS_TEST_TMPDIR}/calls")" -eq 3 ]
  [ ! -e "${ORRERY_TOOLS_DIR}/bin/fake" ]
  [ ! -e "${ORRERY_TOOLS_DIR}/opt/fake-1.0" ]
}

@test "curl exit 22 (an HTTP 404) fails at once: one call, no retry line" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs"
  : > "${BATS_TEST_TMPDIR}/calls"
  STUB_CURL_FILE="${A}/fake-bin" STUB_CURL_EXITS="22" run "${TOOLS}" install
  [ "${status}" -eq 22 ]
  [[ "${output}" == *"curl exit 22"* ]]
  [[ "${output}" != *"attempt 2 of 3"* ]]
  [ "$(grep -c '^curl ' "${BATS_TEST_TMPDIR}/calls")" -eq 1 ]
}

@test "every attempt passes the same curl arguments" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs"
  : > "${BATS_TEST_TMPDIR}/calls"
  STUB_CURL_FILE="${A}/fake-bin" STUB_CURL_EXITS="35 56 0" run "${TOOLS}" install
  [ "${status}" -eq 0 ]
  [ "$(grep '^curl ' "${BATS_TEST_TMPDIR}/calls" | sort -u | wc -l)" -eq 1 ]
  grep -qF -- 'curl -fsSL --proto =file --proto-redir =https --connect-timeout 10 --max-time 300 --retry 3 --retry-delay 5 --retry-connrefused -o ' "${BATS_TEST_TMPDIR}/calls"
}
