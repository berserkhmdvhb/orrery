#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2059 # BATS_* are bats's; single quotes hold script text; printf formats hold the JSON fixture $EXC

bats_require_minimum_version 1.5.0
load lib/stub-path

# scripts/check/gitops-scan.sh. Each test copies scripts/ into its own directory with its own pins, artifacts and gitops/ files; the stubs
# are kubescape (appends its argv to $STUB_CALLS, copies $STUB_KS_JSON to the --output file, exits $STUB_RC_KUBESCAPE, 0 when unset) and
# scripts/addons.sh (render-apps prints a ConfigMap, a ClusterRole and a binding to it, the file $STUB_RENDER_FILE when set, nothing but a failure when $STUB_RENDER_FAIL is set). The real kubescape never runs.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  T="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${T}/tools" "${T}/gitops/coredns" "${T}/gitops/cilium-config" "${T}/gitops/gateway/ovh" "${BATS_TEST_TMPDIR}/bin"
  cp -r "${ROOT}/scripts" "${T}/scripts"
  # the stub renderer and the empty allowlist keep the older tests independent of the built-in role bindings check: the default render holds one ClusterRole and one binding to it
  printf '#!/usr/bin/env bash\n[[ -z "${STUB_RENDER_FAIL:-}" ]] || exit 1\n[[ -z "${STUB_RENDER_FILE:-}" ]] || { cat "${STUB_RENDER_FILE}"; exit 0; }\nprintf "kind: ConfigMap\\n---\\nkind: ClusterRole\\nmetadata: {name: x}\\n---\\nkind: RoleBinding\\nmetadata: {name: y, namespace: z}\\nroleRef: {kind: ClusterRole, name: x}\\nsubjects: []\\n"\n' > "${T}/scripts/addons.sh"
  chmod +x "${T}/scripts/addons.sh"
  printf '[]\n' > "${T}/gitops/kubescape-exceptions.json"
  printf '[]\n' > "${T}/gitops/builtin-role-bindings.json"
  # the body of a valid exception entry (kubescape's postureExceptionPolicy): one control, one literal resource
  EXC='"policyType":"postureExceptionPolicy","actions":["alertOnly"],"resources":[{"designatorType":"Attributes","attributes":{"kind":"Deployment","namespace":"app","name":"web"}}],"posturePolicies":[{"controlID":"C-1"}]'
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
  unset CI GITHUB_ACTIONS DRY_RUN STUB_RC_KUBESCAPE STUB_KS_JSON STUB_RENDER_FAIL STUB_RENDER_FILE
  export NO_COLOR=1 TMPDIR="${BATS_TEST_TMPDIR}" ORRERY_TOOLS_DIR="${T}/.tools"
}

# ks_json RESOURCES FAILED [SEVERITY] [SUBSTATUS]: the stub's kubescape report: both frameworks, control C-1 (SEVERITY, default High) failed when FAILED is 1,
# C-2 (Low) passed. A failed C-1 is on one Deployment, app/web, with kubescape's subStatus SUBSTATUS ("w/exceptions" when an exception covers it).
ks_json() {
  STUB_KS_JSON="${BATS_TEST_TMPDIR}/ks.json"
  export STUB_KS_JSON
  jq -n --argjson n "$1" --argjson h "$2" --arg sev "${3:-High}" --arg sub "${4:-}" '
    def fw($name): {name: $name, complianceScore: 81.44, ResourceCounters: {passedResources: 3, failedResources: 2},
      controls: {"C-1": {status: (if $h == 1 then "failed" else "passed" end)}, "C-2": {status: "passed"}}};
    {resources: ([range($n) | {}] + [{resourceID: "/app/Deployment/web", object: {kind: "Deployment", name: "web", namespace: "app"}}]),
     results: [{resourceID: "/app/Deployment/web", controls: [{controlID: "C-1", name: "Thing one", severity: $sev, status: {status: (if $h == 1 then "failed" else "passed" end), subStatus: $sub}}]}],
     summaryDetails: {controls: {"C-1": {severity: $sev}, "C-2": {severity: "Low"}}, frameworks: [fw("NSA"), fw("MITRE")]}}' > "${STUB_KS_JSON}"
}

@test "gitops-scan.sh: a medium finding is a ⚠ line with the score and the severities, exit 0, one per framework and environment" {
  ks_json 250 1 Medium
  run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  grep -qx '⚠ local NSA: compliance score 81.4%, failed controls: 0 critical, 0 high, 1 medium, 0 low (251 resources read)' <<<"${stderr}"
  grep -qx '⚠ ovh MITRE: compliance score 81.4%, failed controls: 0 critical, 0 high, 1 medium, 0 low (251 resources read)' <<<"${stderr}"
  run ! grep -q '✗' <<<"${stderr}"
  [ "$(grep -c 'scan framework nsa,mitre' "${STUB_CALLS}")" -eq 2 ]
}

@test "gitops-scan.sh: a high finding without an exception is ✗ in every environment, naming control, resource and where to add the exception" {
  ks_json 250 1 High
  run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *'✗ local C-1 Thing one (High): Deployment app/web has no exception: fix it, or add one to gitops/kubescape-exceptions.json with a reason and a reviewBy (docs/operations/troubleshooting.md: "make gitops-scan: <env> C-NNNN <control> (High): <kind> <namespace>/<name> has no exception")'* ]]
  [[ "${stderr}" == *'✗ ovh C-1 Thing one (High): Deployment app/web has no exception'* ]]
}

@test "gitops-scan.sh: a critical finding without an exception is ✗, and every unexcepted resource gets its own line" {
  ks_json 250 1 Critical
  jq '.results += [{resourceID: "/app/Deployment/api", controls: [{controlID: "C-1", name: "Thing one", severity: "Critical", status: {status: "failed"}}]}]
      | .resources += [{resourceID: "/app/Deployment/api", object: {kind: "Deployment", name: "api", namespace: "app"}}]' "${STUB_KS_JSON}" > "${STUB_KS_JSON}.2"
  STUB_KS_JSON="${STUB_KS_JSON}.2" run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *'✗ local C-1 Thing one (Critical): Deployment app/api has no exception'* ]]
  [[ "${stderr}" == *'✗ local C-1 Thing one (Critical): Deployment app/web has no exception'* ]]
}

@test "gitops-scan.sh: the same high finding with an exception (kubescape's w/exceptions) passes with exit 0" {
  ks_json 250 1 High "w/exceptions"
  printf '[{"name":"C-1 web",'"${EXC}"',"reason":"upstream chart","reviewBy":"2027-06-16"}]\n' > "${T}/gitops/kubescape-exceptions.json"
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  run ! grep -q '✗' <<<"${stderr}"
}

@test "gitops-scan.sh: the severity is the report's own field, not a band guessed from anything else" {
  ks_json 250 1 Low
  run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  grep -qx '⚠ local NSA: compliance score 81.4%, failed controls: 0 critical, 0 high, 0 medium, 1 low (251 resources read)' <<<"${stderr}"
}

@test "gitops-scan.sh: a report without results is ✗ naming the environment, not a clean pass" {
  ks_json 250 1 High
  jq 'del(.results)' "${STUB_KS_JSON}" > "${STUB_KS_JSON}.2"
  STUB_KS_JSON="${STUB_KS_JSON}.2" run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ local: the report has no results to check for high and critical findings (a format change, or a partial report)' <<<"${stderr}"
  grep -qx '✗ ovh: the report has no results to check for high and critical findings (a format change, or a partial report)' <<<"${stderr}"
}

@test "gitops-scan.sh: a failed control with no severity, or one that is not critical, high, medium or low, is ✗ naming the control" {
  ks_json 250 1 High
  jq 'del(.results[].controls[].severity) | del(.summaryDetails.controls["C-1"].severity)' "${STUB_KS_JSON}" > "${STUB_KS_JSON}.2"
  STUB_KS_JSON="${STUB_KS_JSON}.2" run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ local C-1 Thing one: failed with no severity or one that is not critical, high, medium or low ("" is not gated): the gate cannot rank it' <<<"${stderr}"
  jq '.results[].controls[].severity = "Urgent"' "${STUB_KS_JSON}" > "${STUB_KS_JSON}.3"
  STUB_KS_JSON="${STUB_KS_JSON}.3" run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ ovh C-1 Thing one: failed with no severity or one that is not critical, high, medium or low ("Urgent" is not gated): the gate cannot rank it' <<<"${stderr}"
}

@test "gitops-scan.sh: an exception that no report applied is a ⚠ (not ✗), and one the report names is not" {
  ks_json 250 1 High "w/exceptions"
  printf '[{"name":"C-1 web",'"${EXC}"',"reason":"upstream chart","reviewBy":"2027-06-16"}]\n' > "${T}/gitops/kubescape-exceptions.json"
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  grep -qx '⚠ exception C-1 Deployment app/web ("C-1 web") matches no resource in either environment' <<<"${stderr}"
  jq '.results[].controls[].rules = [{name: "r", status: "failed", exception: [{name: "C-1 web"}]}]' "${STUB_KS_JSON}" > "${STUB_KS_JSON}.2"
  STUB_KS_JSON="${STUB_KS_JSON}.2" ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  run ! grep -q 'matches no resource' <<<"${stderr}"
}

@test "gitops-scan.sh: an exception that is too wide or malformed is ✗ naming the entry" {
  ks_json 250 0
  local bad
  for bad in \
    '"name":"a","policyType":"postureExceptionPolicy","resources":[{"designatorType":"Attributes","attributes":{"kind":"Deployment","name":"web.*"}}],"posturePolicies":[{"controlID":"C-1"}]|"a" has a regular expression in resources[0].attributes.name: only literals are allowed' \
    '"name":"a","policyType":"postureExceptionPolicy","resources":[{"designatorType":"Attributes","attributes":{"kind":"Deployment","namespace":".*","name":"web"}}],"posturePolicies":[{"controlID":"C-1"}]|"a" has a regular expression in resources[0].attributes.namespace: only literals are allowed' \
    '"name":"a","policyType":"postureExceptionPolicy","resources":[{"designatorType":"Attributes","attributes":{"kind":"Deployment","name":"web"}}],"posturePolicies":[{"controlID":"C-1"},{"controlID":"C-2"}]|"a" must name exactly one posturePolicies[].controlID' \
    '"name":"a","policyType":"postureExceptionPolicy","resources":[{"designatorType":"Attributes","attributes":{"kind":"Deployment","name":"web"}}],"posturePolicies":[{}]|"a" must name exactly one posturePolicies[].controlID' \
    '"name":"a","policyType":"postureExceptionPolicy","resources":[{"designatorType":"Attributes","attributes":{"name":"web"}}],"posturePolicies":[{"controlID":"C-1"}]|"a" needs a kind and a name in resources[0].attributes' \
    '"name":"a","policyType":"postureExceptionPolicy","resources":[{"designatorType":"Attributes","attributes":{"kind":"Deployment","name":"web","labels":"x"}}],"posturePolicies":[{"controlID":"C-1"}]|"a" has resources[0].attributes keys other than kind, namespace and name' \
    '"name":"a","policyType":"postureExceptionPolicy","resources":[{"designatorType":"Attributes","attributes":{"kind":"Deployment","name":"web"}}],"posturePolicies":[{"controlID":"C-1"}]|"a" needs a namespace in resources[0].attributes (kind Deployment is namespaced)' \
    '"name":"a","policyType":"postureExceptionPolicy","resources":[{"designatorType":"Attributes","attributes":{"kind":"ConfigMap","namespace":"app","name":"kube-root-ca.crt"}}],"posturePolicies":[{"controlID":"C-1"}]|"a" has an unescaped "." in resources[0].attributes.name: write \\. for a dot' \
    '"name":"a","policyType":"postureExceptionPolicy","resources":[{"designatorType":"Attributes","attributes":{"kind":"Deployment","namespace":7,"name":"web"}}],"posturePolicies":[{"controlID":"C-1"}]|"a" has a non-string value in resources[0].attributes.namespace' \
    '"name":"a","policyType":"postureExceptionPolicy","resources":[],"posturePolicies":[{"controlID":"C-1"}]|"a" needs at least one resource'; do
    printf '[{%s,"reason":"r","reviewBy":"2027-06-16"}]\n' "${bad%%|*}" > "${T}/gitops/kubescape-exceptions.json"
    ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
    [ "${status}" -eq 1 ]
    [[ "${stderr}" == *"✗ gitops/kubescape-exceptions.json: ${bad#*|}"* ]]
  done
}

@test "gitops-scan.sh: a cluster-scoped kind needs no namespace, and : and an escaped dot are literal" {
  ks_json 250 0
  printf '[{"name":"a","policyType":"postureExceptionPolicy","resources":[{"designatorType":"Attributes","attributes":{"kind":"ClusterRole","name":"system:node"}},{"designatorType":"Attributes","attributes":{"kind":"ConfigMap","namespace":"app","name":"kube-root-ca\\\\.crt"}}],"posturePolicies":[{"controlID":"C-1"}],"reason":"r","reviewBy":"2027-06-16"}]\n' > "${T}/gitops/kubescape-exceptions.json"
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  grep -qx '✓ gitops/kubescape-exceptions.json: 1 exceptions, each with a reason, a reviewBy and a narrow, literal resource' <<<"${stderr}"
}

@test "gitops-scan.sh: .* is allowed in an exception for C-0270 only" {
  ks_json 250 0
  printf '[{"name":"cpu","policyType":"postureExceptionPolicy","resources":[{"designatorType":"Attributes","attributes":{"kind":".*","namespace":".*","name":".*"}}],"posturePolicies":[{"controlID":"C-0270"}],"reason":"DECISIONS 2026-12-16","reviewBy":"2027-06-16"}]\n' > "${T}/gitops/kubescape-exceptions.json"
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  printf '[{"name":"mem","policyType":"postureExceptionPolicy","resources":[{"designatorType":"Attributes","attributes":{"kind":".*","namespace":".*","name":".*"}}],"posturePolicies":[{"controlID":"C-0271"}],"reason":"r","reviewBy":"2027-06-16"}]\n' > "${T}/gitops/kubescape-exceptions.json"
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *'"mem" has a regular expression in resources[0].attributes.kind: only literals are allowed'* ]]
}

@test "gitops-scan.sh: the scan is offline and local: the pinned artifacts, the exceptions, --keep-local, no submit" {
  ks_json 250 0
  run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  grep -q -- "--use-artifacts-from ${T}/.tools/cache/kubescape/artifacts --exceptions gitops/kubescape-exceptions.json --keep-local --fail-on-degraded-config --format json" "${STUB_CALLS}"
  grep -qx '✓ local NSA: compliance score 81.4%, no failed control (251 resources read)' <<<"${stderr}"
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
  printf '[{"name":"x","policyType":"postureExceptionPolicy","reviewBy":"2027-06-16"}]\n' > "${T}/gitops/kubescape-exceptions.json"
  run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *'every entry needs a non-empty "reason"'* ]]
}

@test "gitops-scan.sh: an exception without a reviewBy, or with one that is not a date, fails" {
  ks_json 250 0
  printf '[{"name":"x",'"${EXC}"',"reason":"upstream chart"}]\n' > "${T}/gitops/kubescape-exceptions.json"
  run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *'and a "reviewBy" date (YYYY-MM-DD)'* ]]
  printf '[{"name":"x",'"${EXC}"',"reason":"upstream chart","reviewBy":"2027-13-45"}]\n' > "${T}/gitops/kubescape-exceptions.json"
  run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *'"x" has reviewBy 2027-13-45, which is not a date'* ]]
}

@test "gitops-scan.sh: an exception past its reviewBy fails, naming it; on the day itself it still holds" {
  ks_json 250 0
  printf '[{"name":"x",'"${EXC}"',"reason":"upstream chart","reviewBy":"2027-01-31"}]\n' > "${T}/gitops/kubescape-exceptions.json"
  ORRERY_TODAY=2027-02-01 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *'✗ gitops/kubescape-exceptions.json: "x" is past its reviewBy 2027-01-31 (today 2027-02-01)'* ]]
  ORRERY_TODAY=2027-01-31 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
}

@test "gitops-scan.sh: an exception due within 30 days is a ⚠ naming it, exit 0; one 31 days out is not" {
  ks_json 250 0
  printf '[{"name":"x",'"${EXC}"',"reason":"upstream chart","reviewBy":"2027-01-31"}]\n' > "${T}/gitops/kubescape-exceptions.json"
  ORRERY_TODAY=2027-01-01 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  grep -qx '⚠ gitops/kubescape-exceptions.json: "x" is due for review by 2027-01-31 (within 30 days)' <<<"${stderr}"
  ORRERY_TODAY=2026-12-31 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  run ! grep -q 'due for review' <<<"${stderr}"
}

@test "gitops-scan.sh: ORRERY_TODAY is a test seam: refused (exit 2) when bats is not running the script" {
  ks_json 250 0
  BATS_TEST_FILENAME='' ORRERY_TODAY=2027-01-01 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *'ORRERY_TODAY is a test seam'* ]]
}

@test "gitops-scan.sh: an exception with a reason and a reviewBy passes and is counted" {
  ks_json 250 0
  printf '[{"name":"x",'"${EXC}"',"reason":"upstream chart","reviewBy":"2027-06-16"}]\n' > "${T}/gitops/kubescape-exceptions.json"
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  grep -qx '✓ gitops/kubescape-exceptions.json: 1 exceptions, each with a reason, a reviewBy and a narrow, literal resource' <<<"${stderr}"
}

@test "gitops-scan.sh: a non-empty exceptions file with a reason on every entry is the file passed to kubescape with --exceptions" {
  ks_json 250 0
  printf '[{"name":"x",'"${EXC}"',"reason":"upstream chart","reviewBy":"2027-06-16"},{"name":"y",'"${EXC}"',"reason":"accepted","reviewBy":"2027-06-16"}]\n' > "${T}/gitops/kubescape-exceptions.json"
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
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
  ks_json 2 0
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

@test "gitops-scan.sh: the ✗ for a namespaced kind says where a cluster-scoped kind is added" {
  ks_json 250 0
  printf '[{"name":"a","policyType":"postureExceptionPolicy","resources":[{"designatorType":"Attributes","attributes":{"kind":"Widget","name":"w"}}],"posturePolicies":[{"controlID":"C-1"}],"reason":"r","reviewBy":"2027-06-16"}]\n' > "${T}/gitops/kubescape-exceptions.json"
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *'(kind Widget is namespaced): if Widget is cluster-scoped, add it to cluster_kinds in scripts/check/gitops-scan.sh'* ]]
}

@test "gitops-scan.sh: ClusterIssuer, ClusterPolicy, GatewayClass, CiliumClusterwideNetworkPolicy and VolumeSnapshotClass are cluster-scoped, so need no namespace" {
  ks_json 250 0
  local k res=''
  for k in ClusterIssuer ClusterPolicy GatewayClass CiliumClusterwideNetworkPolicy VolumeSnapshotClass; do
    res+='{"designatorType":"Attributes","attributes":{"kind":"'"${k}"'","name":"x"}},'
  done
  printf '[{"name":"a","policyType":"postureExceptionPolicy","resources":[%s],"posturePolicies":[{"controlID":"C-1"}],"reason":"r","reviewBy":"2027-06-16"}]\n' "${res%,}" > "${T}/gitops/kubescape-exceptions.json"
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  run ! grep -q 'needs a namespace' <<<"${stderr}"
}

@test "gitops-scan.sh: a jq that crashes while reading the applied names is a ✗ naming the environment, not a silent skip" {
  ks_json 250 0
  printf '#!/usr/bin/env bash\n[[ "$*" != "-s -c ." ]] || exit 1\nexec "%s" "$@"\n' "$(command -v jq)" > "${BATS_TEST_TMPDIR}/bin/jq"
  chmod +x "${BATS_TEST_TMPDIR}/bin/jq"
  printf '[{"name":"C-1 web",'"${EXC}"',"reason":"upstream chart","reviewBy":"2027-06-16"}]\n' > "${T}/gitops/kubescape-exceptions.json"
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ local: could not read the applied resource names ("*"applied-local.txt), so the stale-exception check did not run"* ]]
}

# render_bindings: the stub's render (STUB_RENDER_FILE): a ClusterRole the render defines (mine) and bindings to it and to built-in roles, every subject kind.
render_bindings() {
  STUB_RENDER_FILE="${BATS_TEST_TMPDIR}/render.yaml"
  export STUB_RENDER_FILE
  cat > "${STUB_RENDER_FILE}" <<'EOY'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: mine}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: crb-sa}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: cluster-admin}
subjects:
  - {kind: ServiceAccount, namespace: ns1, name: sa1}
  - {kind: User, name: alice}
  - {kind: Group, name: ops}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: rb-sa, namespace: ns2}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: edit}
subjects:
  - {kind: ServiceAccount, namespace: ns2, name: sa2}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: crb-mine}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: mine}
subjects:
  - {kind: ServiceAccount, namespace: ns3, name: sa3}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: rb-role, namespace: ns4}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: cluster-admin}
subjects:
  - {kind: ServiceAccount, namespace: ns4, name: sa4}
EOY
}

# allow_all: gitops/builtin-role-bindings.json with the four pairs render_bindings binds to a built-in role.
allow_all() {
  jq -n '[{role: "cluster-admin", kind: "ServiceAccount", namespace: "ns1", name: "sa1"}, {role: "cluster-admin", kind: "User", name: "alice"},
    {role: "cluster-admin", kind: "Group", name: "ops"}, {role: "edit", kind: "ServiceAccount", namespace: "ns2", name: "sa2"}]
    | map(. + {reason: "r", reviewBy: "2027-06-16"})' > "${T}/gitops/builtin-role-bindings.json"
}

@test "gitops-scan.sh: every binding to a role the render does not define is in the file: User, Group, ServiceAccount and a RoleBinding count, and a render-defined role or a Role is ignored" {
  ks_json 250 0
  render_bindings
  allow_all
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  grep -qx "✓ gitops/builtin-role-bindings.json: 4 bindings to roles the scanned objects don't define, each named with a reason (local 4, ovh 4)" <<<"${stderr}"
  run ! grep -q '⚠ gitops/builtin-role-bindings.json' <<<"${stderr}"
}

@test "gitops-scan.sh: a pair missing from the file is ✗ naming the role, the subject and the binding, in each environment" {
  ks_json 250 0
  render_bindings
  allow_all
  jq 'map(select(.name != "alice" and .name != "sa2"))' "${T}/gitops/builtin-role-bindings.json" > "${T}/x" && mv "${T}/x" "${T}/gitops/builtin-role-bindings.json"
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *'✗ local: User alice is bound to cluster-admin, a role the render does not define, by ClusterRoleBinding crb-sa, and is not in gitops/builtin-role-bindings.json'* ]]
  [[ "${stderr}" == *'✗ ovh: ServiceAccount ns2/sa2 is bound to edit, a role the render does not define, by RoleBinding ns2/rb-sa, and is not in'* ]]
  run ! grep -q 'sa3\|sa4\|ops is bound' <<<"${stderr}"
  run ! grep -q '✓ gitops/builtin-role-bindings.json' <<<"${stderr}"
}

@test "gitops-scan.sh: an entry that no render binds is a ⚠ (stale), not ✗" {
  ks_json 250 0
  render_bindings
  allow_all
  jq '. + [{role: "view", kind: "Group", name: "gone", reason: "r", reviewBy: "2027-06-16"}]' "${T}/gitops/builtin-role-bindings.json" > "${T}/x" && mv "${T}/x" "${T}/gitops/builtin-role-bindings.json"
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  grep -qx '⚠ gitops/builtin-role-bindings.json: view Group gone matches no binding in either environment (stale)' <<<"${stderr}"
}

@test "gitops-scan.sh: a malformed built-in binding entry is ✗" {
  ks_json 250 0
  local bad
  for bad in \
    '{"role":"view","kind":"Group","name":"g","reviewBy":"2027-06-16"}|"g" must have exactly the keys' \
    '{"role":"view","kind":"Group","name":"g","reason":"r","reviewBy":"2027-06-16","extra":"x"}|"g" must have exactly the keys' \
    '{"role":"view","kind":"ServiceAccount","name":"g","reason":"r","reviewBy":"2027-06-16"}|"g" must have exactly the keys' \
    '{"role":"view","kind":"User","namespace":"n","name":"g","reason":"r","reviewBy":"2027-06-16"}|"g" must have exactly the keys' \
    '{"role":"view","kind":"Group","name":"g","reason":"","reviewBy":"2027-06-16"}|"g" has an empty or non-string reason' \
    '{"role":"view","kind":"Pod","name":"g","reason":"r","reviewBy":"2027-06-16"}|"g" has a kind that is not ServiceAccount, User or Group' \
    '{"role":"view","kind":"Group","name":"g","reason":"r","reviewBy":"soon"}|"g" needs a reviewBy date (YYYY-MM-DD)' \
    '{"role":"view","kind":"Group","name":"g","reason":"r","reviewBy":"2027-13-45"}|"g" has reviewBy 2027-13-45, which is not a date'; do
    printf '[%s]\n' "${bad%%|*}" > "${T}/gitops/builtin-role-bindings.json"
    ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
    [ "${status}" -eq 1 ]
    [[ "${stderr}" == *"✗ gitops/builtin-role-bindings.json: ${bad#*|}"* ]]
  done
  printf '{}\n' > "${T}/gitops/builtin-role-bindings.json"
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *'✗ gitops/builtin-role-bindings.json: must be a JSON array'* ]]
}

@test "gitops-scan.sh: a built-in binding entry past its reviewBy is ✗, one within 30 days is a ⚠" {
  ks_json 250 0
  printf '[{"role":"view","kind":"Group","name":"g","reason":"r","reviewBy":"2026-12-16"}]\n' > "${T}/gitops/builtin-role-bindings.json"
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *'✗ gitops/builtin-role-bindings.json: "g" is past its reviewBy 2026-12-16 (today 2026-12-17)'* ]]
  printf '[{"role":"view","kind":"Group","name":"g","reason":"r","reviewBy":"2027-01-16"}]\n' > "${T}/gitops/builtin-role-bindings.json"
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *'⚠ gitops/builtin-role-bindings.json: "g" is due for review by 2027-01-16 (within 30 days)'* ]]
}

@test "gitops-scan.sh: the plain manifests are read too: a binding there to a built-in role is ✗ naming it, one to a ClusterRole defined in them is ignored, and so is a render binding to a role only they define" {
  ks_json 250 0
  render_bindings
  allow_all
  cat >> "${BATS_TEST_TMPDIR}/render.yaml" <<'EOY'
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: crb-plain-defined}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: plain-role}
subjects:
  - {kind: ServiceAccount, namespace: ns5, name: sa5}
EOY
  cat > "${T}/gitops/coredns/rbac.yaml" <<'EOY'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: plain-role}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: plain-ok}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: plain-role}
subjects:
  - {kind: ServiceAccount, namespace: ns6, name: sa6}
EOY
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  grep -qx "✓ gitops/builtin-role-bindings.json: 4 bindings to roles the scanned objects don't define, each named with a reason (local 4, ovh 4)" <<<"${stderr}"
  cat >> "${T}/gitops/coredns/rbac.yaml" <<'EOY'
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: plain-bad}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: cluster-admin}
subjects:
  - {kind: ServiceAccount, namespace: ns7, name: sa7}
EOY
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *'✗ local: ServiceAccount ns7/sa7 is bound to cluster-admin, a role the render does not define, by ClusterRoleBinding plain-bad, and is not in'* ]]
  [[ "${stderr}" == *'✗ ovh: ServiceAccount ns7/sa7 is bound to cluster-admin'* ]]
  run ! grep -q 'sa5\|sa6' <<<"${stderr}"
}

# render_only KIND...: the stub render holds only the named kind(s): "role" a ClusterRole, "binding" a RoleBinding to a built-in role.
render_only() {
  STUB_RENDER_FILE="${BATS_TEST_TMPDIR}/render.yaml"
  export STUB_RENDER_FILE
  : > "${STUB_RENDER_FILE}"
  local k
  for k in "$@"; do
    case "${k}" in
      role) printf 'kind: ClusterRole\nmetadata: {name: mine}\n---\n' >> "${STUB_RENDER_FILE}" ;;
      binding) printf 'kind: RoleBinding\nmetadata: {name: b, namespace: n}\nroleRef: {kind: ClusterRole, name: view}\nsubjects: [{kind: User, name: u}]\n---\n' >> "${STUB_RENDER_FILE}" ;;
      *) printf 'kind: ConfigMap\n---\n' >> "${STUB_RENDER_FILE}" ;;
    esac
  done
}

@test "gitops-scan.sh: objects with no ClusterRole, or no binding, are ✗ in each environment: a read that saw nothing never passes" {
  ks_json 250 0
  local what
  for what in "role" "binding" "other"; do
    render_only "${what}"
    ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
    [ "${status}" -eq 1 ]
    grep -qx '✗ local: no ClusterRole or binding found in the scanned objects' <<<"${stderr}"
    grep -qx '✗ ovh: no ClusterRole or binding found in the scanned objects' <<<"${stderr}"
    run ! grep -q '✓ gitops/builtin-role-bindings.json' <<<"${stderr}"
  done
}

@test "gitops-scan.sh: a yq that fails, or a malformed render document, is ✗ naming the environment" {
  ks_json 250 0
  mkdir -p "${BATS_TEST_TMPDIR}/yqbin"
  printf '#!/usr/bin/env bash\nexit 1\n' > "${BATS_TEST_TMPDIR}/yqbin/yq"
  chmod +x "${BATS_TEST_TMPDIR}/yqbin/yq"
  (
    stub_path "${BATS_TEST_TMPDIR}/yqbin"
    ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
    [ "${status}" -eq 1 ]
    [[ "${stderr}" == *'✗ local: the bindings to built-in roles could not be read'* ]]
    [[ "${stderr}" == *'✗ ovh: the bindings to built-in roles could not be read'* ]]
  )
  STUB_RENDER_FILE="${BATS_TEST_TMPDIR}/render.yaml"
  export STUB_RENDER_FILE
  printf 'kind: [unclosed\n' > "${STUB_RENDER_FILE}"
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *'✗ local: the bindings to built-in roles could not be read'* ]]
}

@test "gitops-scan.sh: a missing gitops/builtin-role-bindings.json is ✗, named" {
  ks_json 250 0
  rm "${T}/gitops/builtin-role-bindings.json"
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ gitops/builtin-role-bindings.json is missing' <<<"${stderr}"
}

@test "gitops-scan.sh: a binding and a ClusterRole inside a List document count" {
  ks_json 250 0
  STUB_RENDER_FILE="${BATS_TEST_TMPDIR}/render.yaml"
  export STUB_RENDER_FILE
  cat > "${STUB_RENDER_FILE}" <<'EOY'
apiVersion: v1
kind: List
items:
  - {apiVersion: rbac.authorization.k8s.io/v1, kind: ClusterRole, metadata: {name: mine}}
  - apiVersion: rbac.authorization.k8s.io/v1
    kind: ClusterRoleBinding
    metadata: {name: in-list}
    roleRef: {kind: ClusterRole, name: edit}
    subjects: [{kind: Group, name: listed}]
  - apiVersion: rbac.authorization.k8s.io/v1
    kind: ClusterRoleBinding
    metadata: {name: in-list-mine}
    roleRef: {kind: ClusterRole, name: mine}
    subjects: [{kind: Group, name: other}]
EOY
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *'✗ local: Group listed is bound to edit, a role the render does not define, by ClusterRoleBinding in-list'* ]]
  run ! grep -q 'Group other' <<<"${stderr}"
}

@test "gitops-scan.sh: a duplicate entry is ✗, named; a bad date does not hide a missing pair" {
  ks_json 250 0
  render_bindings
  allow_all
  jq '. + [.[0]]' "${T}/gitops/builtin-role-bindings.json" > "${T}/x" && mv "${T}/x" "${T}/gitops/builtin-role-bindings.json"
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ gitops/builtin-role-bindings.json: cluster-admin ServiceAccount ns1/sa1 is listed more than once' <<<"${stderr}"
  allow_all
  jq 'map(select(.name != "alice")) | .[0].reviewBy = "2026-12-16"' "${T}/gitops/builtin-role-bindings.json" > "${T}/x" && mv "${T}/x" "${T}/gitops/builtin-role-bindings.json"
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *'is past its reviewBy 2026-12-16'* ]]
  [[ "${stderr}" == *'✗ local: User alice is bound to cluster-admin'* ]]
}

@test "gitops-scan.sh: plain manifests with a ClusterRole and a binding do not stand in for a chart render that holds none" {
  ks_json 250 0
  render_only other
  cat > "${T}/gitops/coredns/rbac.yaml" <<'EOY'
kind: ClusterRole
metadata: {name: plain-role}
---
kind: ClusterRoleBinding
metadata: {name: plain-ok}
roleRef: {kind: ClusterRole, name: plain-role}
subjects: [{kind: Group, name: g}]
EOY
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ local: the chart render holds no ClusterRole or binding' <<<"${stderr}"
  grep -qx '✗ ovh: the chart render holds no ClusterRole or binding' <<<"${stderr}"
}

@test "gitops-scan.sh: the items of a kind that ends in List but is not a RBAC list are not read as bindings" {
  ks_json 250 0
  render_bindings
  allow_all
  cat >> "${BATS_TEST_TMPDIR}/render.yaml" <<'EOY'
---
kind: WidgetList
items:
  - kind: ClusterRoleBinding
    metadata: {name: hidden}
    roleRef: {kind: ClusterRole, name: cluster-admin}
    subjects: [{kind: Group, name: hidden}]
EOY
  ORRERY_TODAY=2026-12-17 run --separate-stderr "${T}/scripts/check/gitops-scan.sh"
  [ "${status}" -eq 0 ]
  run ! grep -q 'hidden' <<<"${stderr}"
}
