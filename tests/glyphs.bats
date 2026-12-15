#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# The glyph variables with their ASCII fallback (S21) and the bash version check (S05), both in scripts/lib/common.sh.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  LIB="${ROOT}/scripts/lib/common.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES ORRERY_ASCII ORRERY_BANNER ORRERY_BANNER_SHOWN ORRERY_RUN_ID ORRERY_MAKE_TARGET
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}"
  T="${BATS_TEST_TMPDIR}/t.sh"
}

# mk BODY: a scratch script that sources the library, parses its arguments, then runs BODY.
mk() {
  printf '#!/bin/bash\nsource "%s"\nparse_args "$@"\n%s\n' "${LIB}" "$1" >"${T}"
  chmod +x "${T}"
}

# glyphs: the glyph variables of a shell that sources the library, space-separated; the caller sets the locale variables.
glyphs() {
  bash -c 'source "$1"; printf "%s " "${G_OK}" "${G_FAIL}" "${G_WARN}" "${G_RUN}" "${G_READ}" "${G_ELLIPSIS}" "${G_BOX_TL}${G_BOX_H}${G_BOX_V}"' _ "${LIB}"
}

@test "glyphs: UTF-8 by default" {
  LC_ALL=C.UTF-8 run glyphs
  [ "${status}" -eq 0 ]
  [ "${output}" = "✓ ✗ ⚠ ▶ ▷ … ╔═║ " ]
}

@test "glyphs: LC_ALL=C gives the ASCII set" {
  LC_ALL=C run glyphs
  [ "${output}" = "ok x ! > < ... +-| " ]
}

@test "glyphs: ORRERY_ASCII=1 gives the ASCII set under UTF-8" {
  LC_ALL=C.UTF-8 ORRERY_ASCII=1 run glyphs
  [ "${output}" = "ok x ! > < ... +-| " ]
}

@test "glyphs: the locale's own precedence, LC_ALL then LC_CTYPE then LANG; all unset is UTF-8" {
  run env -u LC_ALL -u LC_CTYPE -u LANG bash -c 'source "$1"; printf %s "${G_OK}"' _ "${LIB}"
  [ "${output}" = "✓" ]
  run env LC_ALL=C.UTF-8 LANG=C bash -c 'source "$1"; printf %s "${G_OK}"' _ "${LIB}"
  [ "${output}" = "✓" ]
  run env -u LC_ALL LC_CTYPE=C LANG=C.UTF-8 bash -c 'source "$1"; printf %s "${G_OK}"' _ "${LIB}"
  [ "${output}" = "ok" ]
  run env -u LC_ALL -u LC_CTYPE LANG=en_US.utf8 bash -c 'source "$1"; printf %s "${G_OK}"' _ "${LIB}"
  [ "${output}" = "✓" ]
  run env -u LC_ALL -u LC_CTYPE LANG=POSIX bash -c 'source "$1"; printf %s "${G_OK}"' _ "${LIB}"
  [ "${output}" = "ok" ]
}

@test "ORRERY_ASCII=x is a usage error, exit 2" {
  ORRERY_ASCII=x run bash -c 'source "$1"' _ "${LIB}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"ORRERY_ASCII=x: use 1 or 0"* ]]
}

@test "ASCII: no printer, banner or summary prints a byte above 127" {
  mk 'run_banner "demo"; banner "title" "sub"; step "one"; info i; ok fine; warn w; pass p; alert a; _print_cmd echo hi; retry --attempts 2 --delay 1 --timeout 5 -- false || true; fail f || true; summary || true'
  LC_ALL=C ORRERY_BANNER=box run --separate-stderr "${T}"
  [ "${status}" -eq 1 ]
  [ -n "${stderr}" ]
  [ -z "$(printf '%s' "${stderr}" | LC_ALL=C grep -P '[\x80-\xFF]' || true)" ]
  [[ "${stderr}" == *"+----"* ]]
  [[ "${stderr}" == *"> echo hi"* ]]
  [[ "${stderr}" == *"x f"* ]]
}

@test "ASCII: the box keeps its 60 columns" {
  mk 'run_banner "demo"'
  LC_ALL=C ORRERY_BANNER=box run --separate-stderr "${T}"
  [ "${stderr_lines[0]}" = "+$(printf '%58s' '' | tr ' ' '-')+" ]
  [ "${#stderr_lines[1]}" -eq 60 ]
}

@test "UTF-8: the printers print the characters they always printed" {
  mk 'ok fine; pass p; fail f || true; alert a; _print_cmd echo hi; summary || true'
  LC_ALL=C.UTF-8 run --separate-stderr "${T}"
  [[ "${stderr_lines[0]}" == "t.sh: ✓ fine" ]]
  [[ "${stderr_lines[1]}" == "✓ p" ]]
  [[ "${stderr_lines[2]}" == "✗ f" ]]
  [[ "${stderr_lines[3]}" == "⚠ a" ]]
  [[ "${stderr_lines[4]}" == "▶ echo hi" ]]
  # the run time is whole SECONDS and can read 0 or 1 (a run that starts late in a second); the glyph is what this test checks
  [[ "${stderr_lines[5]}" == "✗ 1 of 2 checks failed ("[0-9]*"s)" ]]
}

@test "bash check: _bash_ok 4 refuses with exit 2 and the message, _bash_ok 5 accepts" {
  run --separate-stderr bash -c 'source "$1"; _bash_ok 4; echo not-reached' _ "${LIB}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" =~ ^orrery\ needs\ bash\ 5\ or\ newer\ \(found\ [0-9]+\.[0-9]+[^\)]*\)\;\ install\ it\ with\ your\ package\ manager$ ]]
  [[ "${output}" != *not-reached* ]]
  run bash -c 'source "$1"; _bash_ok 5; _bash_ok 6; echo reached' _ "${LIB}"
  [ "${status}" -eq 0 ]
  [ "${output}" = reached ]
}

@test "bash check: it is the first statement of the library, before strict mode" {
  local call set_line
  call="$(grep -n '^_bash_ok "\${BASH_VERSINFO\[0\]}"' "${LIB}" | head -1 | cut -d: -f1)"
  set_line="$(grep -n '^set -Eeuo pipefail' "${LIB}" | head -1 | cut -d: -f1)"
  [ -n "${call}" ]
  [ "${call}" -lt "${set_line}" ]
  # only comments, blanks and the function definition come before it
  run bash -c 'sed -n "1,$(($2 - 1))p" "$1" | grep -v -E "^(#|$)" | grep -v -E "^_bash_ok\(\)|^  |^}"' _ "${LIB}" "${call}"
  [ -z "${output}" ]
}

@test "every test file runs with a UTF-8 locale, whatever the caller's" {
  local d="${BATS_TEST_TMPDIR}/suite"
  mkdir -p "${d}"
  cp "${BATS_TEST_DIRNAME}/setup_suite.bash" "${d}/"
  cat >"${d}/locale.bats" <<EOS
@test "locale" {
  [[ "\${LC_ALL}" == C.UTF-8 ]]
  source "${LIB}"
  [[ "\${G_OK}" == ✓ ]]
}
EOS
  run env LC_ALL=C LANG=C bats "${d}/locale.bats"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ok 1 locale"* ]]
}

@test "every test file runs without the caller's CI variables (GITHUB_ACTIONS, CI)" {
  local d="${BATS_TEST_TMPDIR}/suite-ci"
  mkdir -p "${d}"
  cp "${BATS_TEST_DIRNAME}/setup_suite.bash" "${d}/"
  cat >"${d}/ci.bats" <<'EOS'
@test "ci" {
  [[ -z "${GITHUB_ACTIONS+x}" && -z "${CI+x}" ]]
}
EOS
  run env GITHUB_ACTIONS=true CI=true bats "${d}/ci.bats"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ok 1 ci"* ]]
}

@test "every test file runs without the caller's ORRERY_*, DRY_RUN and NO_COLOR" {
  local d="${BATS_TEST_TMPDIR}/suite-env"
  mkdir -p "${d}"
  cp "${BATS_TEST_DIRNAME}/setup_suite.bash" "${d}/"
  cat >"${d}/env.bats" <<'EOS'
@test "env" {
  [[ -z "$(compgen -v ORRERY_)" && -z "${DRY_RUN+x}" && -z "${NO_COLOR+x}" ]]
}
EOS
  run env ORRERY_MAKE_TARGET=x ORRERY_RUN_ID=y ORRERY_ENV=ovh ORRERY_YES=1 DRY_RUN=1 NO_COLOR=1 bats "${d}/env.bats"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ok 1 env"* ]]
}

@test "every test file runs with a suite HOME, never the caller's" {
  local d="${BATS_TEST_TMPDIR}/suite-home" caller="${BATS_TEST_TMPDIR}/caller-home"
  mkdir -p "${d}" "${caller}"
  cp "${BATS_TEST_DIRNAME}/setup_suite.bash" "${d}/"
  cat >"${d}/home.bats" <<'EOS'
@test "home" {
  [[ "${HOME}" == "${BATS_RUN_TMPDIR}/home" && -d "${HOME}" ]]
  [[ -z "${XDG_STATE_HOME+x}" && -z "${XDG_CONFIG_HOME+x}" && -z "${XDG_CACHE_HOME+x}" && -z "${XDG_DATA_HOME+x}" ]]
}
EOS
  run env HOME="${caller}" XDG_STATE_HOME="${caller}/state" XDG_CONFIG_HOME="${caller}/config" bats "${d}/home.bats"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ok 1 home"* ]]
  [ -z "$(ls -A "${caller}")" ]
}

# The scan skips comments (a whole line, or after ` #`) and quoted heredocs (the usage text is prose that quotes the glyphs, never printed as a status).
@test "no script prints a bare glyph: every ✓ ✗ ⚠ ▶ outside common.sh comes from a G_ variable or a printer" {
  cd "${ROOT}"
  local f files=()
  for f in scripts/*.sh scripts/check/*.sh scripts/lib/*.sh; do
    [ "${f}" = scripts/lib/common.sh ] || files+=("${f}")
  done
  run awk '
    FNR == 1 { term = "" }
    term != "" { if ($0 == term) term = ""; next }
    /^[ \t]*#/ { next }
    { line = $0; sub(/[ \t]#.*/, "", line) }
    line ~ /[✓✗⚠▶…·→─╔╗╚╝═║]/ { print FILENAME ":" FNR ": " $0 }
    match($0, /<<-?[ ]*.?[A-Za-z_]+/) { t = substr($0, RSTART, RLENGTH); gsub(/[^A-Za-z_]/, "", t); term = t }' \
    "${files[@]}"
  [ -z "${output}" ] || {
    printf '%s\n' "${output}"
    false
  }
}
