#!/usr/bin/env bash
# actionlint and zizmor (offline) over .github/.
# Usage: scripts/check/actions.sh [-q]
# Environment: none of its own (DRY_RUN and NO_COLOR are shared)
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

usage() {
  cat <<'EOS'
actions.sh: actionlint and zizmor (offline) over .github/. A check script (part of `make check`; CI runs the shared workflow lint).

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
