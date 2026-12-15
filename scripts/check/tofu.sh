#!/usr/bin/env bash
# tofu fmt, then validate and test in every OpenTofu root (every directory with *.tf under machines/, ovh/ and talos/).
# Nothing here touches libvirt or real state: init is always -backend=false and the tests use mocks.
# Usage: scripts/check/tofu.sh [-q]
# Environment: TF_PLUGIN_CACHE_DIR
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

usage() {
  cat <<'EOS'
tofu.sh (check): tofu fmt, validate and test per OpenTofu root. A check script (CI runs it through `make tofu-check`).

Usage: scripts/check/tofu.sh [-q]
       scripts/check/tofu.sh -h

The roots are every directory holding *.tf under machines/, ovh/ and talos/. `tofu fmt -check -recursive` runs once; then per root
`init -backend=false`, `validate`, and `test` when the root has a tests/ directory. One ✓ or ✗ line per step, then the result
line. It never touches libvirt or real state (init is -backend=false; the tests use mocks); to run tofu on the real state
use scripts/tofu.sh.

Environment:
  TF_PLUGIN_CACHE_DIR  the provider cache (default .tools/tf-plugin-cache)
Examples:
  make tofu-check
EOS
  help_common
}
parse_args "$@"
need_cmd tofu

cd "${REPO_ROOT}"
export TF_PLUGIN_CACHE_DIR="${TF_PLUGIN_CACHE_DIR:-${REPO_ROOT}/.tools/tf-plugin-cache}"
mkdir -p "${TF_PLUGIN_CACHE_DIR}"
run_banner "tofu"
banner "tofu" "fmt, validate and test per root"

# step_check LABEL CMD...: run quietly; the output shows only when the step fails.
step_check() {
  local label="$1" out
  shift
  if out="$("$@" 2>&1)"; then
    pass "${label}"
  else
    printf '%s\n' "${out}" >&2
    fail "${label}"
  fi
}

mapfile -t roots < <(find machines ovh talos -name '*.tf' -not -path '*/.terraform/*' -exec dirname {} + 2>/dev/null | sort -u)
if [[ ${#roots[@]} -eq 0 ]]; then
  info "no OpenTofu roots yet: nothing to check"
  summary "no OpenTofu roots yet: nothing to check"
  exit 0
fi
step_check "tofu fmt -check -recursive" tofu fmt -check -recursive
for d in "${roots[@]}"; do
  step "${d}"
  step_check "${d}: init -backend=false" tofu -chdir="${d}" init -backend=false -input=false
  step_check "${d}: validate" tofu -chdir="${d}" validate
  if [[ -d "${d}/tests" ]]; then step_check "${d}: test" tofu -chdir="${d}" test; fi
done
summary
