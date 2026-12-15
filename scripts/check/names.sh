#!/usr/bin/env bash
# The names gate: reports names that break NAMING.md (docs/operations/scripts.md, "The names gate").
# Usage: scripts/check/names.sh [--report] [-q]
# Environment: none of its own (DRY_RUN and NO_COLOR are shared)
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

usage() {
  cat <<'EOS'
names.sh: reports the names that break NAMING.md, from the tracked files (git ls-files). A check script (CI runs it through `make scripts-check`).

Usage: scripts/check/names.sh [--report] [-q]
       scripts/check/names.sh -h

  --report   list the violations and exit 0 (for listing; make scripts-check does not use it); without it, any violation exits 1

One line per violation on stdout, `names: <RULE> <subject>: <why>`, then a count line. The subject is a path or `path:name`, never a line number.
Rules are the ids of NAMING.md (convention 2.0.0): N1 (the glossary's "Not" words), N2.4 (file-name case), N2.6 (sequenced docs), N2.7 and N2.8
(environment variants), N3.3, N3.4, N3.6 and N3.8 (environment variables we assign or read, and a number's unit), N4.1 and N4.3 (make targets and script names against the
area words), N5.2 (a function is snake_case), N5.3, N5.4 and N5.5 (shell libraries, handlers, variables), N5.6 (long options are kebab-case), N6.1, N6.3 and N6.6 (OpenTofu), N7.3 (label prefix), N8.2 (workflows),
N11.4 (fixtures), N17 (the shared part's checksum).
tools/naming-exceptions.txt holds one `<RULE> <subject-glob>  # <reason>` per line; blank lines and lines starting with # are allowed.
A malformed line, or one that matches no violation (stale), exits 1 in both modes.

Examples:
  scripts/check/names.sh --report
  scripts/check/names.sh
EOS
  help_common
}
report_only=0
script_opt() {
  case "$1" in
    --report) report_only=1 ;;
    *) return 1 ;;
  esac
}
parse_args "$@"
[[ ${#args[@]} -eq 0 ]] || usage_error "unexpected argument: ${args[0]}"
need_cmd git awk
data_script

cd "${REPO_ROOT}"
EXC_FILE="tools/naming-exceptions.txt"
NAMING="NAMING.md"
[[ -f "${NAMING}" ]] || die "${NAMING} is missing: the gate reads the convention from it" 2

# --- the violations: rule, subject, why (one entry per rule and subject) ------------------------------------------------------------
viol_rules=() viol_subjects=() viol_whys=()
declare -A SEEN=()
viol() {
  [[ -z "${SEEN["$1|$2"]:-}" ]] || return 0
  SEEN["$1|$2"]=1
  viol_rules+=("$1") viol_subjects+=("$2") viol_whys+=("$3")
}

# awk that skips here-document bodies, shared by the code scans (POSIX awk: it also runs on mawk).
read -r -d '' AWKLIB <<'AWK' || true
function skiphd(   t, s) {
  if (hd != "") {
    t = $0; gsub(/^[ \t]+|[ \t]+$/, "", t)
    if (t == hd) hd = ""
    return 1
  }
  if (match($0, /(^|[^<])<<-?[ \t]*["']?[A-Za-z_][A-Za-z0-9_]*/)) {
    s = substr($0, RSTART, RLENGTH)
    sub(/^.?<<-?[ \t]*["']?/, "", s)
    hd = s
  }
  return 0
}
function blank(s,   out, q, c, e, body) {
  out = ""
  while (length(s) > 0) {
    c = substr(s, 1, 1)
    if (c == "\"" || c == "'") {
      e = index(substr(s, 2), c)
      if (e == 0) { out = out s; break }
      body = substr(s, 2, e - 1)
      if (index(body, "$") > 0) out = out c body c; else out = out c c
      s = substr(s, e + 2)
    } else { out = out c; s = substr(s, 2) }
  }
  return out
}
AWK

mapfile -d '' -t FILES < <(git ls-files -z)
SH_FILES=() TF_FILES=() YAML_FILES=() WF_FILES=() LIB_FILES=()
for f in "${FILES[@]}"; do
  [[ -f "${f}" ]] || continue
  case "${f}" in
    scripts/*.sh) SH_FILES+=("${f}") ;;&
    scripts/lib/*.sh) LIB_FILES+=("${f}") ;;
    *.tf) TF_FILES+=("${f}") ;;
    .github/workflows/*.yml | .github/workflows/*.yaml) WF_FILES+=("${f}") ;;
  esac
  case "${f}" in *.yaml | *.yml) YAML_FILES+=("${f}") ;; esac
done

# --- the area words and the glossary: both come from NAMING.md (the one source) ----------------------------------------------------------
# The line `Area words: a, b, c` of "This repository": the only first segments of make targets and script names.
AREA_LINE="$(grep -m1 '^Area words:' "${NAMING}" || true)"
[[ -n "${AREA_LINE}" ]] || die "${NAMING} has no 'Area words:' line: the gate reads the areas from it" 2
AREAS=" $(sed -e 's/^Area words:[[:space:]]*//' -e 's/\.[[:space:]]*$//' -e 's/[[:space:],]\+/ /g' <<<"${AREA_LINE}") "
# The "Not" column of the table of section 1. An entry in backticks is one of three kinds: lowercase word(s) (a whole - _ :: segment run of a
# function, file stem or make target), UPPER_SNAKE (a whole variable name), or anything else (`<...>` or a space: not machine-checked).
# Text in parentheses is not an entry. A word that is also a "Write" word in another row (verify, check, test) is not a "Not" word.
# Lines `all<TAB>word`, `target<TAB>word` (the cell says "as target names": a make target only) and `var<TAB>NAME`.
GLOSS="$(awk '
  /^## 1\./ { on = 1; next }
  /^## 2\./ { on = 0 }
  on && /^\|/ && !/^\|[- |]*$/ {
    n = split($0, c, "|")
    w = c[3]; gsub(/\([^)]*\)/, "", w)
    while (match(w, /`[^`]+`/)) { writes[substr(w, RSTART + 1, RLENGTH - 2)] = 1; w = substr(w, RSTART + RLENGTH) }
    nt = c[4]; kind = (nt ~ /target names/) ? "target" : "all"
    gsub(/\([^)]*\)/, "", nt)
    while (match(nt, /`[^`]+`/)) { m++; word[m] = substr(nt, RSTART + 1, RLENGTH - 2); kd[m] = kind; nt = substr(nt, RSTART + RLENGTH) }
  }
  END {
    for (i = 1; i <= m; i++) {
      if (word[i] in writes) continue
      if (word[i] ~ /^[A-Z][A-Z0-9_]*$/) print "var\t" word[i]
      else if (word[i] ~ /^[a-z][a-z0-9]*(-[a-z0-9]+)*$/) print kd[i] "\t" word[i]
    }
  }
' "${NAMING}")"
GLOSS_ALL=() GLOSS_TARGET=() GLOSS_VAR=()
while IFS=$'\t' read -r kind word; do
  [[ -n "${word}" ]] || continue
  case "${kind}" in
    target) GLOSS_TARGET+=("${word//-/ }") ;;
    var) GLOSS_VAR+=("${word}") ;;
    *) GLOSS_ALL+=("${word//-/ }") ;;
  esac
done <<<"${GLOSS}"
# gloss_hit NAME KIND: the "Not" word NAME holds as a whole segment run (split on - _ . / and ::), KIND all or target; prints the word.
gloss_hit() {
  local name="${1,,}" word list=("${GLOSS_ALL[@]}")
  [[ "$2" != target ]] || list+=("${GLOSS_TARGET[@]}")
  name="${name//::/ }"
  name=" ${name//[-_.\/]/ } "
  for word in "${list[@]}"; do
    if [[ "${name}" == *" ${word} "* ]]; then
      printf '%s\n' "${word// /-}"
      return 0
    fi
  done
  return 1
}
# glossary NAME SUBJECT KIND: report SUBJECT when NAME holds a "Not" word.
glossary() {
  local hit
  if hit="$(gloss_hit "$1" "$3")"; then viol N1 "$2" "'${hit}' is a \"Not\" word of NAMING.md section 1"; fi
}
# glossary_var NAME SUBJECT: report SUBJECT when NAME is an UPPER_SNAKE "Not" name (a whole variable name).
glossary_var() {
  local w
  for w in "${GLOSS_VAR[@]}"; do
    [[ "$1" != "${w}" ]] || viol N1 "$2" "'${w}' is a \"Not\" name of NAMING.md section 1"
  done
}

# --- N2.4, N2.6, N2.7, N2.8, N11.4, N1: file names ----------------------------------------------------------------------------------
KEBAB='^[a-z0-9]+(-[a-z0-9]+)*(\.(ovh|local|laptop|dev|qa|prod|preview))?$'
SNAKE='^[a-z0-9]+(_[a-z0-9]+)*$'
X4_WORDS=" ok bad allow allowance fits nofit off-use "
check_file_names() {
  local f base stem ext root_upper rest part acc
  for f in "${FILES[@]}"; do
    [[ -f "${f}" ]] || continue
    base="${f##*/}"
    # N10.1 fixes the six runbook category names (setup, deploy, operate, debug, teardown, troubleshooting): the glossary does not apply to them
    case "${f}" in
      docs/operations/setup.md | docs/operations/deploy.md | docs/operations/operate.md | docs/operations/debug.md | docs/operations/teardown.md | docs/operations/troubleshooting.md) ;;
      *) glossary "${base%.*}" "${f}" all ;;
    esac
    # N2.8 and N2.7: an environment part before the extension (a program puts the environment first; a data file is <name>.<env>.<ext>)
    if [[ "${base}" =~ -(ovh|laptop)\.(sh|py)$ ]]; then
      viol N2.8 "${f}" "a program for one environment puts it first: ${BASH_REMATCH[1]}-<name>.${BASH_REMATCH[2]}"
    elif [[ "${base}" =~ -(ovh|laptop)(\.[A-Za-z0-9]+){0,2}$ ]]; then
      viol N2.7 "${f}" "an environment variant is <name>.<env>.<ext>, not -${BASH_REMATCH[1]} before the extension"
    fi
    # N2.6: a sequenced doc has exactly four digits and a dash
    if [[ "${f}" == records/*.md || "${f}" == docs/adr/*.md ]] && [[ "${base}" =~ ^[0-9] && ! "${base}" =~ ^[0-9]{4}- ]]; then
      viol N2.6 "${f}" "a sequenced doc starts with exactly four digits and a dash (NNNN-<slug>.md)"
    fi
    # N11.4: fixture case names
    if [[ "${f}" == tests/fixtures/* ]]; then
      rest="${f#tests/fixtures/}"
      acc="tests/fixtures"
      while [[ -n "${rest}" ]]; do
        part="${rest%%/*}"
        acc+="/${part}"
        [[ "${rest}" == */* ]] && rest="${rest#*/}" || rest=""
        stem="${part%%.*}"
        [[ "${X4_WORDS}" != *" ${stem} "* ]] || viol N11.4 "${acc}" "a fixture case is pass-<case> or fail-<case>, not '${stem}'"
      done
    fi
    # N2.4: case by extension; the dotfiles, the workflows (N8.1) and the ecosystem's own forms are not checked here
    [[ "${base}" != .* && "${f}" != .github/workflows/* ]] || continue
    case "${base}" in
      README.md | AGENTS.md | CLAUDE.md | CHANGELOG.md | CONTRIBUTING.md | SECURITY.md | CODE_OF_CONDUCT.md | LICENSE | Makefile | Chart.yaml | Chart.lock) continue ;; # N2.5: the files GitHub, agents, make and Helm look for
    esac
    root_upper=0
    [[ "${f}" != */* && "${base}" =~ ^[A-Z][A-Z0-9_]*(\.md)?$ ]] && root_upper=1 # N2.5: an UPPERCASE file at the root
    [[ "${root_upper}" == 0 ]] || continue
    case "${base}" in
      *.tftest.hcl) stem="${base%.tftest.hcl}" ext=tftest.hcl ;;
      *.test.yaml) stem="${base%.test.yaml}" ext=test.yaml ;; # promtool (N11.1)
      *.*) stem="${base%.*}" ext="${base##*.}" ;;
      *) continue ;;
    esac
    case "${ext}" in
      sh | bats | md | yaml | yml | json | tf | tftest.hcl | test.yaml)
        [[ "${stem}" =~ ${KEBAB} ]] || viol N2.4 "${f}" "a .${ext} file name is lowercase kebab-case (NAMING.md N2.4)"
        ;;
      py)
        [[ "${stem}" =~ ${SNAKE} ]] || viol N2.4 "${f}" "a .py file name is snake_case (NAMING.md N2.4)"
        ;;
    esac
  done
}

# --- N4.1, N4.3: make targets and script names ------------------------------------------------------------------------------------
# A target is <area>-<verb>[-<variant>] with its area from the area words; the whole-system verbs stand alone. Which word a verb is is the
# glossary's business (N1), not N4.1's. A script's file stem (scripts/*.sh, scripts/check/*.sh) follows the same first-segment rule.
BARE=" help tools up down start stop check status plan apply render fmt lint test "
check_make() {
  [[ -f Makefile ]] || return 0
  local t
  while IFS= read -r t; do
    [[ -n "${t}" && "${t}" != .* ]] || continue
    glossary "${t}" "Makefile:${t}" target
    if [[ ! "${t}" =~ ^[a-z][a-z0-9]*(-[a-z0-9]+)*$ ]]; then
      viol N4.1 "Makefile:${t}" "a make target is lowercase kebab-case"
    elif [[ "${t}" == test-* ]]; then
      viol N4.3 "Makefile:${t}" "one suite's test target is <suite>-test, not test-<suite>"
    elif [[ "${t}" != *-* ]]; then
      [[ "${BARE}" == *" ${t} "* ]] || viol N4.1 "Makefile:${t}" "a bare target is a whole-system verb (up, down, start, stop, check, status, plan, apply, render, fmt, lint, test, help, tools); use <area>-<verb>"
    else
      [[ "${AREAS}" == *" ${t%%-*} "* ]] || viol N4.1 "Makefile:${t}" "'${t%%-*}' is not an area word of NAMING.md"
    fi
  done < <(awk '
    /^\.PHONY[ \t]*:/ { s = $0; sub(/^[^:]*:/, "", s); n = split(s, a, /[ \t]+/); for (i = 1; i <= n; i++) if (a[i] != "") print a[i]; next }
    /^[A-Za-z0-9_.%-]+([ \t]+[A-Za-z0-9_.%-]+)*[ \t]*:([^=]|$)/ { s = $0; sub(/:.*/, "", s); n = split(s, a, /[ \t]+/); for (i = 1; i <= n; i++) if (a[i] != "") print a[i] }
  ' Makefile | sort -u)
}
check_script_names() {
  local f stem
  for f in "${SH_FILES[@]}"; do
    [[ "${f}" != scripts/lib/* ]] || continue
    stem="${f##*/}"
    stem="${stem%.sh}"
    if [[ "${stem}" != *-* && "${BARE}" == *" ${stem} "* ]]; then continue; fi
    [[ "${AREAS}" == *" ${stem%%-*} "* ]] || viol N4.1 "${f}" "'${stem%%-*}' is not an area word of NAMING.md (nor a whole-system verb)"
  done
}

# --- N8.2: workflows --------------------------------------------------------------------------------------------------------------
check_workflows() {
  local f base job name
  for f in "${WF_FILES[@]}"; do
    base="${f##*/}"
    [[ "${base%.*}" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] || viol N8.2 "${f}" "a workflow file name is lowercase kebab-case"
    glossary "${base%.*}" "${f}" all
    while IFS=$'\t' read -r job name; do
      [[ "${job}" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] || viol N8.2 "${f}:${job}" "a job id is lowercase kebab-case"
      if [[ "${job}" == ci-ok && "${name}" != "CI OK" ]]; then viol N8.2 "${f}:${job}" "the aggregate job ci-ok is named \"CI OK\""; fi
    done < <(awk '
      /^jobs:/ { on = 1; next }
      on && /^[^ \t#]/ { on = 0 }
      on && /^  [A-Za-z0-9_-]+:/ { if (j != "") print j "\t" nm; j = $1; sub(/:$/, "", j); nm = "" }
      on && j != "" && /^    name:/ { nm = $0; sub(/^    name:[ \t]*/, "", nm); gsub(/^["'"'"']|["'"'"']$/, "", nm) }
      END { if (j != "") print j "\t" nm }
    ' "${f}")
    if [[ "${base}" == ci.yml ]] && ! grep -q '^  ci-ok:' "${f}"; then viol N8.2 "${f}:ci-ok" "the workflow has no aggregate job ci-ok"; fi
  done
}

# --- N3.3, N3.4, N3.6, N3.8: environment variables we assign --------------------------------------------------------------------------------------
# N3.3's reserved prefixes: read from the rule's cell in NAMING.md (one source), plus TALOS, which the ruling adds.
RESERVED=" $(awk -F'|' '/^\| N3\.3 /{ s = $3; while (match(s, /`[A-Z_]+`/)) { printf "%s ", substr(s, RSTART + 1, RLENGTH - 2); s = substr(s, RSTART + RLENGTH) } }' "${NAMING}")TALOS "
# The names a tool or platform documents (N3.2): each may be assigned. One line of source each.
# shellcheck disable=SC2034 # read through compgen-style globbing in tool_name
read -r -d '' TOOL_NAMES <<'EOS' || true
KUBECONFIG TALOSCONFIG
UV_PYTHON_BIN_DIR
TF_VAR_* TF_DATA_DIR TF_IN_AUTOMATION TF_INPUT TF_CLI_ARGS* TF_LOG* TF_PLUGIN_CACHE_DIR TF_CLI_CONFIG_FILE TF_ENCRYPTION
OS_*
GH_TOKEN GH_REPO GITHUB_TOKEN GITHUB_OUTPUT GITHUB_ENV GITHUB_PATH GITHUB_STEP_SUMMARY
BATS_TEST_TIMEOUT BATS_LIB_PATH
XDG_RUNTIME_DIR XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_DATA_HOME
LC_ALL LC_CTYPE LC_MESSAGES
AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_DEFAULT_REGION AWS_REGION AWS_ENDPOINT_URL AWS_EC2_METADATA_DISABLED
PATH HOME USER SHELL TERM TZ LANG TMPDIR PWD EDITOR IFS CI NO_COLOR DRY_RUN
EOS
# tool_name NAME: 0 when NAME is one the tools or the system define (sources: OpenTofu, OpenStack, Talos, kubectl, GitHub Actions, bats, the XDG
# base directory specification, the AWS CLI, uv, POSIX), or the two shared bare names of NAMING.md N3.4 (DRY_RUN, NO_COLOR).
tool_name() {
  local g
  # shellcheck disable=SC2086 # the list is words and globs on purpose
  for g in ${TOOL_NAMES}; do
    # shellcheck disable=SC2053 # the glob on the right is the point
    [[ "$1" != ${g} ]] || return 0
  done
  return 1
}
check_env() {
  local f name kind rule p
  local -a envfiles=("${SH_FILES[@]}" "${WF_FILES[@]}")
  [[ ! -f Makefile ]] || envfiles+=(Makefile)
  for f in "${envfiles[@]}"; do
    while IFS=$'\t' read -r name kind; do
      [[ -n "${name}" ]] || continue
      tool_name "${name}" && continue
      rule=""
      for p in ${RESERVED}; do
        if [[ "${name}" == "${p}"* ]]; then rule=N3.3; fi
      done
      if [[ "${rule}" == N3.3 ]]; then
        viol N3.3 "${f}:${name}" "${name} sits under a prefix a tool reserves and is not one of that tool's documented names"
        continue
      fi
      # N3.4's scope: a name of ours. A one-command prefix on a tool (plumbing for that call) and a workflow env name no script reads are out of it
      [[ "${kind}" != inline-tool ]] || continue
      if [[ "${kind}" == env ]] && ! git grep -q -E -e "\\\$\{?${name}([^A-Za-z0-9_]|\$)" -- scripts; then continue; fi
      env_name_rules "${f}" "${name}" "${kind}"
    done < <(env_names "${f}" | sort -u)
  done
}
# env_name_rules FILE NAME KIND: the rules for one environment name of ours (N1 "Not" names, N3.8, N3.6, N3.4). KIND num: a read whose default is a whole number.
env_name_rules() {
  local f="$1" name="$2" kind="$3"
  glossary_var "${name}" "${f}:${name}"
  [[ "${name}" != *_TIMEOUT ]] || viol N3.8 "${f}:${name}" "a duration names its unit: ${name}_SECONDS"
  if [[ "${kind}" == num && ! "${name}" =~ _(SECONDS|DAYS|GIB|MIB|PERCENT|TRIES|COUNT|ENABLED)$ ]]; then
    viol N3.8 "${f}:${name}" "a number names its unit: ${name} ends in _SECONDS, _DAYS, _GIB, _MIB, _PERCENT, _TRIES or _COUNT"
  fi
  if [[ "${name#ORRERY_}" =~ ^(ENABLE|DISABLE)_ || "${name}" =~ _(ENABLE|ON)$ ]]; then
    viol N3.6 "${f}:${name}" "a boolean name is positive: <FEATURE>_ENABLED, not ENABLE_, DISABLE_, _ENABLE or _ON"
  fi
  if [[ "${name}" != ORRERY_* && "${name}" != STUB_* ]]; then
    viol N3.4 "${f}:${name}" "an environment variable of ours starts ORRERY_ (or is DRY_RUN, NO_COLOR or STUB_*)"
  fi
}
# check_reads: N3.4 and N3.8 on the names a script READS from the environment: ${NAME:-x}, ${NAME-x}, ${NAME:?x}, ${NAME:+x}, ${NAME:=x} and
# [[ -n|-z "${NAME}" ]], of an UPPER name that neither the file nor common.sh assigns (a name that is only defaulted from itself is a read).
# The names a tool or platform defines (N3.2) are skipped.
check_reads() {
  local f name kind
  declare -A common=() mine=()
  while IFS= read -r name; do common["${name}"]=1; done < <(env_assigned scripts/lib/common.sh)
  for f in "${SH_FILES[@]}"; do
    mine=()
    while IFS= read -r name; do mine["${name}"]=1; done < <(env_assigned "${f}")
    while IFS=$'\t' read -r name kind; do
      [[ -n "${name}" && -z "${mine["${name}"]:-}" && -z "${common["${name}"]:-}" ]] || continue
      tool_name "${name}" && continue
      case "${name}" in GITHUB_* | TF_* | BATS_* | XDG_* | LC_* | OS_*) continue ;; esac
      env_name_rules "${f}" "${name}" "${kind}"
    done < <(env_reads "${f}" | sort -u)
  done
}
# env_reads FILE: `NAME<TAB>read` for each UPPER_SNAKE name the file reads with a default or test form, `NAME<TAB>num` when the default is a whole number.
env_reads() {
  awk "${AWKLIB}"'
    skiphd() { next }
    /^[ \t]*#/ { next }
    {
      t = $0
      while (match(t, /\$\{[A-Z][A-Z0-9_]*(:-|-|:\?|:\+|:=)/)) {
        u = substr(t, RSTART + 2, RLENGTH - 2); t = substr(t, RSTART + RLENGTH)
        nm = u; sub(/(:-|-|:\?|:\+|:=)$/, "", nm)
        k = (u ~ /[-=]$/ && t ~ /^[0-9]+\}/) ? "num" : "read"
        print nm "\t" k
      }
      t = $0
      while (match(t, /\[\[[ \t]+-[nz][ \t]+"\$\{[A-Z][A-Z0-9_]*\}"/)) {
        u = substr(t, RSTART, RLENGTH); t = substr(t, RSTART + RLENGTH)
        sub(/^[^$]*\$\{/, "", u); sub(/\}".*$/, "", u)
        print u "\tread"
      }
    }
  ' "$1"
}
# env_assigned FILE: the UPPER_SNAKE names the file assigns (NAME=, NAME+=, local, declare, readonly, for, read), not counting NAME="${NAME:-x}" (a read).
env_assigned() {
  awk "${AWKLIB}"'
    skiphd() { next }
    /^[ \t]*#/ { next }
    {
      s = blank($0); t = s
      while (match(t, /(^|[^A-Za-z0-9_$\/.-])[A-Z][A-Z0-9_]*\+?=/)) {
        nm = substr(t, RSTART, RLENGTH); sub(/^[^A-Z]*/, "", nm); sub(/\+?=$/, "", nm)
        t = substr(t, RSTART + RLENGTH)
        if (index(t, "${" nm ":") == 0 && index(t, "${" nm "-") == 0 && index(t, "${" nm "}") == 0) print nm
      }
      if (s ~ /(^|[ \t;&|(])(local|declare|typeset|readonly|read)[ \t]/) {
        n = split(s, w, /[ \t;]+/)
        for (i = 1; i <= n; i++) { nm = w[i]; sub(/=.*/, "", nm); if (nm ~ /^[A-Z][A-Z0-9_]*$/) print nm }
      }
      if (match(s, /(^|[ \t;&|(])for[ \t]+[A-Z][A-Z0-9_]*[ \t]+in/)) { nm = substr(s, RSTART, RLENGTH); sub(/^[^A-Z]*/, "", nm); sub(/[ \t].*$/, "", nm); print nm }
    }
  ' "$1" | sort -u
}
# env_names FILE: the UPPER_SNAKE names the file exports, sets in front of a command, defaults with : "${NAME:=...}", or (a workflow) sets under env:.
env_names() {
  awk "${AWKLIB}"'
    function addexp(s,   nm) {
      # export NAME NAME=value ...
      while (1) {
        sub(/^[ \t]+/, "", s)
        if (!match(s, /^[A-Za-z_][A-Za-z0-9_]*/)) break
        nm = substr(s, RSTART, RLENGTH); s = substr(s, RLENGTH + 1)
        if (nm ~ /^[A-Z][A-Z0-9_]*$/) print nm "\texport"
        if (substr(s, 1, 1) == "=") { s = skipval(substr(s, 2)) }
        else if (s != "" && substr(s, 1, 1) !~ /[ \t]/) break
      }
    }
    function skipval(s) {
      if (match(s, /^"[^"]*"/) || match(s, /^'"'"'[^'"'"']*'"'"'/) || match(s, /^\$\([^)]*\)/) || match(s, /^[^ \t;&|()]*/)) return substr(s, RLENGTH + 1)
      return s
    }
    function chain(s,   names, n, i, nm, k) {
      n = 0
      while (match(s, /^[ \t]*[A-Z_][A-Z0-9_]*=/)) {
        nm = substr(s, RSTART, RLENGTH); gsub(/[ \t=]/, "", nm); names[++n] = nm
        s = skipval(substr(s, RLENGTH + 1))
      }
      if (n > 0 && s ~ /^[ \t]+[^ \t;&|)#]/) {
        # a command of ours (a script in scripts/ or ${here}/) makes the prefix an interface between scripts; a tool makes it plumbing for that call
        k = (s ~ /^[ \t]+"?\$\{(here|ROOT|REPO_ROOT|ORRERY_ROOT)\}\// || s ~ /^[ \t]+"?([^ \t]*\/)?scripts\//) ? "inline-ours" : "inline-tool"
        for (i = 1; i <= n; i++) print names[i] "\t" k
      }
    }
    skiphd() { next }
    /^[ \t]*#/ { next }
    FILENAME ~ /\.ya?ml$/ {
      ind = match($0, /[^ ]/) - 1
      if (envind >= 0 && $0 !~ /^[ \t]*$/ && ind <= envind) envind = -1
      if (envind >= 0 && match($0, /^[ \t]+[A-Z][A-Z0-9_]*:/)) { nm = substr($0, RSTART, RLENGTH); gsub(/[ \t:]/, "", nm); print nm "\tenv" }
      if ($0 ~ /^[ \t]*env:[ \t]*$/) envind = ind
    }
    BEGIN { envind = -1 }
    {
      s = $0
      if (FILENAME == "Makefile") s = blank(s) # text in quotes (the help lines) is not a statement
      if (FILENAME == "Makefile") { sub(/^\t[@+-]*/, "", s) }
      # Makefile: NAME ?= value
      if (FILENAME == "Makefile" && match(s, /^[A-Z][A-Z0-9_]*[ \t]*\?=/)) { nm = substr(s, RSTART, RLENGTH); gsub(/[ \t?=]/, "", nm); print nm "\texport" }
      # export NAME=...
      t = s
      while (match(t, /(^|[ \t;&|(]|\$\()export[ \t]+/)) { t = substr(t, RSTART + RLENGTH); addexp(t) }
      # NAME=value cmd, at the start of a statement
      t = s
      sub(/^[ \t]*(- )?(run:[ \t]*)?/, "", t)
      chain(t)
      t = s
      while (match(t, /(&&|\|\||[;|(]|\$\(|then|do)[ \t]*[A-Z_][A-Z0-9_]*=/)) { u = substr(t, RSTART, RLENGTH); sub(/^(&&|\|\||[;|(]|\$\(|then|do)/, "", u); t = substr(t, RSTART + RLENGTH - length(u)); chain(t); t = substr(t, 2) }
      # : "${NAME:=default}"
      t = s
      if (match(t, /^[ \t]*:[ \t]+"?\$\{[A-Z_][A-Z0-9_]*:=/)) { u = substr(t, RSTART, RLENGTH); sub(/^[^{]*\{/, "", u); sub(/:=$/, "", u); print u "\tdefault" }
    }
  ' "$1"
}

# --- N5.2, N5.3, N5.4, N5.5, N5.6: shell functions and variables ---------------------------------------------------------------------------------
OLD_GLOBALS=" KC KCFG TC PLAIN KEY BACKUP_S3 ORRERY_ROOT " # NAMING.md's old names still to move
# shell_assigns FILE: `NAME<TAB>bare` for each UPPER_SNAKE assignment at the start of a statement (NAME= or NAME+=, no command after it: not a
# one-command prefix) and `NAME<TAB>readonly` for readonly NAME=. local, export and declare statements are not read.
shell_assigns() {
  awk "${AWKLIB}"'
    function skipval(s) {
      if (match(s, /^"[^"]*"/) || match(s, /^'"'"'[^'"'"']*'"'"'/) || match(s, /^\$\([^)]*\)/) || match(s, /^[^ \t;&|()]*/)) return substr(s, RLENGTH + 1)
      return s
    }
    skiphd() { next }
    /^[ \t]*#/ { next }
    {
      s = $0
      if (match(s, /^[ \t]*readonly[ \t]+[A-Z][A-Z0-9_]*=/)) { nm = substr(s, RSTART, RLENGTH); sub(/^[ \t]*readonly[ \t]+/, "", nm); sub(/=$/, "", nm); print nm "\treadonly"; next }
      if (match(s, /^[ \t]*[A-Z][A-Z0-9_]*\+?=/)) {
        nm = substr(s, RSTART, RLENGTH); t = substr(s, RSTART + RLENGTH)
        sub(/^[ \t]+/, "", nm); sub(/\+?=$/, "", nm)
        t = skipval(t)
        if (t ~ /^[ \t]+[^ \t;&|)#]/) next
        print nm "\tbare"
      }
    }
  ' "$1"
}
check_shell() {
  local f fn lib g name kind n
  declare -A count=() seen_var=()
  for f in "${SH_FILES[@]}"; do
    lib=""
    if [[ "${f}" == scripts/lib/*.sh && "${f}" != scripts/lib/common.sh ]]; then
      lib="${f##*/}"
      lib="${lib%.sh}"
      lib="${lib//-/_}"
    fi
    while IFS= read -r fn; do
      [[ -n "${fn}" ]] || continue
      glossary "${fn}" "${f}:${fn}" all
      if [[ "${f}" != scripts/lib/*.sh || "${f}" == scripts/lib/common.sh ]] && ! [[ "${fn}" =~ ^_?[a-z][a-z0-9_]*$ ]]; then
        viol N5.2 "${f}:${fn}" "a function is snake_case (^_?[a-z][a-z0-9_]*\$), not ${fn}"
      fi
      case "${fn}" in
        do_*) viol N5.4 "${f}:${fn}" "a subcommand handler is cmd_<verb>, not do_<verb>" ;;
        require_*) viol N5.4 "${f}:${fn}" "a guard that exits is need_<thing>, not require_<thing>" ;;
      esac
      if [[ -n "${lib}" && "${fn}" != "${lib}::"* && "${fn}" != "_${lib}::"* ]]; then
        viol N5.3 "${f}:${fn}" "a function of scripts/lib/${f##*/} is ${lib}::<name> (public) or _${lib}::<name> (private)"
      fi
    done < <(awk "${AWKLIB}"'
      skiphd() { next }
      /^[ \t]*#/ { next }
      match($0, /^[ \t]*(function[ \t]+)?[A-Za-z_][A-Za-z0-9_:]*[ \t]*\(\)/) { s = substr($0, RSTART, RLENGTH); sub(/^[ \t]*(function[ \t]+)?/, "", s); sub(/[ \t]*\(\)$/, "", s); print s }
    ' "${f}")
    # N5.6: every long option in a case pattern (`--name)`, `-h | --name=*)`) is kebab-case.
    while IFS= read -r name; do
      [[ -n "${name}" ]] || continue
      [[ "${name}" =~ ^--[a-z0-9]+(-[a-z0-9]+)*$ ]] || viol N5.6 "${f}:${name}" "a long option is kebab-case (--[a-z0-9]+(-[a-z0-9]+)*), not ${name}"
    done < <(awk "${AWKLIB}"'skiphd() { next } /^[ \t]*#/ { next }
      /^[ \t]*-[^ \t)]*([ \t]*\|[ \t]*-[^ \t)|]*)*[ \t]*\)/ {
        s = $0; sub(/^[ \t]+/, "", s); sub(/[ \t]*\).*$/, "", s); gsub(/[ \t]/, "", s)
        n = split(s, a, "|")
        for (i = 1; i <= n; i++) { o = a[i]; sub(/=.*$/, "", o); if (o ~ /^--/ && o != "--") print o }
      }' "${f}")
    for g in ${OLD_GLOBALS}; do
      if awk "${AWKLIB}"'skiphd() { next } /^[ \t]*#/ { next } { print blank($0) }' "${f}" | grep -qE "(^|[^A-Za-z0-9_])${g}\+?="; then viol N5.5 "${f}:${g}" "${g} is on NAMING.md's old-names list: a constant is spelled-out UPPER_SNAKE, a global that changes is lower_snake"; fi
    done
    count=() seen_var=()
    while IFS=$'\t' read -r name kind; do
      [[ -n "${name}" ]] || continue
      [[ "${kind}" != bare ]] || count["${name}"]=$((${count["${name}"]:-0} + 1))
      if [[ "${#name}" -le 2 ]]; then viol N5.5 "${f}:${name}" "no global of one or two letters: spell ${name} out"; fi
      [[ -z "${seen_var["${name}"]:-}" ]] || continue
      seen_var["${name}"]=1
      case "${OLD_GLOBALS}" in *" ${name} "*) ;; *) glossary_var "${name}" "${f}:${name}" ;; esac
    done < <(shell_assigns "${f}")
    for name in "${!count[@]}"; do
      n="${count["${name}"]}"
      [[ "${n}" -lt 2 ]] || viol N5.5 "${f}:${name}" "a global that changes is lower_snake (${name} is assigned ${n} times)"
    done
  done
}

# --- N6.1, N6.3, N3.8, N6.6: OpenTofu -------------------------------------------------------------------------------------------------
check_tofu() {
  local f kind name base
  for f in "${TF_FILES[@]}"; do
    base="${f##*/}"
    [[ "${base}" != versions.tf ]] || viol N6.6 "${f}" "the terraform block lives in terraform.tf"
    while IFS=$'\t' read -r kind name; do
      [[ -n "${name}" ]] || continue
      [[ "${name}" =~ ^[a-z][a-z0-9]*(_[a-z0-9]+)*$ ]] || viol N6.1 "${f}:${kind}.${name}" "an OpenTofu identifier is snake_case (NAMING.md N6.1)"
      if [[ "${kind}" == variable ]]; then
        [[ "${name}" != *_timeout ]] || viol N3.8 "${f}:variable.${name}" "a duration names its unit: ${name}_seconds"
        [[ "${name}" != enable_* ]] || viol N6.3 "${f}:variable.${name}" "a boolean variable is <feature>_enabled, not enable_<feature>"
        [[ "${base}" == variables.tf ]] || viol N6.6 "${f}:variable.${name}" "a variable block lives in variables.tf"
      fi
      if [[ "${kind}" == output && "${base}" != outputs.tf ]]; then viol N6.6 "${f}:output.${name}" "an output block lives in outputs.tf"; fi
    done < <(
      awk '
        /^[ \t]*#|^[ \t]*\/\// { next }
        match($0, /^[ \t]*(resource|data)[ \t]+"[^"]+"[ \t]+"[^"]+"/) { s = substr($0, RSTART, RLENGTH); n = split(s, p, "\""); k = (s ~ /^[ \t]*data/) ? "data" : "resource"; print k "." p[2] "\t" p[4]; next }
        match($0, /^[ \t]*(variable|output|module)[ \t]+"[^"]+"/) { s = substr($0, RSTART, RLENGTH); split(s, p, "\""); k = s; sub(/^[ \t]*/, "", k); sub(/[ \t].*/, "", k); print k "\t" p[2]; next }
        /^[ \t]*locals[ \t]*\{/ { loc = 1; depth = 0 }
        loc {
          line = $0
          if (depth == 1 && match(line, /^[ \t]*[A-Za-z0-9_-]+[ \t]*=/)) { s = substr(line, RSTART, RLENGTH); sub(/^[ \t]*/, "", s); sub(/[ \t]*=$/, "", s); print "locals\t" s }
          o = gsub(/\{/, "{", line); c = gsub(/\}/, "}", line); depth += o - c
          if (depth <= 0) loc = 0
        }
      ' "${f}"
    )
  done
}

# --- N7.3: our own label and annotation prefix ---------------------------------------------------------------------------------------
check_labels() {
  local f key
  for f in "${YAML_FILES[@]}"; do
    while IFS= read -r key; do
      [[ -n "${key}" ]] || continue
      viol N7.3 "${f}:${key}" "our own label prefix is lodestar-platform.github.io/ (NAMING.md N7.3)"
    done < <(awk '
      /^[ \t]*#/ { next }
      match($0, /^[ \t-]*"?[a-z0-9][-a-z0-9.]*\/[A-Za-z0-9_.-]+"?[ \t]*:/) {
        s = substr($0, RSTART, RLENGTH); sub(/^[ \t-]*"?/, "", s); sub(/"?[ \t]*:$/, "", s)
        p = s; sub(/\/.*/, "", p)
        if (p ~ /orrery|lodestar|kynosura|reconcile/ && p != "lodestar-platform.github.io") print s
      }
    ' "${f}")
  done
}

# --- N17: the shared part of NAMING.md must match the checksum in its line 1 ------------------------------------------------------------
check_copy() {
  local line1 want got
  line1="$(head -n 1 "${NAMING}")"
  got="$(awk '$0 == "<!-- naming:shared:end -->" { on = 0 } on { print } $0 == "<!-- naming:shared:start -->" { on = 1 }' "${NAMING}" | sha256sum | cut -d' ' -f1)"
  if [[ "${line1}" =~ ^'<!-- lodestar-naming '[0-9]+\.[0-9]+\.[0-9]+' sha256='([0-9a-f]{64})' -->'$ ]]; then
    want="${BASH_REMATCH[1]}"
    [[ "${want}" == "${got}" ]] || viol N17 "${NAMING}" "NAMING.md's shared part was edited by hand; run make naming-sync"
  else
    viol N17 "${NAMING}" "NAMING.md's line 1 is not '<!-- lodestar-naming X.Y.Z sha256=<hex> -->' (the shared part's checksum); run make naming-sync"
  fi
}

# --- the exceptions ---------------------------------------------------------------------------------------------------------------
exc_rules=() exc_globs=() exc_lines=() exc_used=()
bad_exc=0
load_exceptions() {
  [[ -f "${EXC_FILE}" ]] || return 0
  local n=0 line rule glob
  local re='^([A-Za-z0-9.-]+)[[:space:]]+([^[:space:]#]+)[[:space:]]+#[[:space:]]*([^[:space:]].*)$'
  while IFS= read -r line || [[ -n "${line}" ]]; do
    n=$((n + 1))
    [[ "${line}" =~ ^[[:space:]]*(#.*)?$ ]] && continue
    if [[ "${line}" =~ ${re} ]]; then
      rule="${BASH_REMATCH[1]}" glob="${BASH_REMATCH[2]}"
      exc_rules+=("${rule}") exc_globs+=("${glob}") exc_lines+=("${n}") exc_used+=(0)
    else
      fail "${EXC_FILE}:${n}: malformed (want: <RULE> <subject-glob>  # <reason>)"
      bad_exc=$((bad_exc + 1))
    fi
  done <"${EXC_FILE}"
}

# --- run --------------------------------------------------------------------------------------------------------------------------
check_file_names
check_make
check_workflows
check_script_names
check_env
check_reads
check_shell
check_tofu
check_labels
check_copy
load_exceptions

nviol=0 nexc=0
for i in "${!viol_rules[@]}"; do
  excepted=0
  for j in "${!exc_rules[@]}"; do
    # shellcheck disable=SC2053 # the exception's subject is a glob on purpose
    if [[ "${exc_rules[j]}" == "${viol_rules[i]}" && "${viol_subjects[i]}" == ${exc_globs[j]} ]]; then
      exc_used[j]=1
      excepted=1
    fi
  done
  if [[ "${excepted}" == 1 ]]; then
    nexc=$((nexc + 1))
  else
    nviol=$((nviol + 1))
    printf 'names: %s %s: %s\n' "${viol_rules[i]}" "${viol_subjects[i]}" "${viol_whys[i]}"
  fi
done
for j in "${!exc_rules[@]}"; do
  if [[ "${exc_used[j]}" == 0 ]]; then
    fail "${EXC_FILE}:${exc_lines[j]}: stale exception, ${exc_rules[j]} ${exc_globs[j]} matches no violation"
    bad_exc=$((bad_exc + 1))
  fi
done
mode="blocking"
[[ "${report_only}" == 0 ]] || mode="report only"
printf 'names: %s violations, %s excepted (%s)\n' "${nviol}" "${nexc}" "${mode}"
if [[ "${bad_exc}" -gt 0 ]]; then exit 1; fi
if [[ "${report_only}" == 0 && "${nviol}" -gt 0 ]]; then exit 1; fi
exit 0
