#!/usr/bin/env bash
# tofu fmt, then validate and test in every OpenTofu root (every directory with *.tf under machines/, ovh/ and talos/), then checkov over them.
# Nothing here touches libvirt or real state: init is always -backend=false and the tests use mocks.
# Usage: scripts/check/tofu.sh [-q]
# Environment: TF_PLUGIN_CACHE_DIR
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

usage() {
  cat <<'EOS'
tofu.sh (check): tofu fmt, validate and test per OpenTofu root, then checkov over them. A check script (CI runs it through `make tofu-check`).

Usage: scripts/check/tofu.sh [-q]
       scripts/check/tofu.sh -h

The roots are every directory holding *.tf under machines/, ovh/ and talos/. `tofu fmt -check -recursive` runs once; then per root
`init -backend=false`, `validate`, and `test` when the root has a tests/ directory. One ✓ or ✗ line per step, then the result
line. It never touches libvirt or real state (init is -backend=false; the tests use mocks); to run tofu on the real state
use scripts/tofu.sh.
The last step is checkov (`--framework terraform --skip-download`, no network; tests/ and .tools/ skipped) over the repository (OpenTofu files only), a strict
gate like infra's policy.sh: it fails on a failed check, on a file it could not parse, on a non-zero exit with clean counts (a crash) and on
a scan that saw no check. A finding is fixed or skipped inline with a reason (`# checkov:skip=CKV_X: why`).

Environment:
  TF_PLUGIN_CACHE_DIR  the provider cache (default .tools/tf-plugin-cache)
Examples:
  make tofu-check
EOS
  help_common
}
parse_args "$@"
need_cmd tofu checkov jq

cd "${REPO_ROOT}"
export TF_PLUGIN_CACHE_DIR="${TF_PLUGIN_CACHE_DIR:-${REPO_ROOT}/.tools/tf-plugin-cache}"
mkdir -p "${TF_PLUGIN_CACHE_DIR}"
run_banner "tofu"
banner "tofu" "fmt, validate, test per root and checkov"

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

# checkov: the static IaC scan. It exits non-zero on failed checks, but the counts decide; a non-zero exit with clean counts (a crash
# after the output), unreadable JSON, a parse error (checkov itself only warns) or a scan that saw nothing all fail the step.
step "checkov"
ck_dir="$(make_private_dir "${TMPDIR:-/tmp}")"
cleanup_add "${ck_dir}"
ck_rc=0
checkov -d . --framework terraform --compact --skip-download \
  --skip-path '/\.tools/' --skip-path '/tests/' --skip-path '\.tftest\.hcl$' --quiet -o json >"${ck_dir}/out.json" 2>"${ck_dir}/err.txt" || ck_rc=$?
ck_one='if type == "array" then .[0] else . end'
if ! read -r ck_pass ck_failed ck_skip ck_parse ck_ver < <(jq -r "${ck_one} | .summary | [.passed // 0, .failed // 0, .skipped // 0, .parsing_errors // 0, .checkov_version // \"unknown\"] | @tsv" "${ck_dir}/out.json" 2>/dev/null); then
  cat "${ck_dir}/err.txt" >&2
  fail "checkov gave no JSON result"
elif ((ck_failed > 0 || ck_parse > 0)); then
  if ((ck_failed > 0)); then
    jq -r "${ck_one} | .results.failed_checks[]? | \"  \(.check_id) \(.resource) \(.file_path)\"" "${ck_dir}/out.json" >&2
    fail "checkov: ${ck_failed} failed checks (listed above; fix them or skip one inline with a reason)"
  fi
  if ((ck_parse > 0)); then
    # the JSON names no file: a debug rerun does (a line "failed while parsing file <path>")
    LOG_LEVEL=DEBUG checkov -d . --framework terraform --compact --skip-download --skip-path '/\.tools/' --skip-path '/tests/' --skip-path '\.tftest\.hcl$' --quiet 2>&1 | sed -n 's/.*failed while parsing file /  /p' | sort -u >&2 || true
    fail "checkov: ${ck_parse} files could not be parsed (listed above)"
  fi
elif ((ck_rc != 0)); then
  cat "${ck_dir}/err.txt" >&2
  fail "checkov exited ${ck_rc} with no failed checks and no parsing errors: the scan did not complete"
elif ((ck_pass + ck_skip == 0)); then
  fail "checkov scanned no checks at all: the step would pass having looked at nothing"
else
  pass "checkov ${ck_ver}: ${ck_pass} passed, ${ck_failed} failed, ${ck_skip} skipped, ${ck_parse} parsing errors"
fi
summary
