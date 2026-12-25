#!/usr/bin/env bash
# kubescape (NSA and MITRE) over the rendered chart-backed Applications and the plain manifests under gitops/, for local and ovh. Gate: a high or critical finding without an exception is ✗; medium and low are ⚠.
# Usage: scripts/check/gitops-scan.sh [-q]
# Environment: ORRERY_TOOLS_DIR, ORRERY_TODAY (tests only)
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  cat <<'EOS'
gitops-scan.sh: kubescape over what Argo CD will apply. A check script (CI runs it through `make gitops-scan`; it needs network for the chart pulls only).

Usage: scripts/check/gitops-scan.sh [-q]
       scripts/check/gitops-scan.sh -h

Per environment (local, then ovh): the render of every chart-backed Application (scripts/addons.sh render-apps) and the plain manifests under
gitops/ go to `kubescape scan framework nsa,mitre`, offline: the control artifacts are the pinned files of tools/pins.tsv (kubescape-nsa,
kubescape-mitre, kubescape-inputs; make tools installs them), checked against their sha256 and copied into .tools/cache/kubescape/artifacts,
with --keep-local (no upload) and a HOME inside .tools/cache/kubescape. Exceptions are in gitops/kubescape-exceptions.json (kubescape's own
postureExceptionPolicy format plus a "reason" and a "reviewBy" date, YYYY-MM-DD, on every entry).
One ⚠ line per framework and environment (the compliance score and the failed controls by severity). Then one ✗ line per failed control of high
or critical severity (the report's own severity field) and resource that no exception covers, all of them, each naming the environment, the control,
the resource and where to add the exception. Medium and low findings never fail the run. An exception whose reviewBy is within 30 days is a ⚠
naming it; one whose reviewBy is past is ✗. The full JSON report of each environment is .tools/cache/kubescape/report-<env>.json.
It fails on a missing render, a missing or altered artifact, an exceptions file with an entry that has no reason or no valid reviewBy, a run that
crashed, no JSON result, a framework missing from the result, or fewer scanned resources than the floor (a scan that saw nothing).

Environment:
  ORRERY_TOOLS_DIR  where make tools installed the pins (default ./.tools)
  ORRERY_TODAY      a date (YYYY-MM-DD) for the reviewBy checks; honoured only under bats, refused (exit 2) anywhere else
Examples:
  make gitops-scan
EOS
  help_common
}
parse_args "$@"
need_cmd kubescape jq yq

cd "${REPO_ROOT}"
run_banner "gitops-scan"
banner "gitops-scan" "kubescape NSA and MITRE over the rendered manifests (fails on high and critical without an exception)"

tools_dir="${ORRERY_TOOLS_DIR:-${REPO_ROOT}/.tools}"
cache="${tools_dir}/cache/kubescape"
exceptions="gitops/kubescape-exceptions.json"
# The floor: the fewest resources kubescape must read in one environment's scan. A render that shrank, or paths it ignored, then fails
# instead of scoring nothing.
# 209 measured on 2026-12-16; the floor catches an empty or partial render, not a chart bump.
FLOOR_RESOURCES=150
mkdir -p "${cache}/home"

# pin_field NAME N: field N (2 version, 5 sha256) of the pin row NAME in tools/pins.tsv.
pin_field() { awk -F'\t' -v n="$1" -v c="$2" '!/^#/ && $1==n {print $c; exit}' "${REPO_ROOT}/tools/pins.tsv"; }

# artifacts: the three pinned data files, verified, as the files kubescape reads from --use-artifacts-from.
artifacts() {
  local n ver want got f ok=1
  rm -rf "${cache}/artifacts"
  mkdir -p "${cache}/artifacts"
  for n in nsa mitre inputs; do
    ver="$(pin_field "kubescape-${n}" 2)"
    want="$(pin_field "kubescape-${n}" 5)"
    f="${tools_dir}/opt/kubescape-${n}-${ver}/kubescape-${n}"
    if [[ -z "${ver}" || -z "${want}" ]]; then
      fail "kubescape-${n}: no pin in tools/pins.tsv"
      ok=0
    elif [[ ! -f "${f}" ]]; then
      fail "kubescape-${n} ${ver} is not installed (run make tools)"
      ok=0
    else
      got="$(sha256sum "${f}" | cut -d' ' -f1)"
      if [[ "${got}" != "${want}" ]]; then
        fail "kubescape-${n} ${ver}: sha256 ${got} is not the pinned ${want}; run make tools again"
        ok=0
      fi
    fi
  done
  [[ "${ok}" == 1 ]] || return 1
  local d="${tools_dir}/opt/kubescape"
  cp "${d}-nsa-$(pin_field kubescape-nsa 2)/kubescape-nsa" "${cache}/artifacts/nsa.json"
  cp "${d}-mitre-$(pin_field kubescape-mitre 2)/kubescape-mitre" "${cache}/artifacts/mitre.json"
  # the release's default_config_inputs holds the controls' inputs under settings.postureControlInputs; kubescape reads that object alone
  if ! jq -e '.settings.postureControlInputs | select(type == "object")' "${d}-inputs-$(pin_field kubescape-inputs 2)/kubescape-inputs" >"${cache}/artifacts/controls-inputs.json" 2>/dev/null; then
    fail "kubescape-inputs: no settings.postureControlInputs object in the pinned file"
    return 1
  fi
  pass "control artifacts verified (nsa, mitre, inputs of regolibrary $(pin_field kubescape-nsa 2))"
}

# today: today's date (UTC). ORRERY_TODAY is a test seam: honoured only when bats runs the script (BATS_TEST_FILENAME is set), refused otherwise.
today() {
  if [[ -z "${ORRERY_TODAY:-}" ]]; then
    date -u +%F
  elif [[ -n "${BATS_TEST_FILENAME:-}" ]]; then
    printf '%s\n' "${ORRERY_TODAY}"
  else
    die "${G_FAIL} ORRERY_TODAY is a test seam and is refused outside the tests" 2
  fi
}

# review_dates FILE: reads "name<TAB>reviewBy" lines on stdin. A reviewBy that is not a date or is in the past is ✗ (returns 1), one within 30 days ⚠.
review_dates() {
  local file="$1" now soon name by ok=0
  now="$(today)" || exit "$?" # not under set -e here: the callers use ||, so a refusal must leave on its own
  soon="$(date -u -d "${now} +30 days" +%F)" || {
    fail "${file}: could not work out the date 30 days from ${now}"
    return 1
  }
  while IFS=$'\t' read -r name by; do
    [[ -n "${name}" ]] || continue
    if ! date -u -d "${by}" +%F >/dev/null 2>&1; then
      fail "${file}: \"${name}\" has reviewBy ${by}, which is not a date"
      ok=1
    elif [[ "${by}" < "${now}" ]]; then
      fail "${file}: \"${name}\" is past its reviewBy ${by} (today ${now}): fix the finding or review the exception and move the date"
      ok=1
    elif [[ "${by}" < "${soon}" || "${by}" == "${soon}" ]]; then
      alert "${file}: \"${name}\" is due for review by ${by} (within 30 days)"
    fi
  done
  return "${ok}"
}

# exceptions_ok: a JSON array in which every entry has a non-empty reason and a reviewBy date; a reviewBy in the past is ✗, one within 30 days ⚠.
exceptions_ok() {
  local ok=1 n problems dates line
  if [[ ! -f "${exceptions}" ]]; then
    fail "${exceptions} is missing"
    return 0
  elif ! jq -e 'type == "array" and all(.[]; ((.reason // "") | type == "string" and length > 0) and ((.reviewBy // "") | type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")))' "${exceptions}" >/dev/null 2>&1; then
    fail "${exceptions} must be a JSON array and every entry needs a non-empty \"reason\" and a \"reviewBy\" date (YYYY-MM-DD)"
    return 0
  fi
  # cluster_kinds: the kinds with no namespace, so an entry for one needs none; any other kind needs a namespace (an empty one means "any" to kubescape)
  local cluster_kinds=(ClusterRole ClusterRoleBinding Namespace Node PersistentVolume StorageClass CustomResourceDefinition PriorityClass ValidatingWebhookConfiguration MutatingWebhookConfiguration APIService RuntimeClass IngressClass CSIDriver ClusterIssuer ClusterPolicy GatewayClass CiliumClusterwideNetworkPolicy VolumeSnapshotClass)
  # narrow and literal: one control, kind and name given, every attribute a literal (kubescape matches a full, case-sensitive regular expression;
  # checked with the pinned kubescape on 2026-12-17: name "web" did not cover "web-extra" or "WEB", "we" covered nothing). The one wide case is
  # .* in an exception for C-0270 (DECISIONS 2026-12-16: no CPU limits by default).
  problems="$(jq -r --argjson cluster "$(jq -nc '$ARGS.positional' --args "${cluster_kinds[@]}")" '.[] | (.name // "(unnamed)" | tojson) as $n | (.posturePolicies // []) as $p
    | ((($p | type) == "array") and (($p[0].controlID? // "") == "C-0270")) as $wide
    | (if ($p | type) == "array" and ($p | length) == 1 and (($p[0].controlID? // "") | type == "string" and test("^C-[0-9]+$")) then empty
       else "\($n) must name exactly one posturePolicies[].controlID" end),
      (if ((.resources // []) | length) > 0 then empty else "\($n) needs at least one resource" end),
      ((.resources // []) | to_entries[] | .key as $i | (.value.attributes // {}) as $a
        | (if ($a | has("kind")) and ($a | has("name")) then empty else "\($n) needs a kind and a name in resources[\($i)].attributes" end),
          (if ($a | keys | all(. == "kind" or . == "namespace" or . == "name")) then empty else "\($n) has resources[\($i)].attributes keys other than kind, namespace and name" end),
          (if $wide or ($a | has("namespace")) or ($cluster | index($a.kind // "")) then empty
           else "\($n) needs a namespace in resources[\($i)].attributes (kind \($a.kind // "") is namespaced): if \($a.kind // "") is cluster-scoped, add it to cluster_kinds in scripts/check/gitops-scan.sh" end),
          ($a | to_entries[] | select(.key == "kind" or .key == "namespace" or .key == "name") | .key as $k | .value as $v
            | if ($v | type) != "string" then "\($n) has a non-string value in resources[\($i)].attributes.\($k)"
              elif $wide and $v == ".*" then empty
              elif $v | test("^([A-Za-z0-9_:-]|\\\\\\.)+$") then empty
              elif $v | test("^([A-Za-z0-9_:-]|\\\\\\.|\\.)+$") then "\($n) has an unescaped \".\" in resources[\($i)].attributes.\($k): write \\\\. for a dot"
              else "\($n) has a regular expression in resources[\($i)].attributes.\($k): only literals are allowed" end))' "${exceptions}" 2>&1)" ||
    problems="could not read the entries: ${problems}"
  if [[ -n "${problems}" ]]; then
    while IFS= read -r line; do fail "${exceptions}: ${line}"; done <<<"${problems}"
    return 0
  fi
  if ! dates="$(jq -r '.[] | [(.name // "(unnamed)"), .reviewBy] | @tsv' "${exceptions}")"; then
    fail "${exceptions}: could not read the reviewBy dates"
    return 0
  fi
  review_dates "${exceptions}" <<<"${dates}" || ok=0
  n="$(jq 'length' "${exceptions}")"
  [[ "${ok}" == 0 ]] || pass "${exceptions}: ${n} exceptions, each with a reason, a reviewBy and a narrow, literal resource"
}

# builtin_bindings ENV PATH...: the bindings in ENV's render and in PATH... (the very arguments kubescape gets) to a ClusterRole that none of them defines
# (a built-in one, with no rules for kubescape to read) go to ${cache}/builtin-ENV.json as {roles, bindings, found: [one object per (role, subject)]}.
# yq reads the files (it takes the !!value tag in a CRD that PyYAML refuses); the items of a List document count too. No ClusterRole or no binding at
# all is ✗ (a read that saw nothing).
builtin_bindings() {
  local env="$1" render="${cache}/render-$1.yaml" out="${cache}/builtin-$1.json" files=() p f listed
  local lists='^(List|ClusterRoleList|ClusterRoleBindingList|RoleBindingList)$'
  shift
  rm -f "${out}"
  files=("${render}")
  for p in "$@"; do
    if [[ -d "${p}" ]]; then
      if ! listed="$(find "${p}" -type f \( -name '*.yaml' -o -name '*.yml' \) | sort)"; then
        fail "${env}: could not list the manifests under ${p}"
        return 0
      fi
      while IFS= read -r f; do [[ -z "${f}" ]] || files+=("${f}"); done <<<"${listed}"
    elif [[ -f "${p}" ]]; then
      files+=("${p}")
    fi # a path that is not there is kubescape's to report
  done
  if ! yq -o=json -I0 'select(.kind == "ClusterRole" or .kind == "ClusterRoleBinding" or .kind == "RoleBinding" or ((.kind // "") | test("'"${lists}"'")))' "${files[@]}" | jq -s -c --arg lists "${lists}" '
    [.[] | if (.kind | test($lists)) then (.items // [])[] else . end] as $all
    | [$all[] | select(.kind == "ClusterRole") | .metadata.name] as $def
    | [$all[] | select(.kind == "ClusterRoleBinding" or .kind == "RoleBinding")] as $bind
    | {roles: ($def | length), bindings: ($bind | length), found: [$bind[] | select(.roleRef.kind == "ClusterRole" and ((.roleRef.name | IN($def[])) | not))
      | . as $b | .subjects[]? | {role: $b.roleRef.name, kind: .kind, namespace: (.namespace // ""), name: .name, binding: "\($b.kind) \(if $b.metadata.namespace then "\($b.metadata.namespace)/" else "" end)\($b.metadata.name)"}]}' >"${out}"; then
    fail "${env}: the bindings to built-in roles could not be read from the render and the plain manifests"
    rm -f "${out}"
  elif ! jq -e '.roles > 0 and .bindings > 0' "${out}" >/dev/null; then
    fail "${env}: no ClusterRole or binding found in the scanned objects"
    rm -f "${out}"
  elif ! yq -o=json -I0 'select(.kind == "ClusterRole" or .kind == "ClusterRoleBinding" or .kind == "RoleBinding" or ((.kind // "") | test("'"${lists}"'")))' "${render}" |
    jq -s -e --arg lists "${lists}" '[.[] | if (.kind | test($lists)) then (.items // [])[] else . end] | (any(.kind == "ClusterRole")) and (any(.kind == "ClusterRoleBinding" or .kind == "RoleBinding"))' >/dev/null; then
    fail "${env}: the chart render holds no ClusterRole or binding"
    rm -f "${out}"
  fi
}

# builtin_ok: every (role, subject) bound in either render to a ClusterRole the render does not define is in gitops/builtin-role-bindings.json, which
# is well formed and in date; an entry that no render uses is ⚠.
builtin_ok() {
  local ok=1 allow="gitops/builtin-role-bindings.json" env problems dates n line keys found stale dup role subj binding nl no
  [[ -s "${cache}/builtin-local.json" && -s "${cache}/builtin-ovh.json" ]] || return 0
  if [[ ! -f "${allow}" ]]; then
    fail "${allow} is missing"
    return 0
  fi
  problems="$(jq -r 'if type != "array" then "must be a JSON array" else .[] | (.name // "(unnamed)" | tojson) as $n
    | (if type != "object" then "an entry is not an object"
       else (if (keys | sort) == ((["role", "kind", "name", "reason", "reviewBy"] + (if .kind == "ServiceAccount" then ["namespace"] else [] end)) | sort) then empty
             else "\($n) must have exactly the keys role, kind, namespace (ServiceAccount only), name, reason and reviewBy" end),
            (if (.kind // "") | IN("ServiceAccount", "User", "Group") then empty else "\($n) has a kind that is not ServiceAccount, User or Group" end),
            (to_entries[] | select((.value | type == "string" and length > 0) | not) | "\($n) has an empty or non-string \(.key)"),
            (if (.reviewBy // "" | type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")) then empty else "\($n) needs a reviewBy date (YYYY-MM-DD)" end) end) end' "${allow}" 2>&1)" ||
    problems="could not read the file: ${problems}"
  if [[ -n "${problems}" ]]; then
    while IFS= read -r line; do fail "${allow}: ${line}"; done <<<"${problems}"
    return 0
  fi
  dates="$(jq -r '.[] | [.name, .reviewBy] | @tsv' "${allow}")"
  keys='def k: "\(.role)\t\(.kind)\t\(.namespace // "")\t\(.name)";'
  dup="$(jq -r "${keys}"' group_by(k)[] | select(length > 1) | .[0] | "\(.role) \(.kind) \(if .namespace then "\(.namespace)/" else "" end)\(.name)"' "${allow}")" || {
    fail "${allow}: could not check the entries for duplicates"
    return 0
  }
  if [[ -n "${dup}" ]]; then
    while IFS= read -r line; do fail "${allow}: ${line} is listed more than once"; done <<<"${dup}"
    return 0
  fi
  review_dates "${allow}" <<<"${dates}" || ok=0
  for env in local ovh; do
    found="$(jq -r --slurpfile a "${allow}" "${keys}"' ([$a[0][] | k]) as $ok | .found[] | select(k | IN($ok[]) | not)
      | "\(.role)\t\(.kind) \(if .namespace != "" then "\(.namespace)/" else "" end)\(.name)\t\(.binding)"' "${cache}/builtin-${env}.json" | sort -u)" || {
      fail "${env}: could not compare the bindings with ${allow}"
      return 0
    }
    while IFS=$'\t' read -r role subj binding; do
      [[ -n "${role}" ]] || continue
      fail "${env}: ${subj} is bound to ${role}, a role the render does not define, by ${binding}, and is not in ${allow}: read the chart, then add an entry with a reason, or change the values (docs/operations/troubleshooting.md: \"a new binding to a built-in role\")"
      ok=0
    done <<<"${found}"
  done
  stale="$(jq -r --slurpfile l "${cache}/builtin-local.json" --slurpfile o "${cache}/builtin-ovh.json" "${keys}"' ([($l[0].found + $o[0].found)[] | k]) as $used
    | .[] | select(k | IN($used[]) | not) | "\(.role) \(.kind) \(if .namespace then "\(.namespace)/" else "" end)\(.name)"' "${allow}")" || {
    fail "${allow}: could not read the entries for the stale check"
    return 0
  }
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    alert "${allow}: ${line} matches no binding in either environment (stale)"
  done <<<"${stale}"
  local cnt='[.found[] | "\(.role) \(.kind) \(.namespace) \(.name)"] | unique | length'
  if ! nl="$(jq "${cnt}" "${cache}/builtin-local.json")" || ! no="$(jq "${cnt}" "${cache}/builtin-ovh.json")" ||
    ! n="$(jq -s '[.[].found[] | "\(.role) \(.kind) \(.namespace) \(.name)"] | unique | length' "${cache}/builtin-local.json" "${cache}/builtin-ovh.json")"; then
    fail "${allow}: could not count the bindings found"
    return 0
  fi
  [[ "${ok}" == 0 ]] || pass "${allow}: ${n} bindings to roles the scanned objects don't define, each named with a reason (local ${nl}, ovh ${no})"
}

# scan ENV PATH...: render the Applications for ENV, run kubescape over the render and PATH..., read the report.
scan() {
  local env="$1" render="${cache}/render-$1.yaml" report="${cache}/report-$1.json" log="${cache}/scan-$1.log" rc=0 n line
  shift
  if ! ORRERY_ENV="${env}" "${here}/../addons.sh" render-apps >"${render}" || [[ ! -s "${render}" ]]; then
    fail "${env}: the chart render failed or is empty (see above)"
    return 0
  fi
  builtin_bindings "${env}" "$@"
  rm -f "${report}"
  # Offline: kubescape v4 has no update-check or analytics switch (none in --help or its strings). --keep-local keeps results from the backend and
  # --use-artifacts-from reads the controls from disk. The strace in records/findings.md ("The rendered manifests had no security scan") is the proof
  # that no network syscall happens; env -u OTEL_EXPORTER_OTLP_ENDPOINT is belt and braces (telemetry is exported only when that endpoint is set).
  HOME="${cache}/home" env -u OTEL_EXPORTER_OTLP_ENDPOINT kubescape scan framework nsa,mitre "${render}" "$@" --use-artifacts-from "${cache}/artifacts" \
    --exceptions "${exceptions}" --keep-local --fail-on-degraded-config --format json --output "${report}" >"${log}" 2>&1 || rc=$?
  if ! n="$(jq -e -r '.resources | length' "${report}" 2>/dev/null)"; then
    tail -n 20 "${log}" >&2
    fail "${env}: kubescape gave no JSON result (exit ${rc}; the log is ${log})"
    return 0
  fi
  if [[ "${rc}" != 0 ]]; then
    tail -n 20 "${log}" >&2
    fail "${env}: kubescape exited ${rc}: the scan did not complete (the log is ${log})"
    return 0
  fi
  if ((n < FLOOR_RESOURCES)); then
    fail "${env}: kubescape read ${n} resources, at least ${FLOOR_RESOURCES} expected (a render that shrank, or paths it ignored)"
    return 0
  fi
  # one line per framework: score, then the failed controls by severity (a control's severity is in summaryDetails.controls)
  local lines fw
  lines="$(jq -r '.summaryDetails as $s | $s.frameworks[]? | . as $f
    | [$f.controls | to_entries[] | select(.value.status == "failed") | ($s.controls[.key].severity // "Unknown")] as $sv
    | [$f.name, (($f.complianceScore // 0) * 10 | round / 10), ($sv | map(select(. == "Critical")) | length), ($sv | map(select(. == "High")) | length),
       ($sv | map(select(. == "Medium")) | length), ($sv | map(select(. == "Low")) | length), ([$f.ResourceCounters[]?] | add // 0)] | @tsv' "${report}")"
  for fw in NSA MITRE; do
    line="$(awk -F'\t' -v f="${fw}" '$1 == f' <<<"${lines}")"
    if [[ -z "${line}" ]]; then
      fail "${env}: the result has no ${fw} framework"
      continue
    fi
    IFS=$'\t' read -r _ score crit high med low seen <<<"${line}"
    if ((seen == 0)); then
      fail "${env}: ${fw} evaluated no resource"
    elif ((crit + high + med + low > 0)); then
      alert "${env} ${fw}: compliance score ${score}%, failed controls: ${crit} critical, ${high} high, ${med} medium, ${low} low (${n} resources read)"
    else
      pass "${env} ${fw}: compliance score ${score}%, no failed control (${n} resources read)"
    fi
  done
  # the gate: every failed control of high or critical severity (the control's own severity field) on a resource no exception covers (kubescape
  # marks a covered one subStatus "w/exceptions"); one ✗ line each, all of them. A resource can come under several paths: one line per control and resource.
  # Fail closed: a report without results, or a failed control whose severity is not critical, high, medium or low, is ✗, never a pass.
  local c cname sev kind rns rname found
  if ! jq -e '(.results // []) | length > 0' "${report}" >/dev/null 2>&1; then
    fail "${env}: the report has no results to check for high and critical findings (a format change, or a partial report)"
    return 0
  fi
  if ! found="$(jq -r '.summaryDetails.controls as $c | (.resources | map(select(.resourceID != null) | {(.resourceID): .object}) | add // {}) as $o | .results[] | . as $r | ($o[$r.resourceID] // {}) as $x
    | $r.controls[]? | select(.status.status == "failed") | (.severity // $c[.controlID].severity // "") as $sev
    | if ($sev | tostring | ascii_downcase) as $l | ["critical", "high", "medium", "low"] | index($l) | not then ["SEV", .controlID, .name, $sev]
      elif ($sev == "High" or $sev == "Critical" or $sev == "high" or $sev == "critical") and ((.status.subStatus // "") != "w/exceptions")
      then ["GATE", .controlID, .name, $sev, ($x.kind // "unknown"), ($x.namespace // $x.metadata.namespace // "-"), ($x.name // $x.metadata.name // $r.resourceID)]
      else empty end | @tsv' "${report}" | sort -u)"; then
    fail "${env}: the report could not be read for high and critical findings (the report is ${report})"
    return 0
  fi
  local tag
  while IFS=$'\t' read -r tag c cname sev kind rns rname; do
    [[ -n "${tag}" ]] || continue
    if [[ "${tag}" == SEV ]]; then
      fail "${env} ${c} ${cname}: failed with no severity or one that is not critical, high, medium or low (\"${sev}\" is not gated): the gate cannot rank it"
      continue
    fi
    [[ "${rns}" == - ]] && rns="" || rns="${rns}/"
    fail "${env} ${c} ${cname} (${sev}): ${kind} ${rns}${rname} has no exception: fix it, or add one to ${exceptions} with a reason and a reviewBy (docs/operations/troubleshooting.md: \"make gitops-scan: <env> C-NNNN <control> (High): <kind> <namespace>/<name> has no exception\")"
  done <<<"${found}"
  # the exceptions kubescape applied: rules[].exception[].name in the results, for the stale check after both environments
  if ! jq -r '[.results[]?.controls[]?.rules[]?.exception[]?.name] | unique[]' "${report}" >"${cache}/applied-${env}.txt"; then
    fail "${env}: the applied exceptions could not be read from the report"
    rm -f "${cache}/applied-${env}.txt"
  fi
}

# stale_exceptions: ⚠ for an exception entry whose name no environment's report lists as applied (both scans must have read their reports).
stale_exceptions() {
  local line names stale env part
  [[ -f "${cache}/applied-local.txt" && -f "${cache}/applied-ovh.txt" ]] || return 0
  names='[]'
  for env in local ovh; do
    part="$(jq -R . "${cache}/applied-${env}.txt" | jq -s -c .)" || {
      fail "${env}: could not read the applied resource names (${cache}/applied-${env}.txt), so the stale-exception check did not run"
      return 0
    }
    names="$(jq -n -c --argjson a "${names}" --argjson b "${part}" '$a + $b')"
  done
  stale="$(jq -r --argjson names "${names}" '.[] | select(.name as $n | $names | index($n) | not)
    | "\(.posturePolicies[0].controlID) \([.resources[].attributes | "\(.kind) \(if .namespace then "\(.namespace)/" else "" end)\(.name)"] | join(", ")) (\(.name | tojson))"' "${exceptions}")" || {
    fail "${exceptions}: could not read the entries for the stale check"
    return 0
  }
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    alert "exception ${line} matches no resource in either environment"
  done <<<"${stale}"
}

step "artifacts and exceptions"
rm -f "${cache}"/applied-*.txt "${cache}"/builtin-*.json
if artifacts; then
  exceptions_ok
  common=(gitops/coredns gitops/policies/*.yaml gitops/app-db gitops/app-extra gitops/cnpg-extra gitops/barman-cloud-extra gitops/openbao gitops/external-secrets gitops/velero-extra gitops/monitors gitops/root.yaml)
  step "local"
  scan local gitops/cilium-config gitops/gateway/*.yaml "${common[@]}"
  step "ovh"
  scan ovh gitops/gateway/ovh "${common[@]}"
  builtin_ok
  stale_exceptions
fi
summary
