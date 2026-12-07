#!/usr/bin/env bash
# promtool check rules over every PrometheusRule in a directory (default gitops/monitors).
# The operator's admission webhook is off (Task 6's real run), so a broken rule is only caught here, at PR time:
# each PrometheusRule's .spec is already Prometheus's rule-file format, so it is written out and checked as it is.
# Unit tests: every *.test.yaml in TESTS (default tests/rules) runs with `promtool test rules`; it names the rule file by its
# name in DIR (e.g. rule_files: [observability-rules.yaml]), which is that file's PrometheusRule .spec.
# Usage: scripts/check-rules.sh [DIR [TESTS]]   exit 1 on a rule promtool rejects, a failing unit test, or when DIR holds no PrometheusRule.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIR="${1:-$ROOT/gitops/monitors}"
TESTS="${2:-$ROOT/tests/rules}"
WORK="$(mktemp -d)"
trap 'rm -r "$WORK"' EXIT

n=0 rc=0
for f in "$DIR"/*.yaml; do
  [[ -e "$f" ]] || continue
  count="$(yq 'select(.kind == "PrometheusRule") | .metadata.name' "$f" | grep -vc -e '^---$' -e '^$' || true)"
  [[ "$count" -gt 0 ]] || continue
  for ((i = 0; i < count; i++)); do
    out="$WORK/$(basename "$f").$i.yaml"
    [[ "$count" -gt 1 ]] || out="$WORK/$(basename "$f")"
    yq "[select(.kind == \"PrometheusRule\")][$i] | .spec" "$f" > "$out"
    n=$((n + 1))
    echo "== $(basename "$f") (PrometheusRule $((i + 1)) of $count)"
    promtool check rules "$out" || { echo "check-rules: $(basename "$f") failed" >&2; rc=1; }
  done
done
for t in "$TESTS"/*.test.yaml; do
  [[ -e "$t" ]] || continue
  cp "$t" "$WORK/"
  echo "== $(basename "$t")"
  (cd "$WORK" && promtool test rules "$(basename "$t")") || { echo "check-rules: $(basename "$t") failed" >&2; rc=1; }
done
[[ "$n" -gt 0 ]] || { echo "check-rules: no PrometheusRule in $DIR" >&2; exit 1; }
exit "$rc"
