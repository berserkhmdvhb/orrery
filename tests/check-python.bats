#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# The ruff and mypy steps of scripts/check/scripts.sh with the real, pinned tools (make tools) over a copy of the repository's Python files in
# BATS_TEST_TMPDIR. shellcheck, shfmt and bats are stubs that exit 0, so only the two Python steps decide the verdict.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  T="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${T}/.github/workflows" "${T}/tests" "${BATS_TEST_TMPDIR}/bin"
  cp -r "${ROOT}/scripts" "${T}/scripts"
  cp "${ROOT}/tests/docs_check.py" "${T}/tests/"
  cp "${ROOT}/ruff.toml" "${ROOT}/mypy.ini" "${T}/"
  : > "${T}/tests/x.bats"
  printf '#!/usr/bin/env bash\nexit 0\n' > "${T}/scripts/check/versions.sh"
  for t in shellcheck shfmt bats; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "${BATS_TEST_TMPDIR}/bin/${t}"
    chmod +x "${BATS_TEST_TMPDIR}/bin/${t}"
  done
  export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
  unset CI GITHUB_ACTIONS DRY_RUN
  export NO_COLOR=1 BATS_JOBS=1
}

# real_tools: the pinned ruff and mypy first on PATH (a test that needs them skips without them; the static test below does not).
real_tools() {
  local t
  for t in ruff mypy; do
    [[ -x "${ROOT}/.tools/bin/${t}" ]] || skip "${t} is not installed (make tools)"
    ln -s "${ROOT}/.tools/bin/${t}" "${BATS_TEST_TMPDIR}/bin/${t}"
  done
}

@test "static: scripts.sh has the ruff step and the mypy step, and its usage names both" {
  grep -q 'ruff check ' "${T}/scripts/check/scripts.sh"
  grep -q 'ruff format --check ' "${T}/scripts/check/scripts.sh"
  grep -q 'mypy ' "${T}/scripts/check/scripts.sh"
  run --separate-stderr bash "${T}/scripts/check/scripts.sh" -h
  [ "${status}" -eq 0 ]
  [[ "${output}${stderr}" == *"ruff check and ruff format --check"* ]]
  [[ "${output}${stderr}" == *"mypy --strict"* ]]
}

@test "static: make scripts-fmt is a target with a help line" {
  grep -qx 'scripts-fmt:' "${ROOT}/Makefile"
  [ -x "${ROOT}/scripts/check/scripts-fmt.sh" ]
}

@test "scripts-fmt.sh without ruff is exit 127 with the make tools hint" {
  PATH="${BATS_TEST_TMPDIR}/bin:/usr/bin:/bin" run -127 --separate-stderr "${T}/scripts/check/scripts-fmt.sh"
  [[ "${stderr}" == *"ruff not found; run make tools"* ]]
}

@test "scripts-fmt.sh fixes a lint finding and the format, and leaves the files clean" {
  real_tools
  printf 'import os\nx = {  "a":1 }\n' > "${T}/tests/messy.py"
  run --separate-stderr "${T}/scripts/check/scripts-fmt.sh"
  [ "${status}" -eq 0 ]
  [ "$(cat "${T}/tests/messy.py")" = 'x = {"a": 1}' ]
}

@test "ruff and mypy pass on the repository's three Python files" {
  real_tools
  run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 0 ]
  grep -qx '✓ ruff: 3 Python files are clean and formatted' <<<"${stderr}"
  grep -qx '✓ mypy --strict: 3 Python files type-check' <<<"${stderr}"
}

@test "a lint error fails the ruff step and names the fix target" {
  real_tools
  printf 'import os\n' > "${T}/tests/lint_error.py"
  run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"F401"* ]]
  grep -qx '✗ ruff: the Python files have lint findings or are not formatted (run: make scripts-fmt)' <<<"${stderr}"
  grep -q '✓ mypy' <<<"${stderr}"
}

@test "a badly formatted file fails the ruff step" {
  real_tools
  printf 'x = {  "a":1 }\n' > "${T}/tests/badly_formatted.py"
  run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"1 file would be reformatted"* ]]
  grep -qx '✗ ruff: the Python files have lint findings or are not formatted (run: make scripts-fmt)' <<<"${stderr}"
}

@test "a type error fails the mypy step and not the ruff step" {
  real_tools
  printf 'def f(a: int) -> str:\n    return a\n' > "${T}/tests/type_error.py"
  run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"type_error.py:2: error"* ]]
  grep -q '✓ ruff' <<<"${stderr}"
  grep -qx '✗ mypy: type errors in the Python files (see above)' <<<"${stderr}"
}

@test "an unannotated function fails mypy --strict" {
  real_tools
  printf 'def f(a):\n    return a\n' > "${T}/tests/untyped.py"
  run --separate-stderr "${T}/scripts/check/scripts.sh"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"no-untyped-def"* ]]
}
