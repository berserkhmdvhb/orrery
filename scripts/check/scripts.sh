#!/usr/bin/env bash
# The checks on the scripts: shellcheck, shfmt and bats, then check/versions.sh.
# Usage: scripts/check/scripts.sh [-q]
# Environment: none of its own (DRY_RUN and NO_COLOR are shared)
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  cat <<'EOS'
scripts.sh: the checks on the scripts themselves. A check script (CI runs it through `make scripts-check`).

Usage: scripts/check/scripts.sh [-q]
       scripts/check/scripts.sh -h

  1. shellcheck over scripts/**/*.sh and tests/*.bats (the bats files carry `# shellcheck shell=bats`)
  2. shfmt -d -i 2 -ci over scripts/**/*.sh
  3. bats tests/
  4. scripts/check/versions.sh
One ✓ or ✗ line per step, then the result line.

Examples:
  make scripts-check
EOS
  help_common
}
parse_args "$@"
need_cmd shellcheck shfmt bats

cd "${REPO_ROOT}"
run_banner "scripts"
banner "scripts" "shellcheck, shfmt, bats, versions"
mapfile -t sh_files < <(find scripts -name '*.sh' | sort)
if out="$(shellcheck "${sh_files[@]}" tests/*.bats 2>&1)"; then
  pass "shellcheck: ${#sh_files[@]} scripts and the bats files are clean"
else
  printf '%s\n' "${out}" >&2
  fail "shellcheck found problems"
fi
if out="$(shfmt -d -i 2 -ci "${sh_files[@]}" 2>&1)"; then
  pass "shfmt -d -i 2 -ci: ${#sh_files[@]} scripts are formatted"
else
  printf '%s\n' "${out}" >&2
  fail "shfmt: the scripts are not formatted (run: shfmt -w -i 2 -ci scripts)"
fi
if BATS_TEST_TIMEOUT=60 bats tests/ >&2; then pass "bats tests/"; else fail "bats tests/ (see above)"; fi
if "${here}/versions.sh" -q; then pass "versions.sh"; else fail "versions.sh (see above)"; fi
summary
