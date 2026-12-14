#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# run_banner (scripts/lib/common.sh): the framed header of a run, in three forms, on stderr.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  LIB="${ROOT}/scripts/lib/common.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES ORRERY_BANNER ORRERY_BANNER_SHOWN ORRERY_RUN_ID ORRERY_MAKE_TARGET OS_REGION_NAME
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}"
  T="${BATS_TEST_TMPDIR}/t.sh"
}

# mk BODY: a scratch script that sources the library, parses its arguments, then runs BODY.
mk() {
  printf '#!/bin/bash\nsource "%s"\nparse_args "$@"\n%s\n' "${LIB}" "$1" >"${T}"
  chmod +x "${T}"
}

# A line's length in characters. The banner holds ── and ·, which are several bytes each, and bash counts bytes in
# a C locale (a run without LANG, as `env -i` gives); _cut counts under C.UTF-8, so the check must too.
chars() {
  local LC_ALL=C.UTF-8
  printf '%s' "${#1}"
}

@test "plain form: title, environment with git state, UTC time with run id, command; all on stderr" {
  mk 'run_banner "cluster up"; echo data'
  ORRERY_BANNER=plain run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  [ "${output}" = data ]
  [ "${#stderr_lines[@]}" -eq 4 ]
  [ "${stderr_lines[0]}" = "orrery · cluster up" ]
  [[ "${stderr_lines[1]}" =~ ^environment\ local\ ·\ .+(@[0-9a-f]+\ \((clean|dirty)\)|…)$ ]] # the line is cut at 60 characters: a long branch name pushes the commit out
  [[ "${stderr_lines[2]}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9:]{8}Z\ ·\ run\ [0-9a-f]{6}$ ]]
  [[ "${stderr_lines[3]}" == "command: "* ]]
}

@test "local shows no region; a loaded region shows after the environment" {
  mk 'run_banner x'
  ORRERY_BANNER=plain run --separate-stderr "${T}"
  [[ "${stderr}" != *region* ]]
  ORRERY_ENV=ovh OS_REGION_NAME=UK1 ORRERY_BANNER=plain run --separate-stderr "${T}"
  [[ "${stderr_lines[1]}" == "environment ovh · region UK1 · "* ]]
}

@test "box form: four framed lines, at most 60 columns, with a 100-character title cut with …" {
  mk 'run_banner "$(printf "t%.0s" $(seq 100))"'
  ORRERY_BANNER=box run --separate-stderr "${T}"
  [ "${#stderr_lines[@]}" -eq 6 ]
  [[ "${stderr_lines[0]}" == ╔═*═╗ ]]
  [[ "${stderr_lines[5]}" == ╚═*═╝ ]]
  [[ "${stderr_lines[1]}" == "║ orrery · ttt"*"…"*" ║" ]]
  local l
  for l in "${stderr_lines[@]}"; do
    [ "$(printf '%s' "${l}" | LC_ALL=C.UTF-8 wc -m)" -eq 60 ]
  done
}

@test "the box is chosen on a terminal; NO_COLOR and -q take it away" {
  mk 'run_banner x'
  TERM=xterm run script -qec "${T}" /dev/null
  [[ "${output}" == *"╔"* ]]
  NO_COLOR=1 TERM=xterm run script -qec "${T}" /dev/null
  [[ "${output}" != *"╔"* ]]
  [[ "${output}" == *"orrery · x"* ]]
  TERM=xterm run script -qec "${T} -q" /dev/null
  [[ "${output}" != *"orrery · x"* ]]
}

@test "group form under GITHUB_ACTIONS: ::group:: with the title, then the facts and the command uncut" {
  mk 'run_banner "$(printf "t%.0s" $(seq 100))"'
  GITHUB_ACTIONS=true run --separate-stderr "${T}"
  [ "${stderr_lines[0]}" = "::group::orrery · $(printf 't%.0s' $(seq 100))" ]
  [[ "${stderr_lines[1]}" =~ ^environment\ local\ ·\ .+(@[0-9a-f]+\ \((clean|dirty)\)|…)$ ]] # the line is cut at 60 characters: a long branch name pushes the commit out
  [[ "${stderr_lines[2]}" =~ ^[0-9]{4}-.*\ ·\ run\ [0-9a-f]{6}$ ]]
  [[ "${stderr_lines[3]}" == "command: "* ]]
  [[ "${stderr}" == *"::endgroup::"* ]]
}

@test "plain form is the default off a terminal, and -q prints nothing" {
  mk 'run_banner x'
  run --separate-stderr "${T}"
  [ "${stderr_lines[0]}" = "orrery · x" ]
  run --separate-stderr "${T}" -q
  [ -z "${stderr}" ]
}

@test "the command fact: make target and script with its arguments, repo-relative" {
  ORRERY_BANNER=plain ORRERY_MAKE_TARGET=status ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh" run --separate-stderr "${ROOT}/scripts/status.sh" --check
  [[ "${stderr}" == *$'\n'"command: make status → scripts/status.sh --check"$'\n'* ]]
  ORRERY_BANNER=plain ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh" run --separate-stderr "${ROOT}/scripts/status.sh" --check
  [[ "${stderr}" == *$'\n'"command: scripts/status.sh --check"$'\n'* ]]
  ORRERY_BANNER=box ORRERY_MAKE_TARGET=status ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh" run --separate-stderr "${ROOT}/scripts/status.sh"
  [[ "${stderr}" == *"║ command: make status → scripts/status.sh "*" ║"* ]]
}

@test "make exports the goal as typed and a run id the script prints" {
  ORRERY_BANNER=plain ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh" run --separate-stderr make -C "${ROOT}" status
  [[ "${stderr}" == *$'\n'"command: make status → scripts/status.sh"$'\n'* ]]
  [[ "${stderr}" =~ run\ [0-9a-f]{6}$'\n' ]]
}

@test "the command is masked, and cut with … at 60 columns in every form" {
  mkdir -p "${HOME}/.local/state/orrery/ovh"
  printf '{"api_address":"203.0.113.7","nodes":{}}\n' >"${HOME}/.local/state/orrery/ovh/endpoints.json"
  mk 'run_banner x'
  # The banner shows the script's absolute path, so a long TMPDIR would cut the line before <api>: run a copy from a short fixed path.
  local short
  short="$(TMPDIR=/tmp mktemp -d)"
  cp "${T}" "${short}/t.sh"
  ORRERY_ENV=ovh ORRERY_BANNER=plain run --separate-stderr "${short}/t.sh" 203.0.113.7
  [[ "${stderr}" != *"203.0.113.7"* ]]
  [[ "${stderr_lines[3]}" == *"<api>" ]]
  local long
  long=$(printf 'a%.0s' $(seq 100))
  local f
  for f in plain box; do
    ORRERY_BANNER="${f}" run --separate-stderr "${short}/t.sh" "${long}"
    [[ "${stderr}" == *"command: "*"…"* ]]
    while IFS= read -r l; do
      [ "$(printf '%s' "${l}" | LC_ALL=C.UTF-8 wc -m)" -le 60 ]
    done <<<"${stderr}"
  done
  rm -f "${short}/t.sh"
  rmdir "${short}"
}

@test "the run id is six hex characters, made once and inherited by a child script" {
  mk 'echo "${ORRERY_RUN_ID}"; bash -c "echo \$ORRERY_RUN_ID"'
  run "${T}"
  [[ "${lines[0]}" =~ ^[0-9a-f]{6}$ ]]
  [ "${lines[0]}" = "${lines[1]}" ]
  ORRERY_RUN_ID=abc123 run "${T}"
  [ "${lines[0]}" = abc123 ]
  [ "${lines[1]}" = abc123 ]
}

@test "every script a make target runs calls run_banner, or declares data_script" {
  local t s n=0
  # make target -> script: the first scripts/*.sh in each recipe (up runs two make goals, so it has none)
  while read -r t s; do
    n=$((n + 1))
    grep -q '^[[:space:]]*run_banner \|^data_script\|^[[:space:]]*data_script' "${ROOT}/${s}" || {
      echo "make ${t} -> ${s}: no run_banner and no data_script"
      return 1
    }
  done < <(awk '/^[a-z][a-z0-9-]*:/ { split($1, a, ":"); t = a[1]; next } /^\t/ && t != "" && match($0, /scripts\/[a-z\/-]+\.sh/) { print t, substr($0, RSTART, RLENGTH); t = "" }' "${ROOT}/Makefile")
  [ "${n}" -ge 30 ]
}

@test "no script that declares data_script calls run_banner on its data path" {
  local f
  for f in redact tofu virt; do
    ! grep -q '^[[:space:]]*run_banner ' "${ROOT}/scripts/${f}.sh"
  done
}

@test "one box per run: a child script of the run prints one compact line, a sibling or another run a box" {
  mk 'run_banner parent'
  printf '#!/bin/bash\nsource "%s"\nparse_args "$@"\nrun_banner child\n' "${LIB}" >"${BATS_TEST_TMPDIR}/child.sh"
  chmod +x "${BATS_TEST_TMPDIR}/child.sh"
  mk 'run_banner parent; "'"${BATS_TEST_TMPDIR}"'/child.sh" a b'
  ORRERY_BANNER=plain run --separate-stderr "${T}"
  [ "$(grep -c '^orrery · ' <<<"${stderr}")" -eq 1 ]
  [[ "${stderr_lines[4]}" == "── orrery · child · "* && "$(chars "${stderr_lines[4]}")" -le 60 ]]
  [ "${#stderr_lines[@]}" -eq 5 ]
  # siblings: two separate invocations with one run id and no marker (as make starts them) print a box each
  mk 'run_banner one'
  ORRERY_RUN_ID=abc123 ORRERY_BANNER=plain run --separate-stderr "${T}"
  [ "${#stderr_lines[@]}" -eq 4 ]
  ORRERY_RUN_ID=abc123 ORRERY_BANNER=plain run --separate-stderr "${T}"
  [ "${#stderr_lines[@]}" -eq 4 ]
  # a marker from another run does not hide the box
  ORRERY_RUN_ID=abc123 ORRERY_BANNER_SHOWN=ffffff ORRERY_BANNER=plain run --separate-stderr "${T}"
  [ "${#stderr_lines[@]}" -eq 4 ]
}
