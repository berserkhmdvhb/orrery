#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0
load lib/stub-path

# The checkov step of scripts/check/tofu.sh. Each test copies scripts/ into its own directory and puts stubs for tofu and checkov first on
# PATH: the real tools never run. The tofu stub exits 0; the checkov stub appends its argv to $STUB_CALLS, prints the file $STUB_CK_JSON on
# stdout and exits $STUB_RC_CHECKOV (0 when unset).

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  T="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${T}/machines" "${T}/ovh" "${T}/talos" "${BATS_TEST_TMPDIR}/bin"
  cp -r "${ROOT}/scripts" "${T}/scripts"
  : > "${T}/machines/a.tf"
  : > "${T}/ovh/b.tf"
  printf '#!/usr/bin/env bash\nexit 0\n' > "${BATS_TEST_TMPDIR}/bin/tofu"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "${STUB_CALLS}"\n[[ -z "${STUB_CK_JSON:-}" ]] || cat "${STUB_CK_JSON}"\necho "stub checkov stderr" >&2\n[[ "${LOG_LEVEL:-}" != DEBUG ]] || echo "DEBUG failed while parsing file /talos/bad.tf" >&2\nexit "${STUB_RC_CHECKOV:-0}"\n' > "${BATS_TEST_TMPDIR}/bin/checkov"
  chmod +x "${BATS_TEST_TMPDIR}/bin/tofu" "${BATS_TEST_TMPDIR}/bin/checkov"
  stub_path "${BATS_TEST_TMPDIR}/bin"
  export STUB_CALLS="${BATS_TEST_TMPDIR}/calls"
  : > "${STUB_CALLS}"
  unset CI GITHUB_ACTIONS DRY_RUN STUB_RC_CHECKOV STUB_CK_JSON
  export NO_COLOR=1 TMPDIR="${BATS_TEST_TMPDIR}" TF_PLUGIN_CACHE_DIR="${BATS_TEST_TMPDIR}/plugins"
}

# ck_json PASSED FAILED SKIPPED PARSE: the stub's checkov output, the shape of `checkov -o json` (one object, a summary and the results).
ck_json() {
  STUB_CK_JSON="${BATS_TEST_TMPDIR}/ck.json"
  export STUB_CK_JSON
  cat > "${STUB_CK_JSON}" <<JSON
{"summary":{"passed":$1,"failed":$2,"skipped":$3,"parsing_errors":$4,"checkov_version":"9.9.9"},
 "results":{"failed_checks":[$([[ "$2" -eq 0 ]] || printf '{"check_id":"CKV_TEST_1","resource":"aws_thing.this","file_path":"/ovh/x.tf"}')],
            "parsing_errors":[$([[ "$4" -eq 0 ]] || printf '"/talos/bad.tf"')]}}
JSON
}

@test "tofu.sh: checkov clean: a ✓ line with the counts, the scan runs over the repository and skips .tools and tests" {
  ck_json 12 0 2 0
  run --separate-stderr "${T}/scripts/check/tofu.sh"
  [ "${status}" -eq 0 ]
  grep -qx '✓ checkov 9.9.9: 12 passed, 0 failed, 2 skipped, 0 parsing errors' <<<"${stderr}"
  grep -qxF -- '-d . --framework terraform --compact --skip-download --skip-path /\.tools/ --skip-path /tests/ --skip-path \.tftest\.hcl$ --quiet -o json' "${STUB_CALLS}"
}

@test "tofu.sh: a failed check fails the step and lists it" {
  ck_json 12 1 0 0
  STUB_RC_CHECKOV=1 run --separate-stderr "${T}/scripts/check/tofu.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"CKV_TEST_1 aws_thing.this /ovh/x.tf"* ]]
  grep -qx '✗ checkov: 1 failed checks (listed above; fix them or skip one inline with a reason)' <<<"${stderr}"
}

@test "tofu.sh: a file checkov cannot parse fails the step, even with no failed check" {
  ck_json 12 0 0 1
  STUB_RC_CHECKOV=1 run --separate-stderr "${T}/scripts/check/tofu.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"/talos/bad.tf"* ]]
  grep -qx '✗ checkov: 1 files could not be parsed (listed above)' <<<"${stderr}"
}

@test "tofu.sh: a non-zero exit with clean counts fails the step (a crash after the output)" {
  ck_json 12 0 0 0
  STUB_RC_CHECKOV=3 run --separate-stderr "${T}/scripts/check/tofu.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"stub checkov stderr"* ]]
  grep -qx '✗ checkov exited 3 with no failed checks and no parsing errors: the scan did not complete' <<<"${stderr}"
}

@test "tofu.sh: no JSON from checkov fails the step" {
  STUB_RC_CHECKOV=2 run --separate-stderr "${T}/scripts/check/tofu.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ checkov gave no JSON result' <<<"${stderr}"
}

@test "tofu.sh: a scan that saw no checks at all fails (clean counts of zero are not a pass)" {
  ck_json 0 0 0 0
  run --separate-stderr "${T}/scripts/check/tofu.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ checkov scanned no checks at all: the step would pass having looked at nothing' <<<"${stderr}"
}

@test "tofu.sh: checkov missing: exit 127 naming it, and the usage names the checkov step" {
  rm "${BATS_TEST_TMPDIR}/bin/checkov"
  PATH="${BATS_TEST_TMPDIR}/bin:/usr/bin:/bin" run -127 --separate-stderr "${T}/scripts/check/tofu.sh"
  [[ "${stderr}" == *checkov* ]]
  run --separate-stderr "${T}/scripts/check/tofu.sh" -h
  [[ "${output}${stderr}" == *"checkov"* ]]
}

@test "tofu.sh: checkov's JSON as a list (one object per framework) is read through .[0]" {
  ck_json 12 0 2 0
  printf '[%s]\n' "$(cat "${STUB_CK_JSON}")" > "${STUB_CK_JSON}.list"
  STUB_CK_JSON="${STUB_CK_JSON}.list" run --separate-stderr "${T}/scripts/check/tofu.sh"
  [ "${status}" -eq 0 ]
  grep -qx '✓ checkov 9.9.9: 12 passed, 0 failed, 2 skipped, 0 parsing errors' <<<"${stderr}"
}

@test "tofu.sh: an empty JSON file (0 bytes) fails the step with the no-result line" {
  : > "${BATS_TEST_TMPDIR}/empty.json"
  STUB_CK_JSON="${BATS_TEST_TMPDIR}/empty.json" run --separate-stderr "${T}/scripts/check/tofu.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ checkov gave no JSON result' <<<"${stderr}"
}
