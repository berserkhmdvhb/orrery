#!/usr/bin/env bash
# The checks on the scripts: shellcheck, shfmt, ruff, mypy and bats, then check/versions.sh.
# Usage: scripts/check/scripts.sh [-q]
# Environment: BATS_JOBS (DRY_RUN and NO_COLOR are shared)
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
  3. ruff check and ruff format --check over scripts/*.py and tests/*.py (ruff.toml; `make scripts-fmt` applies the fixes)
  4. mypy --strict over the same files (mypy.ini)
  5. bats tests/, in parallel (BATS_JOBS files at a time; files tagged serial run after, one at a time)
  6. scripts/check/versions.sh
One ✓ or ✗ line per step, then the result line.

Environment:
  BATS_JOBS  how many bats files run at once (a positive integer; default: the number of cores, so CI uses its 2).
             1 runs bats serially, as before, and needs no rush; more needs rush (make tools). Any other value is exit 2.

Examples:
  make scripts-check
  make scripts-check BATS_JOBS=1
EOS
  help_common
}
parse_args "$@"
need_cmd shellcheck shfmt ruff mypy bats
jobs="${BATS_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc)}"
[[ "${jobs}" =~ ^[1-9][0-9]*$ ]] || usage_error "BATS_JOBS='${jobs}': use a positive integer (1 runs bats serially)"

cd "${REPO_ROOT}"
run_banner "scripts"
banner "scripts" "shellcheck, shfmt, ruff, mypy, bats, versions"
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
# The Python files: the two steps need at least one, so a glob that matches nothing cannot pass. No cache files: ruff and mypy write none here.
mapfile -t py_files < <(find scripts tests -maxdepth 1 -name '*.py' | sort)
[[ "${#py_files[@]}" -gt 0 ]] || die "no Python files under scripts/ or tests/ (the ruff and mypy steps would check nothing)"
ruff_rc=0
out="$(ruff check --no-cache "${py_files[@]}" 2>&1)" || ruff_rc=1
fmt_out="$(ruff format --check --no-cache "${py_files[@]}" 2>&1)" || ruff_rc=1
if [[ "${ruff_rc}" == 0 ]]; then
  pass "ruff: ${#py_files[@]} Python files are clean and formatted"
else
  printf '%s\n' "${out}" "${fmt_out}" >&2
  fail "ruff: the Python files have lint findings or are not formatted (run: make scripts-fmt)"
fi
if out="$(mypy --cache-dir=/dev/null "${py_files[@]}" 2>&1)"; then
  pass "mypy --strict: ${#py_files[@]} Python files type-check"
else
  printf '%s\n' "${out}" >&2
  fail "mypy: type errors in the Python files (see above)"
fi
# The tests get the default local environment: the run-wide settings make exports (V=1, ORRERY_ENV, DRY_RUN, ...) never reach them (tests/setup_suite.bash
# unsets them too, for a bats run by hand). GITHUB_ACTIONS and CI stay as they are.
bats_env=(env -u ORRERY_VERBOSE -u ORRERY_YES -u ORRERY_ENV -u ORRERY_NODES_FILE -u ORRERY_PINS_DIR -u DRY_RUN BATS_TEST_TIMEOUT=60)
# Parallel: bats --jobs needs rush; files tagged serial (`# bats file_tags=serial`) run after, one at a time. BATS_TEST_TIMEOUT=60 stays.
bats_rc=0
if [[ "${jobs}" -gt 1 ]]; then
  need_cmd rush
  if grep -qsE '^# bats file_tags=(.*[,[:space:]])?serial([,[:space:]]|$)' tests/*.bats; then
    "${bats_env[@]}" bats --jobs "${jobs}" --parallel-binary-name rush --no-parallelize-within-files --filter-tags '!serial' tests/ >&2 || bats_rc=1
    "${bats_env[@]}" bats --filter-tags serial tests/ >&2 || bats_rc=1
  else
    "${bats_env[@]}" bats --jobs "${jobs}" --parallel-binary-name rush --no-parallelize-within-files tests/ >&2 || bats_rc=1
  fi
else
  "${bats_env[@]}" bats tests/ >&2 || bats_rc=1
fi
if [[ "${bats_rc}" == 0 ]]; then pass "bats tests/ (${jobs} job$([[ "${jobs}" == 1 ]] || echo s))"; else fail "bats tests/ (see above)"; fi
if "${here}/versions.sh" -q; then pass "versions.sh"; else fail "versions.sh (see above)"; fi
summary
