#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0
load lib/stub-path

# scripts/check/gitops-scan.sh. Each test copies scripts/ into its own directory with its own pins, artifacts and gitops/ files; the stubs
# are kubescape (appends its argv to $STUB_CALLS, copies $STUB_KS_JSON to the --output file, exits $STUB_RC_KUBESCAPE, 0 when unset) and
# scripts/addons.sh (render-apps prints one resource unless $STUB_RENDER_FAIL is set). The real kubescape never runs.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  T="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${T}/tools" "${T}/gitops/coredns" "${T}/gitops/cilium-config" "${T}/gitops/gateway/ovh" "${BATS_TEST_TMPDIR}/bin"
  cp -r "${ROOT}/scripts" "${T}/scripts"
  printf '#!/usr/bin/env bash\n[[ -z "${STUB_RENDER_FAIL:-}" ]] || exit 1\nprintf "kind: ConfigMap\\n"\n' > "${T}/scripts/addons.sh"
  chmod +x "${T}/scripts/addons.sh"
  printf '[]\n' > "${T}/gitops/kubescape-exceptions.json"
  : > "${T}/tools/pins.tsv"
  local n d
  for n in nsa mitre inputs; do
    d="${T}/.tools/opt/kubescape-${n}-v9"
    mkdir -p "${d}"
    printf '{"settings":{"postureControlInputs":{"a":["b"]}},"n":"%s"}\n' "${n}" > "${d}/kubescape-${n}"
    printf 'kubescape-%s\tv9\tany\thttps://example.invalid/%s\t%s\n' "${n}" "${n}" "$(sha256sum "${d}/kubescape-${n}" | cut -d' ' -f1)" >> "${T}/tools/pins.tsv"
  done
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "${STUB_CALLS}"\nwhile [[ $# -gt 0 ]]; do [[ "$1" != --output ]] || out="$2"; shift; done\n[[ -z "${STUB_KS_JSON:-}" ]] || cp "${STUB_KS_JSON}" "${out}"\necho "stub kubescape log" >&2\nexit "${STUB_RC_KUBESCAPE:-0}"\n' > "${BATS_TEST_TMPDIR}/bin/kubescape"
  chmod +x "${BATS_TEST_TMPDIR}/bin/kubescape"
  stub_path "${BATS_TEST_TMPDIR}/bin"
  export STUB_CALLS="${BATS_TEST_TMPDIR}/calls"
  : > "${STUB_CALLS}"
  unset CI GITHUB_ACTIONS DRY_RUN STUB_RC_KUBESCAPE STUB_KS_JSON STUB_RENDER_FAIL
  export NO_COLOR=1 TMPDIR="${BATS_TEST_TMPDIR}" ORRERY_TOOLS_DIR="${T}/.tools"
}

# ks_json RESOURCES FAILED_HIGH: the stub's kubescape report: both frameworks, control C-1 (High) failed when FAILED_HIGH is 1, C-2 (Low) passed.
ks_json() {
  STUB_KS_JSON="${BATS_TEST_TMPDIR}/ks.json"
  export STUB_KS_JSON
  jq -n --argjson n "$1" --argjson h "$2" '
    def fw($name): {name: $name, complianceScore: 81.44, ResourceCounters: {passedResources: 3, failedResources: 2},
      controls: {"C-1": {status: (if $h == 1 then "failed" else "passed" end)}, "C-2": {status: "passed"}}};
    {resources: [range($n) | {}], summaryDetails: {controls: {"C-1": {severity: "High"}, "C-2": {severity: "Low"}}, frameworks: [fw("NSA"), fw("MITRE")]}}' > "${STUB_KS_JSON}"
}

@test "gitops-scan.sh: findings are ⚠ lines with the score and the severities, exit 0, one per framework and environment" {
  ks_json 250 1
  run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  grep -qx '⚠ local NSA: compliance score 81.4%, failed controls: 0 critical, 1 high, 0 medium, 0 low (250 resources read)' <<<"${stderr}"
  grep -qx '⚠ ovh MITRE: compliance score 81.4%, failed controls: 0 critical, 1 high, 0 medium, 0 low (250 resources read)' <<<"${stderr}"
  [ "$(grep -c 'scan framework nsa,mitre' "${STUB_CALLS}")" -eq 2 ]
}

@test "gitops-scan.sh: the scan is offline and local: the pinned artifacts, the exceptions, --keep-local, no submit" {
  ks_json 250 0
  run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  grep -q -- "--use-artifacts-from ${T}/.tools/cache/kubescape/artifacts --exceptions gitops/kubescape-exceptions.json --keep-local --fail-on-degraded-config --format json" "${STUB_CALLS}"
  grep -qx '✓ local NSA: compliance score 81.4%, no failed control (250 resources read)' <<<"${stderr}"
  [ "$(jq -c . "${T}/.tools/cache/kubescape/artifacts/controls-inputs.json")" = '{"a":["b"]}' ]
  run ! grep -q -- '--submit' "${STUB_CALLS}"
  [ -f "${T}/.tools/cache/kubescape/artifacts/nsa.json" ] && [ -f "${T}/.tools/cache/kubescape/artifacts/mitre.json" ]
}

@test "gitops-scan.sh: an artifact that is not installed fails, and nothing is scanned" {
  ks_json 250 0
  rm -rf "${T}/.tools/opt/kubescape-mitre-v9"
  run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ kubescape-mitre v9 is not installed (run make tools)' <<<"${stderr}"
  [ ! -s "${STUB_CALLS}" ]
}

@test "gitops-scan.sh: an artifact that does not match its pinned sha256 fails" {
  ks_json 250 0
  echo tampered >> "${T}/.tools/opt/kubescape-nsa-v9/kubescape-nsa"
  run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ kubescape-nsa v9: sha256 "*" is not the pinned "* ]]
  [ ! -s "${STUB_CALLS}" ]
}

@test "gitops-scan.sh: a default_config_inputs file without settings.postureControlInputs fails with its line" {
  ks_json 250 0
  printf '{"settings":{}}\n' > "${T}/.tools/opt/kubescape-inputs-v9/kubescape-inputs"
  sed -i "s/^\(kubescape-inputs\tv9\tany\t[^\t]*\t\).*/\1$(sha256sum "${T}/.tools/opt/kubescape-inputs-v9/kubescape-inputs" | cut -d' ' -f1)/" "${T}/tools/pins.tsv"
  run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ kubescape-inputs: no settings.postureControlInputs object in the pinned file' <<<"${stderr}"
  [ ! -s "${STUB_CALLS}" ]
}

@test "gitops-scan.sh: an exception without a reason fails" {
  ks_json 250 0
  printf '[{"name":"x","policyType":"postureExceptionPolicy"}]\n' > "${T}/gitops/kubescape-exceptions.json"
  run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *'every entry needs a non-empty "reason"'* ]]
}

@test "gitops-scan.sh: an exception with a reason passes and is counted" {
  ks_json 250 0
  printf '[{"name":"x","reason":"upstream chart"}]\n' > "${T}/gitops/kubescape-exceptions.json"
  run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  grep -qx '✓ gitops/kubescape-exceptions.json: 1 exceptions, each with a reason' <<<"${stderr}"
}

@test "gitops-scan.sh: a non-empty exceptions file with a reason on every entry is the file passed to kubescape with --exceptions" {
  ks_json 250 0
  printf '[{"name":"x","reason":"upstream chart"},{"name":"y","reason":"accepted"}]\n' > "${T}/gitops/kubescape-exceptions.json"
  run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  [ "$(grep -c -- '--exceptions gitops/kubescape-exceptions.json ' "${STUB_CALLS}")" -eq 2 ]
}

@test "gitops-scan.sh: a render that fails fails the step, naming the environment" {
  ks_json 250 0
  STUB_RENDER_FAIL=1 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ local: the chart render failed or is empty (see above)' <<<"${stderr}"
  [ ! -s "${STUB_CALLS}" ]
}

@test "gitops-scan.sh: a non-zero exit with a result is a crash and fails" {
  ks_json 250 0
  STUB_RC_KUBESCAPE=3 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"stub kubescape log"* ]]
  [[ "${stderr}" == *"✗ local: kubescape exited 3: the scan did not complete"* ]]
}

@test "gitops-scan.sh: no JSON result fails" {
  STUB_RC_KUBESCAPE=2 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ local: kubescape gave no JSON result (exit 2"* ]]
}

@test "gitops-scan.sh: a scan that read fewer resources than the floor fails" {
  ks_json 3 0
  run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ local: kubescape read 3 resources, at least 150 expected (a render that shrank, or paths it ignored)' <<<"${stderr}"
}

@test "gitops-scan.sh: a framework missing from the result fails" {
  ks_json 250 0
  jq 'del(.summaryDetails.frameworks[] | select(.name == "MITRE"))' "${STUB_KS_JSON}" > "${STUB_KS_JSON}.2"
  STUB_KS_JSON="${STUB_KS_JSON}.2" run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ local: the result has no MITRE framework' <<<"${stderr}"
}

@test "gitops-scan.sh: a framework that evaluated no resource fails" {
  ks_json 250 0
  jq '(.summaryDetails.frameworks[] | select(.name == "NSA") | .ResourceCounters) |= {passedResources: 0, failedResources: 0}' "${STUB_KS_JSON}" > "${STUB_KS_JSON}.2"
  STUB_KS_JSON="${STUB_KS_JSON}.2" run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ local: NSA evaluated no resource' <<<"${stderr}"
}

@test "gitops-scan.sh: kubescape missing: exit 127 naming it" {
  rm "${BATS_TEST_TMPDIR}/bin/kubescape"
  PATH="${BATS_TEST_TMPDIR}/bin:/usr/bin:/bin" run -127 --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [[ "${stderr}" == *kubescape* ]]
}
