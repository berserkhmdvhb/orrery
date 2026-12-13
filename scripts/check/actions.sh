#!/usr/bin/env bash
# actionlint and zizmor (offline) over .github/.
set -Eeuo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

usage() {
  cat <<'EOS'
actions.sh: actionlint and zizmor (offline) over .github/. A check script (CI runs it through `make actions-check`).

Usage: scripts/check/actions.sh [-q]
       scripts/check/actions.sh -h

One ✓ or ✗ line per tool (they print nothing when everything is fine), then the result line.

Examples:
  make actions-check
EOS
  help_common
}
parse_args "$@"
need_cmd actionlint zizmor

cd "${REPO_ROOT}"
run_banner "actions"
banner "actions" "workflow lint"
if out="$(actionlint 2>&1)"; then pass "actionlint: .github/workflows is clean"; else
  printf '%s\n' "${out}" >&2
  fail "actionlint found problems"
fi
if out="$(zizmor --offline --no-progress .github 2>&1)"; then pass "zizmor: .github has no findings"; else
  printf '%s\n' "${out}" >&2
  fail "zizmor found problems"
fi
summary
