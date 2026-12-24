#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# The Lodestar shell standard (S90): the rules that can be read off the scripts statically, each in a test named after its rule, and the map
# of every rule to the test that holds it (docs/operations/scripts.md, "Conformance"). A rule tested elsewhere is mapped, not tested again.
# scripts/scripts-skeleton.sh is read like every other script (it is not executable: tests/script-headers.bats holds that exception).

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  DOC="${ROOT}/docs/operations/scripts.md"
  # The rules of the standard this repository follows: the S-rule headings of the draft of 2026-12-14 (draft 6, S95 verbose reads). The standard
  # lives in another repository, so its list is kept here; a new draft with a new rule changes this list and adds its row to the table.
  STANDARD_RULES="S01 S02 S03 S04 S05 S06 S07 S10 S11 S12 S20 S21 S22 S23 S24 S25 S26 S27 S28 S30 S31 S32 S33 S34 S35 S36 S40 S41 S42 S43 S44 S45 S46
    S50 S51 S52 S53 S54 S55 S60 S61 S62 S63 S70 S71 S72 S80 S81 S82 S83 S84 S85 S88 S89 S90 S91 S92 S93 S94 S95"
}

# scripts: every bash script of the repository (the skeleton included); libs: the libraries.
scripts() { ls "${ROOT}"/scripts/*.sh "${ROOT}"/scripts/check/*.sh; }
libs() { ls "${ROOT}"/scripts/lib/*.sh; }
# code_lines FILE: the lines of FILE that are not comments, with their numbers.
code_lines() { grep -nvE '^[[:space:]]*#' "$1" || true; }

@test "S01: every script starts with #!/usr/bin/env bash; a library has no shebang and starts with # shellcheck shell=bash, or says why in a standard S01 comment" {
  local f bad=""
  for f in $(scripts); do
    [ "$(head -n 1 "${f}")" = '#!/usr/bin/env bash' ] || grep -q '^# standard S01: ' "${f}" || bad+="${f#"${ROOT}"/}: the first line is not #!/usr/bin/env bash"$'\n'
  done
  for f in $(libs); do
    if head -n 1 "${f}" | grep -q '^#!'; then
      grep -q '^# standard S01: ' "${f}" || bad+="${f#"${ROOT}"/}: a library with a shebang needs a '# standard S01:' comment"$'\n'
    else
      head -n 1 "${f}" | grep -q '^# shellcheck shell=bash' || bad+="${f#"${ROOT}"/}: a library starts with # shellcheck shell=bash"$'\n'
    fi
  done
  [ -z "${bad}" ] || { printf '%s' "${bad}"; false; }
}

@test "S03: every script sets set -Eeuo pipefail, or says why in a standard S03 comment" {
  local f bad=""
  for f in $(scripts); do
    grep -qx 'set -Eeuo pipefail' "${f}" || grep -q '^# standard S03: ' "${f}" || bad+="${f#"${ROOT}"/}: no 'set -Eeuo pipefail'"$'\n'
  done
  [ -z "${bad}" ] || { printf '%s' "${bad}"; false; }
}

@test "S05: a library run instead of sourced says it is a library and exits 2; -h exits 0 (common.sh: tests/common.bats)" {
  local f
  for f in "${ROOT}"/scripts/lib/ovh-env.sh "${ROOT}"/scripts/lib/post.sh "${ROOT}"/scripts/lib/redaction.sh "${ROOT}"/scripts/lib/rolling.sh; do
    run --separate-stderr bash "${f}"
    [ "${status}" -eq 2 ] || { echo "${f#"${ROOT}"/}: exit ${status}"; false; }
    [[ "${stderr}" == *"this is a library"* ]] || { echo "${f#"${ROOT}"/}: ${stderr}"; false; }
    run --separate-stderr bash "${f}" -h
    [ "${status}" -eq 0 ] || { echo "${f#"${ROOT}"/} -h: exit ${status}"; false; }
    [ -n "${output}" ]
  done
}

@test "S12: no script calls getopt, which is not portable to macOS (getopts, the builtin, is fine)" {
  local f hits=""
  for f in $(scripts) $(libs); do
    hits+="$(code_lines "${f}" | grep -E '(^|[^A-Za-z_-])getopt([^A-Za-z_s]|$)' | sed "s#^#${f#"${ROOT}"/}:#" || true)"
  done
  [ -z "${hits}" ] || { echo "${hits}"; false; }
}

@test "S40: env files are read as data: every source line of a script names a library of scripts/lib/" {
  local f hits=""
  for f in $(scripts) $(libs); do
    hits+="$(code_lines "${f}" | grep -E '^[0-9]+:[[:space:]]*(source|\.)[[:space:]]' | grep -vE '(lib/|/)(common|ovh-env|post|redaction|rolling)\.sh' | sed "s#^#${f#"${ROOT}"/}:#" || true)"
  done
  [ -z "${hits}" ] || { echo "${hits}"; false; }
}

@test "S54: every curl call a script runs has --max-time" {
  local f hits=""
  for f in $(scripts) $(libs); do
    hits+="$(code_lines "${f}" | grep -E '\b(run|run_read|retry)\b.* curl\b' | grep -v -- '--max-time' | sed "s#^#${f#"${ROOT}"/}:#" || true)"
  done
  [ -z "${hits}" ] || { echo "${hits}"; false; }
}

@test "S80: .shellcheckrc enables require-variable-braces and check-unassigned-uppercase" {
  grep -qx 'enable=require-variable-braces' "${ROOT}/.shellcheckrc"
  grep -qx 'enable=check-unassigned-uppercase' "${ROOT}/.shellcheckrc"
}

@test "S82: every script is named by a bats file" {
  local f b bad=""
  for f in $(scripts); do
    b="${f##*/}"
    grep -qF -- "${b}" "${ROOT}"/tests/*.bats || bad+="no bats file names ${b}"$'\n'
  done
  [ -z "${bad}" ] || { printf '%s' "${bad}"; false; }
}

@test "S85: CI runs the lint and the tests through make scripts-check, after make tools installs the pinned tools" {
  grep -qE '^[[:space:]]*- run: make tools scripts-check$' "${ROOT}/.github/workflows/ci.yml"
}

@test "S94: the suite runs every test under a per-test timeout of at least 60 s" {
  local t
  t="$(grep -oE 'BATS_TEST_TIMEOUT=[0-9]+' "${ROOT}/scripts/check/scripts.sh" | head -n 1)"
  [ -n "${t}" ]
  [ "${t#BATS_TEST_TIMEOUT=}" -ge 60 ]
}

# table_rows: the rows of the Conformance table: rule, how it is held, test (or who checks / why not), tab separated.
table_rows() {
  awk -F' \\| ' '/^## Conformance$/ { f = 1; next } /^## / { f = 0 } f && /^\| S[0-9][0-9] \| / { sub(/^\| /, ""); sub(/ \|$/, ""); print $1 "\t" $2 "\t" $3 }' "${DOC}"
}

@test "S90: every rule in the conformance table names a test that exists, and every S-rule of the standard has a row" {
  local rows rule how what span file name rules="" bad=""
  rows="$(table_rows)"
  [ -n "${rows}" ]
  while IFS=$'\t' read -r rule how what; do
    rules+="${rule} "
    case "${how}" in
      test)
        [[ "${what}" == *'`'* ]] || bad+="${rule}: a test row names no test"$'\n'
        while IFS= read -r span; do
          [ -n "${span}" ] || continue
          file="${span%%: *}"
          name="${span#*: }"
          [ -f "${ROOT}/tests/${file}" ] || { bad+="${rule}: no file tests/${file}"$'\n'; continue; }
          grep -qF -- "@test \"${name}\" {" "${ROOT}/tests/${file}" || bad+="${rule}: no test '${name}' in tests/${file}"$'\n'
        done < <(grep -oE '`[^`]+`' <<<"${what}" | tr -d '`')
        ;;
      review | "not applicable") [ -n "${what}" ] || bad+="${rule}: ${how} names no one and no reason"$'\n' ;;
      *) bad+="${rule}: '${how}' is not test, review or not applicable"$'\n' ;;
    esac
  done <<<"${rows}"
  [ -z "$(comm -3 <(tr ' ' '\n' <<<"${rules}" | grep . | sort) <(tr ' ' '\n' <<<"${STANDARD_RULES}" | grep . | sort))" ] ||
    bad+="the table rows and the standard's rules differ: $(comm -3 <(tr ' ' '\n' <<<"${rules}" | grep . | sort) <(tr ' ' '\n' <<<"${STANDARD_RULES}" | grep . | sort) | tr -d '\t' | tr '\n' ' ')"$'\n'
  [ -z "${bad}" ] || { printf '%s' "${bad}"; false; }
}

@test "S91: every '# standard SNN:' comment names a rule and a reason, and appears in the deviations list" {
  local found listed f hits
  # the comments of the scripts: "file rule", one line each (a reason is required: text after the colon)
  found="$(cd "${ROOT}" && grep -rnE '# standard S[0-9]+' scripts --include='*.sh' | grep -vE '# standard S[0-9]{2}: [^ ].{9,}' || true)"
  [ -z "${found}" ] || { echo "a deviation comment without a rule or a reason: ${found}"; false; }
  found="$(cd "${ROOT}" && grep -rEo '# standard S[0-9]{2}:' scripts --include='*.sh' | sed -E 's/:# standard (S[0-9]{2}):$/ \1/' | sort)"
  [ -n "${found}" ]
  listed="$(awk -F' \\| ' '/^## Deviations$/ { f = 1; next } /^## / { f = 0 } f && /^\| `scripts\// { gsub(/`/, "", $1); sub(/^\| /, "", $1); print $1 " " $2 }' "${DOC}" | sort)"
  [ "${found}" = "${listed}" ] || { echo "comments in the code:"; echo "${found}"; echo "rows in the deviations list:"; echo "${listed}"; false; }
  for f in $(tr ' ' '\n' <<<"${listed}" | grep -E '^S[0-9]{2}$'); do
    [[ " ${STANDARD_RULES//$'\n'/ } " == *" ${f} "* ]] || { echo "${f} is not a rule of the standard"; false; }
  done
  hits="$(wc -l <<<"${found}")"
  echo "# S91: ${hits} deviation comments" >&3
}
