#!/usr/bin/env bash
# promtool check rules over every PrometheusRule in a directory (default gitops/monitors).
# The operator's admission webhook is off (Task 6's real run), so a broken rule is only caught here, at PR time:
# each PrometheusRule's .spec is already Prometheus's rule-file format, so it is written out and checked as it is.
# Unit tests: every *.test.yaml in TESTS (default tests/rules) runs with `promtool test rules`; it names the rule file by its
# name in DIR (e.g. rule_files: [observability-rules.yaml]), which is that file's PrometheusRule .spec.
# Usage: scripts/check/rules.sh [-q] [DIR [TESTS]]
# Environment: none of its own (DRY_RUN and NO_COLOR are shared)
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

usage() {
  cat <<'EOS'
rules.sh: promtool over every PrometheusRule in a directory, and the unit tests next to them. A check script (CI runs it).

Usage: scripts/check/rules.sh [-q] [DIR [TESTS]]
       scripts/check/rules.sh -h

DIR defaults to gitops/monitors, TESTS to tests/rules. Each PrometheusRule's .spec is written out and checked with
`promtool check rules` (the operator's admission webhook is off, so a broken rule is only caught here); each *.test.yaml in TESTS
runs with `promtool test rules`, naming the rule file by its name in DIR. One ✓ or ✗ line per rule and per test, then the result.
Exit 1 on a rule promtool rejects, a failing unit test, or when DIR holds no PrometheusRule.

Examples:
  make rules-check
  scripts/check/rules.sh gitops/monitors tests/rules
EOS
  help_common
}
parse_args "$@"
set -- "${args[@]}"
need_cmd yq promtool

DIR="${1:-${REPO_ROOT}/gitops/monitors}"
TESTS="${2:-${REPO_ROOT}/tests/rules}"
WORK="$(make_private_dir)"
cleanup_add "${WORK}"

run_banner "rules"
banner "rules" "PrometheusRules in ${DIR#"${REPO_ROOT}"/} and their unit tests"
n=0
for f in "${DIR}"/*.yaml; do
  [[ -e "${f}" ]] || continue
  count="$(yq 'select(.kind == "PrometheusRule") | .metadata.name' "${f}" | grep -vc -e '^---$' -e '^$' || true)"
  [[ "${count}" -gt 0 ]] || continue
  for ((i = 0; i < count; i++)); do
    out="${WORK}/$(basename "${f}").${i}.yaml"
    [[ "${count}" -gt 1 ]] || out="${WORK}/$(basename "${f}")"
    yq "[select(.kind == \"PrometheusRule\")][${i}] | .spec" "${f}" >"${out}"
    n=$((n + 1))
    if res="$(promtool check rules "${out}" 2>&1)"; then
      [[ "${quiet}" == 1 ]] || printf '%s\n' "${res}" >&2
      pass "$(basename "${f}") (PrometheusRule $((i + 1)) of ${count}) is valid"
    else
      printf '%s\n' "${res}" >&2
      fail "$(basename "${f}") failed promtool check rules"
    fi
  done
done
for t in "${TESTS}"/*.test.yaml; do
  [[ -e "${t}" ]] || continue
  cp "${t}" "${WORK}/"
  if res="$(cd "${WORK}" && promtool test rules "$(basename "${t}")" 2>&1)"; then
    [[ "${quiet}" == 1 ]] || printf '%s\n' "${res}" >&2
    pass "$(basename "${t}") unit tests pass"
  else
    printf '%s\n' "${res}" >&2
    fail "$(basename "${t}") failed promtool test rules"
  fi
done
if [[ "${n}" -eq 0 ]]; then
  fail "no PrometheusRule in ${DIR}"
fi
summary
