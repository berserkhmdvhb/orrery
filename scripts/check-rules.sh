#!/usr/bin/env bash
# promtool check rules over every PrometheusRule in a directory (default gitops/monitors).
# The operator's admission webhook is off (Task 6's real run), so a broken rule is only caught here, at PR time:
# each PrometheusRule's .spec is already Prometheus's rule-file format, so it is written out and checked as it is.
# Usage: scripts/check-rules.sh [DIR]   exit 1 on a rule promtool rejects, or when DIR holds no PrometheusRule.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIR="${1:-$ROOT/gitops/monitors}"
WORK="$(mktemp -d)"
trap 'rm -r "$WORK"' EXIT

n=0 rc=0
for f in "$DIR"/*.yaml; do
  [[ -e "$f" ]] || continue
  count="$(yq 'select(.kind == "PrometheusRule") | .metadata.name' "$f" | grep -vc -e '^---$' -e '^$' || true)"
  [[ "$count" -gt 0 ]] || continue
  for ((i = 0; i < count; i++)); do
    out="$WORK/$(basename "$f").$i.yaml"
    yq "[select(.kind == \"PrometheusRule\")][$i] | .spec" "$f" > "$out"
    n=$((n + 1))
    echo "== $(basename "$f") (PrometheusRule $((i + 1)) of $count)"
    promtool check rules "$out" || { echo "check-rules: $(basename "$f") failed" >&2; rc=1; }
  done
done
[[ "$n" -gt 0 ]] || { echo "check-rules: no PrometheusRule in $DIR" >&2; exit 1; }
exit "$rc"
