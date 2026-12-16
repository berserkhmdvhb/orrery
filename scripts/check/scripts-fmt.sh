#!/usr/bin/env bash
# ruff check --fix and ruff format over scripts/*.py and tests/*.py: the fixes `make scripts-check` asks for.
# Usage: scripts/check/scripts-fmt.sh [-q]
# Environment: none of its own (DRY_RUN and NO_COLOR are shared)
# Exit codes: 0 done, 1 a finding ruff cannot fix, 2 misuse or a guard refused, 127 a tool is missing
# stdout: none (ruff's report goes to stderr)
set -Eeuo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

usage() {
  cat <<'EOS'
scripts-fmt.sh: apply ruff's fixes to the Python files. A fixing script (run it through `make scripts-fmt`; `make scripts-check` only checks).

Usage: scripts/check/scripts-fmt.sh [-q]
       scripts/check/scripts-fmt.sh -h

Runs `ruff check --fix` and then `ruff format` over scripts/*.py and tests/*.py. A finding ruff cannot fix is printed and exits 1; mypy findings need a hand edit.

Examples:
  make scripts-fmt
EOS
  help_common
}
parse_args "$@"
need_cmd ruff

cd "${REPO_ROOT}"
run_banner "scripts-fmt"
banner "scripts-fmt" "ruff check --fix and ruff format over the Python files"
shopt -s nullglob
py_files=(scripts/*.py tests/*.py)
[[ "${#py_files[@]}" -gt 0 ]] || die "no Python files under scripts/ or tests/"
run ruff check --fix --no-cache "${py_files[@]}" >&2
run ruff format --no-cache "${py_files[@]}" >&2
