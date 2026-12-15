#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# S02 (each script's header names the same variables and exit codes as its -h), S20 (the `# stdout: data` line), S91 (the deviation
# comments) and the mode of the libraries (docs/operations/scripts.md, "Writing a script").

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  stub_path "${BATS_TEST_DIRNAME}/stubs/etcd" "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}"
  # the variables every script shares (help_common and the libraries): neither side of the comparison names them
  COMMON='DRY_RUN|NO_COLOR|ORRERY_YES|ORRERY_TS|ORRERY_ENV'
}

# vars_of: the variable names (UPPER_SNAKE with an underscore) on stdin, one per line, without the shared ones.
vars_of() { { grep -oE '\b[A-Z][A-Z0-9]*(_[A-Z0-9]+)+\b' || true; } | { grep -vxE "${COMMON}" || true; } | sort -u; }

# help_vars SCRIPT: the variables the script's -h names in its Environment section: the first word of each indented line, every word of
# an inline `Environment: ...` line and of a `For the tests:` line.
help_vars() {
  bash "$1" -h 2>/dev/null | awk '
    /^Common options:/ { exit }
    /^Environment/ { p = 1; sub(/^Environment[^:]*:/, ""); if (NF) print; next }
    p && (/^Examples:/ || /^Exit codes:/ || /^$/) { p = 0 }
    p && /^  For the tests:/ { print; next }
    p && /^  [A-Z]/ { print $1 }' | vars_of
}

# help_codes SCRIPT: the exit codes -h names before its shared part (the lines of an `Exit codes:` section that is the script's own).
help_codes() {
  bash "$1" -h 2>/dev/null | awk '/^Common options:/ { exit } /^Exit codes:/ { p = 1; next } p && /^  [0-9]+ / { print $1 }' | sort -u
}
all_help_codes() { bash "$1" -h 2>/dev/null | awk '/^Exit codes:/ { p = 1; next } p && /^  [0-9]+ / { print $1 }' | sort -u; }

scripts() { ls "${ROOT}"/scripts/*.sh "${ROOT}"/scripts/check/*.sh; }

@test "every script has a header of Usage, Environment and Exit codes lines" {
  local f missing=""
  for f in $(scripts); do
    for label in Usage Environment 'Exit codes'; do
      head -n 30 "${f}" | grep -q "^# ${label}: " || missing+="${f#"${ROOT}"/} lacks '# ${label}: '"$'\n'
    done
  done
  [ -z "${missing}" ] || { printf '%s' "${missing}"; false; }
}

@test "every script's header names the same variables and exit codes as its -h" {
  local f bad="" hv hdr_v hdr_c hc ac
  for f in $(scripts); do
    hv="$(help_vars "${f}")"
    hdr_v="$(head -n 30 "${f}" | grep -m1 '^# Environment: ' | vars_of)"
    [ "${hv}" = "${hdr_v}" ] || bad+="${f#"${ROOT}"/}: variables: header [${hdr_v//$'\n'/ }] -h [${hv//$'\n'/ }]"$'\n'
    hdr_c="$(head -n 30 "${f}" | grep -m1 '^# Exit codes: ' | { grep -oE '\b[0-9]+\b' || true; } | sort -u)"
    hc="$(help_codes "${f}")"
    ac="$(all_help_codes "${f}")"
    # every code the header names is one -h names; every code -h names for the script itself is in the header
    [ -z "$(comm -23 <(printf '%s\n' "${hdr_c}") <(printf '%s\n' "${ac}"))" ] || bad+="${f#"${ROOT}"/}: header codes [${hdr_c//$'\n'/ }] not all in -h [${ac//$'\n'/ }]"$'\n'
    [ -z "$(comm -13 <(printf '%s\n' "${hdr_c}") <(printf '%s\n' "${hc}"))" ] || bad+="${f#"${ROOT}"/}: -h codes [${hc//$'\n'/ }] not all in the header"$'\n'
    printf '%s\n' "${hdr_c}" | grep -qx 0 || bad+="${f#"${ROOT}"/}: the header does not name exit 0"$'\n'
  done
  [ -z "${bad}" ] || { printf '%s' "${bad}"; false; }
}

@test "a library has # shellcheck shell=bash and a purpose line, and no header of a script" {
  local f
  for f in "${ROOT}"/scripts/lib/*.sh; do
    head -n 3 "${f}" | grep -q '^# shellcheck shell=bash' || { echo "${f}: no shellcheck shell=bash"; false; }
    head -n 4 "${f}" | grep -qvE '^(#!|# shellcheck)' || { echo "${f}: no purpose line"; false; }
    ! grep -q '^# Usage: ' "${f}" || { echo "${f}: has a script's header"; false; }
  done
}

# No execute bit: git records only that bit (100644 or 100755) and a checkout takes the rest of the mode from the umask (664 under umask 002), so the
# test never compares an exact mode. common.sh is the one library tests/common.bats runs on purpose (S05: it refuses to be run, and says so).
@test "no library is executable: sourced, never executed (common.sh excepted)" {
  local f
  for f in "${ROOT}"/scripts/lib/*.sh; do
    [ "${f##*/}" != common.sh ] || continue
    [ ! -x "${f}" ] || { echo "${f}: has an execute bit"; false; }
    if git -C "${ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1 && [ -n "$(git -C "${ROOT}" ls-files -- "${f}")" ]; then
      [[ "$(git -C "${ROOT}" ls-files -s -- "${f}")" == 100644\ * ]] || { echo "${f}: the git index mode is not 100644"; false; }
    fi
  done
}

@test "every script in scripts/ and scripts/check/ is executable, except the skeleton" {
  local f
  for f in $(scripts); do
    [ "${f##*/}" != scripts-skeleton.sh ] || continue
    [ -x "${f}" ] || { echo "${f#"${ROOT}"/} is not executable"; false; }
  done
}

@test "a data script says which subcommands write data to stdout" {
  local f name line items item found=()
  for f in $(scripts); do
    line="$(grep -m1 '^# stdout: data' "${f}" || true)"
    [ -n "${line}" ] || continue
    name="$(basename "${f}")"
    found+=("${name}")
    if [[ "${line}" == '# stdout: data: '* ]]; then
      IFS=',' read -ra items <<<"${line#'# stdout: data: '}"
      for item in "${items[@]}"; do
        item="${item# }"
        item="${item%% *}"
        bash "${f}" -h 2>/dev/null | grep -qE "(^|[^A-Za-z-])${item}([^A-Za-z-]|\$)" || { echo "${name}: ${item} is not in -h"; false; }
      done
    else
      [ "${line}" = '# stdout: data' ] || { echo "${name}: malformed: ${line}"; false; }
    fi
  done
  [ "$(printf '%s ' "${found[@]}" | tr ' ' '\n' | sort | tr '\n' ' ')" = "addons.sh etcd.sh image.sh ovh-image.sh tofu.sh virt.sh " ] || { echo "carrying the line: ${found[*]}"; false; }
}

@test "etcd.sh snapshot: stdout holds only the path, progress goes to stderr" {
  local run_dir="${BATS_TEST_TMPDIR}/run"
  : >"${BATS_TEST_TMPDIR}/calls"
  mkdir -p "${HOME}/.local/state/orrery/local" "${HOME}/.config/orrery" "${run_dir}"
  chmod 700 "${run_dir}"
  printf '# created: stub\nAGE-SECRET-KEY-STUBSECRET\n' >"${HOME}/.config/orrery/backup-age.key"
  chmod 600 "${HOME}/.config/orrery/backup-age.key"
  XDG_RUNTIME_DIR="${run_dir}" ORRERY_NODES_FILE="${BATS_TEST_DIRNAME}/fixtures/nodes-etcd.json" ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh" \
    STUB_NODE_COUNT=5 run --separate-stderr "${ROOT}/scripts/etcd.sh" snapshot
  [ "${status}" -eq 0 ]
  [ "${#lines[@]}" -eq 1 ]
  [[ "${output}" == "${HOME}/.local/state/orrery/local/etcd/"*.db.age ]]
  [ -n "${stderr}" ]
}

@test "the deviations carry a standard comment with their reason (S91)" {
  grep -q '# standard S11: a virsh wrapper; only -c is allowed before the subcommand' "${ROOT}/scripts/virt.sh"
  grep -q '# standard S63: the factory publishes no checksum; the pin is committed after the first download and every later run is verified' "${ROOT}/scripts/image.sh"
  grep -q '# standard S63: the factory publishes no checksum; the pin is committed after the first download and every later run is verified' "${ROOT}/scripts/ovh-image.sh"
  grep -q "# standard S36: uploads a guest image to OVH; the host's architecture does not matter" "${ROOT}/scripts/ovh-image.sh"
}
