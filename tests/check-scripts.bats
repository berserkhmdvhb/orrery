#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# scripts/check/actions.sh and scripts/check/scripts.sh (characterisation tests, rule C01: they pin today's verdict lines and exit codes
# before the hardening changes anything). Each test copies scripts/ into its own directory, so REPO_ROOT is the copy, and puts stubs for
# the seven tools (shellcheck, shfmt, ruff, mypy, bats, actionlint, zizmor) first on PATH: the real tools and the real suite never run. A stub prints one line on
# stderr, exits with $STUB_RC_<NAME> (0 when unset) and appends its argv to $STUB_CALLS.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  T="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${T}/.github/workflows" "${T}/tests" "${BATS_TEST_TMPDIR}/bin"
  cp -r "${ROOT}/scripts" "${T}/scripts"
  : > "${T}/.github/workflows/ci.yml"
  : > "${T}/tests/x.bats"
  : > "${T}/tests/x.py"
  # versions.sh reads the real repo's files; the copy's is a stand-in with a settable result
  printf '#!/usr/bin/env bash\nexit "${STUB_RC_VERSIONS:-0}"\n' > "${T}/scripts/check/versions.sh"
  for t in shellcheck shfmt ruff mypy bats actionlint zizmor; do
    printf '#!/usr/bin/env bash\nprintf "%%s %%s\\n" "%s" "$*" >> "${STUB_CALLS}"\nrc=STUB_RC_%s\necho "stub %s output" >&2\nexit "${!rc:-0}"\n' \
      "${t}" "${t^^}" "${t}" > "${BATS_TEST_TMPDIR}/bin/${t}"
    chmod +x "${BATS_TEST_TMPDIR}/bin/${t}"
  done
  export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
  export STUB_CALLS="${BATS_TEST_TMPDIR}/calls"
  : > "${STUB_CALLS}"
  unset CI GITHUB_ACTIONS DRY_RUN STUB_RC_SHELLCHECK STUB_RC_SHFMT STUB_RC_RUFF STUB_RC_MYPY STUB_RC_BATS STUB_RC_ACTIONLINT STUB_RC_ZIZMOR STUB_RC_VERSIONS
  export NO_COLOR=1
  export BATS_JOBS=1 # the older tests pin the serial command; the BATS_JOBS tests set their own
}

nscripts() { find "${T}/scripts" -name '*.sh' | wc -l; }

# --- check/actions.sh --------------------------------------------------------------------------------------------------------------
@test "actions.sh: both tools clean: two ✓ lines, the result line, exit 0" {
  run --separate-stderr "${T}/scripts/check/actions.sh"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
  grep -qx '✓ actionlint: .github/workflows is clean' <<<"${stderr}"
  grep -qx '✓ zizmor: .github has no findings' <<<"${stderr}"
  [[ "${stderr}" == *"✓ 2 checks passed ("* ]]
  [ "$(cat "${STUB_CALLS}")" = $'actionlint \nzizmor --offline --no-progress .github' ]
}

@test "actions.sh: actionlint fails: its output, the ✗ line, zizmor still runs, 1 of 2 failed, exit 1" {
  STUB_RC_ACTIONLINT=1 run --separate-stderr "${T}/scripts/check/actions.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"stub actionlint output"* ]]
  grep -qx '✗ actionlint found problems' <<<"${stderr}"
  grep -qx '✓ zizmor: .github has no findings' <<<"${stderr}"
  [[ "${stderr}" == *"✗ 1 of 2 checks failed ("* ]]
}

@test "actions.sh: zizmor fails: its output, the ✗ line, 1 of 2 failed, exit 1" {
  STUB_RC_ZIZMOR=14 run --separate-stderr "${T}/scripts/check/actions.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"stub zizmor output"* ]]
  grep -qx '✓ actionlint: .github/workflows is clean' <<<"${stderr}"
  grep -qx '✗ zizmor found problems' <<<"${stderr}"
  [[ "${stderr}" == *"✗ 1 of 2 checks failed ("* ]]
}

@test "actions.sh: both fail: 2 of 2 failed, exit 1" {
  STUB_RC_ACTIONLINT=1 STUB_RC_ZIZMOR=1 run --separate-stderr "${T}/scripts/check/actions.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ 2 of 2 checks failed ("* ]]
}

@test "actions.sh: a missing tool is exit 127 with the make tools hint" {
  rm "${BATS_TEST_TMPDIR}/bin/zizmor"
  # the pinned tools of the copy are absent; keep real tools out of the way with a PATH of the stubs and the system directories
  PATH="${BATS_TEST_TMPDIR}/bin:/usr/bin:/bin" run -127 --separate-stderr "${T}/scripts/check/actions.sh"
  [ "${status}" -eq 127 ]
  [[ "${stderr}" == *"zizmor not found; run make tools"* ]]
}

# --- check/scripts.sh --------------------------------------------------------------------------------------------------------------
@test "scripts.sh: every step passes: six ✓ lines in order, the result line, exit 0" {
  run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 0 ]
  n="$(nscripts)"
  [[ "${stderr}" == *"✓ shellcheck: ${n} scripts and the bats files are clean"*"✓ shfmt -d -i 2 -ci: ${n} scripts are formatted"*"✓ ruff: "*" Python files are clean and formatted"*"✓ mypy --strict: "*" Python files type-check"*"✓ bats tests/"*"✓ versions.sh"*"✓ 6 checks passed ("* ]]
  # the stub bats got the copy's tests/, never the real suite
  grep -qx 'bats tests/' "${STUB_CALLS}"
  grep -q '^shellcheck .*scripts/check/scripts.sh .*tests/x.bats$' "${STUB_CALLS}"
  grep -q '^shfmt -d -i 2 -ci .*scripts/check/scripts.sh' "${STUB_CALLS}"
}

# BATS_JOBS: the stub bats records its argv, rush is a stub too (or absent)
stub_rush() { printf '#!/usr/bin/env bash\nexit 0\n' > "${BATS_TEST_TMPDIR}/bin/rush" && chmod +x "${BATS_TEST_TMPDIR}/bin/rush"; }

@test "scripts.sh: BATS_JOBS=1 runs bats without --jobs and needs no rush" {
  BATS_JOBS=1 run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 0 ]
  grep -qx 'bats tests/' "${STUB_CALLS}"
  grep -qx '✓ bats tests/ (1 job)' <<<"${stderr}"
  run ! grep -q -- '--jobs' "${STUB_CALLS}"
}

@test "scripts.sh: BATS_JOBS=4 passes --jobs 4 --no-parallelize-within-files and names 4 jobs" {
  stub_rush
  BATS_JOBS=4 run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 0 ]
  grep -qx 'bats --jobs 4 --parallel-binary-name rush --no-parallelize-within-files tests/' "${STUB_CALLS}"
  grep -qx '✓ bats tests/ (4 jobs)' <<<"${stderr}"
}

@test "scripts.sh: BATS_JOBS=4 without rush is exit 127 with the make tools hint" {
  PATH="${BATS_TEST_TMPDIR}/bin:/usr/bin:/bin" BATS_JOBS=4 run -127 --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 127 ]
  [[ "${stderr}" == *"rush not found; run make tools"* ]]
}

@test "scripts.sh: BATS_JOBS unset (or empty) uses the core count" {
  stub_rush
  n="$(getconf _NPROCESSORS_ONLN)"
  BATS_JOBS='' run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 0 ]
  if [ "${n}" -gt 1 ]; then
    grep -qx "bats --jobs ${n} --parallel-binary-name rush --no-parallelize-within-files tests/" "${STUB_CALLS}"
  else
    grep -qx 'bats tests/' "${STUB_CALLS}"
  fi
}

@test "scripts.sh: BATS_JOBS=0, -1 and x exit 2 naming BATS_JOBS, and nothing runs" {
  for v in 0 -1 x 2x ''"'"' 3'"'"; do
    BATS_JOBS="${v}" run --separate-stderr "${T}/scripts/check/scripts.sh"
    [ "${status}" -eq 2 ]
    [[ "${stderr}" == *"BATS_JOBS"* ]]
  done
  [ ! -s "${STUB_CALLS}" ]
}

@test "scripts.sh: files tagged serial run in a second pass, counted in the one bats line" {
  stub_rush
  printf '# bats file_tags=serial\n@test "a" { :; }\n' > "${T}/tests/s.bats"
  BATS_JOBS=3 run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 0 ]
  grep -qx 'bats --jobs 3 --parallel-binary-name rush --no-parallelize-within-files --filter-tags !serial tests/' "${STUB_CALLS}"
  grep -qx 'bats --filter-tags serial tests/' "${STUB_CALLS}"
  [[ "${stderr}" == *"✓ 6 checks passed ("* ]]
}

@test "scripts.sh: a tag that only ends in serial (notserial) is not the serial tag" {
  stub_rush
  printf '# bats file_tags=notserial\n@test "a" { :; }\n' > "${T}/tests/s.bats"
  BATS_JOBS=3 run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "$(grep -c '^bats ' "${STUB_CALLS}")" -eq 1 ]
  printf '# bats file_tags=fast, serial\n@test "a" { :; }\n' > "${T}/tests/s.bats"
  : > "${STUB_CALLS}"
  BATS_JOBS=3 run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "$(grep -c '^bats ' "${STUB_CALLS}")" -eq 2 ]
}

@test "scripts.sh: no file tagged serial: no second pass" {
  stub_rush
  BATS_JOBS=3 run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "$(grep -c '^bats ' "${STUB_CALLS}")" -eq 1 ]
}

@test "scripts.sh: a failing serial pass fails the bats line" {
  stub_rush
  printf '# bats file_tags=serial\n@test "a" { :; }\n' > "${T}/tests/s.bats"
  # the stub bats fails only on the serial pass
  printf '#!/usr/bin/env bash\nprintf "bats %%s\\n" "$*" >> "${STUB_CALLS}"\n[[ "$*" == *"--filter-tags serial"* ]] && exit 1\nexit 0\n' > "${BATS_TEST_TMPDIR}/bin/bats"
  BATS_JOBS=3 run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ bats tests/ (see above)' <<<"${stderr}"
}

@test "scripts.sh: the bats step runs without the run-wide settings (V=1, ORRERY_ENV, DRY_RUN, ...), and keeps GITHUB_ACTIONS, CI and the test timeout" {
  printf '#!/usr/bin/env bash\nprintf "ENV %%s\\n" "V=${ORRERY_VERBOSE-unset} Y=${ORRERY_YES-unset} E=${ORRERY_ENV-unset} N=${ORRERY_NODES_FILE-unset} P=${ORRERY_PINS_DIR-unset} D=${DRY_RUN-unset} G=${GITHUB_ACTIONS-unset} C=${CI-unset} T=${BATS_TEST_TIMEOUT-unset}" >> "${STUB_CALLS}"\n' > "${BATS_TEST_TMPDIR}/bin/bats"
  GITHUB_ACTIONS=true CI=true ORRERY_VERBOSE=1 ORRERY_YES=1 ORRERY_ENV=ovh ORRERY_NODES_FILE=/x ORRERY_PINS_DIR=/y DRY_RUN=1 run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 0 ]
  grep -qx 'ENV V=unset Y=unset E=unset N=unset P=unset D=unset G=true C=true T=60' "${STUB_CALLS}"
}

@test "scripts.sh: shellcheck fails: its output, the ✗ line, the other steps still run, 1 of 6 failed, exit 1" {
  STUB_RC_SHELLCHECK=1 run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"stub shellcheck output"* ]]
  grep -qx '✗ shellcheck found problems' <<<"${stderr}"
  grep -q '✓ shfmt' <<<"${stderr}"
  [[ "${stderr}" == *"✗ 1 of 6 checks failed ("* ]]
}

@test "scripts.sh: shfmt fails: its output, the ✗ line with the fix hint, 1 of 6 failed, exit 1" {
  STUB_RC_SHFMT=1 run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"stub shfmt output"* ]]
  grep -qx '✗ shfmt: the scripts are not formatted (run: shfmt -w -i 2 -ci scripts)' <<<"${stderr}"
  [[ "${stderr}" == *"✗ 1 of 6 checks failed ("* ]]
}

@test "scripts.sh: bats fails: the ✗ line, 1 of 6 failed, exit 1" {
  STUB_RC_BATS=1 run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"stub bats output"* ]]
  grep -qx '✗ bats tests/ (see above)' <<<"${stderr}"
  [[ "${stderr}" == *"✗ 1 of 6 checks failed ("* ]]
}

@test "scripts.sh: versions.sh fails: the ✗ line, 1 of 6 failed, exit 1" {
  STUB_RC_VERSIONS=1 run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 1 ]
  grep -qx '✗ versions.sh (see above)' <<<"${stderr}"
  [[ "${stderr}" == *"✗ 1 of 6 checks failed ("* ]]
}

@test "scripts.sh: every step fails: 6 of 6 failed, exit 1" {
  STUB_RC_SHELLCHECK=1 STUB_RC_SHFMT=1 STUB_RC_RUFF=1 STUB_RC_MYPY=1 STUB_RC_BATS=1 STUB_RC_VERSIONS=1 run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ 6 of 6 checks failed ("* ]]
}

@test "scripts.sh: ruff and mypy run after shfmt, on every Python file, with no cache files" {
  run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 0 ]
  grep -qx 'ruff check --no-cache scripts/compare_configs.py scripts/safe_extract.py tests/x.py' "${STUB_CALLS}"
  grep -qx 'ruff format --check --no-cache scripts/compare_configs.py scripts/safe_extract.py tests/x.py' "${STUB_CALLS}"
  grep -qx 'mypy --cache-dir=/dev/null scripts/compare_configs.py scripts/safe_extract.py tests/x.py' "${STUB_CALLS}"
  [ "$(grep -n '^shfmt\|^ruff check\|^mypy\|^bats' "${STUB_CALLS}" | cut -d: -f2 | cut -d' ' -f1 | uniq | tr '\n' ' ')" = 'shfmt ruff mypy bats ' ]
}

@test "scripts.sh: ruff fails: its output, the ✗ line with the fix hint, mypy still runs, 1 of 6 failed, exit 1" {
  STUB_RC_RUFF=1 run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"stub ruff output"* ]]
  grep -qx '✗ ruff: the Python files have lint findings or are not formatted (run: make scripts-fmt)' <<<"${stderr}"
  grep -q '✓ mypy' <<<"${stderr}"
  [[ "${stderr}" == *"✗ 1 of 6 checks failed ("* ]]
}

@test "scripts.sh: mypy fails: its output, the ✗ line, 1 of 6 failed, exit 1" {
  STUB_RC_MYPY=1 run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"stub mypy output"* ]]
  grep -qx '✗ mypy: type errors in the Python files (see above)' <<<"${stderr}"
  [[ "${stderr}" == *"✗ 1 of 6 checks failed ("* ]]
}

@test "scripts.sh: no Python file at all is an error, never a pass" {
  rm "${T}"/scripts/*.py "${T}"/tests/*.py
  run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -ne 0 ]
  [[ "${stderr}" == *"no Python files under scripts/ or tests/"* ]]
}
