#!/usr/bin/env bash
# The names gate: reports names that break NAMING.md (docs/operations/scripts.md, "The names gate").
set -Eeuo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

usage() {
  cat <<'EOS'
names.sh: reports the names that break NAMING.md, from the tracked files (git ls-files). A check script (CI runs it through `make scripts`).

Usage: scripts/check/names.sh [--report] [-q]
       scripts/check/names.sh -h

  --report   list the violations and exit 0 (make scripts uses it); without it, any violation exits 1

One line per violation on stdout, `names: <RULE> <subject>: <why>`, then a count line. The subject is a path or `path:name`, never a line number.
Rules: R4 (file-name case), R7 (environment variants), M1 (make targets), G2 (workflows), E3 and E4 (environment variables we assign),
S-N2, S-N3 and S-N4 (shell functions and globals), GLOSSARY (the "Not" words of NAMING.md section 1), T1 (OpenTofu), K3 (label prefix), X4 (fixtures).
tools/naming-exceptions.txt holds one `<RULE> <subject-glob>  # <reason>` per line; blank lines and lines starting with # are allowed.
A malformed line, or one that matches no violation (stale), exits 1 in both modes.

Examples:
  scripts/check/names.sh --report
  scripts/check/names.sh
EOS
  help_common
}
REPORT=0
script_opt() {
  case "$1" in
    --report) REPORT=1 ;;
    *) return 1 ;;
  esac
}
parse_args "$@"
[[ ${#ARGS[@]} -eq 0 ]] || usage_error "unexpected argument: ${ARGS[0]}"
need_cmd git awk
data_script

cd "${ORRERY_ROOT}"
EXC_FILE="tools/naming-exceptions.txt"
NAMING="NAMING.md"
[[ -f "${NAMING}" ]] || die "${NAMING} is missing: the gate reads the convention from it" 2

# --- the violations: rule, subject, why (one entry per rule and subject) ------------------------------------------------------------
VR=() VS=() VW=()
declare -A SEEN=()
viol() {
  [[ -z "${SEEN["$1|$2"]:-}" ]] || return 0
  SEEN["$1|$2"]=1
  VR+=("$1") VS+=("$2") VW+=("$3")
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

# --- the glossary: the "Not" words come from the table of NAMING.md section 1 (the one source) ---------------------------------------
# Lines `all<TAB>word` (any name) and `target<TAB>word` (a make target only: the cell says "as target names"). A word that is also a "Write"
# word in another row (verify, check, test) is not a "Not" word; capitals (env variables, KC) belong to E4 and S-N4.
GLOSS="$(awk '
  /^## 1\./ { on = 1; next }
  /^## 2\./ { on = 0 }
  on && /^\|/ && !/^\|[- |]*$/ {
    n = split($0, c, "|")
    w = c[3]; gsub(/\([^)]*\)/, "", w)
    while (match(w, /`[a-z]+`/)) { writes[substr(w, RSTART + 1, RLENGTH - 2)] = 1; w = substr(w, RSTART + RLENGTH) }
    nt = c[4]; kind = (nt ~ /target names/) ? "target" : "all"
    gsub(/\([^)]*\)/, "", nt)
    while (match(nt, /`[a-z]+`/)) { m++; word[m] = substr(nt, RSTART + 1, RLENGTH - 2); kd[m] = kind; nt = substr(nt, RSTART + RLENGTH) }
  }
  END { for (i = 1; i <= m; i++) if (!(word[i] in writes)) print kd[i] "\t" word[i] }
' "${NAMING}")"
GLOSS_ALL=() GLOSS_TARGET=()
while IFS=$'\t' read -r kind word; do
  [[ -n "${word}" ]] || continue
  if [[ "${kind}" == target ]]; then GLOSS_TARGET+=("${word}"); else GLOSS_ALL+=("${word}"); fi
done <<<"${GLOSS}"
# gloss_hit NAME KIND: the "Not" word NAME holds as a whole word (split on - _ . and case), KIND all or target; prints the word.
gloss_hit() {
  local lower="${1,,}" w word list=("${GLOSS_ALL[@]}")
  [[ "$2" != target ]] || list+=("${GLOSS_TARGET[@]}")
  local -a parts
  IFS='-_./ ' read -r -a parts <<<"${lower}"
  for word in "${list[@]}"; do
    for w in "${parts[@]}"; do
      if [[ "${w}" == "${word}" ]]; then
        printf '%s\n' "${word}"
        return 0
      fi
    done
  done
  return 1
}
# glossary NAME SUBJECT KIND: report SUBJECT when NAME holds a "Not" word.
glossary() {
  local hit
  if hit="$(gloss_hit "$1" "$3")"; then viol GLOSSARY "$2" "'${hit}' is a \"Not\" word of NAMING.md section 1"; fi
}

# --- R4, R7, X4, GLOSSARY: file names ---------------------------------------------------------------------------------------------
KEBAB='^[a-z0-9]+(-[a-z0-9]+)*(\.(ovh|laptop|dev|qa|prod|preview))?$'
SNAKE='^[a-z0-9]+(_[a-z0-9]+)*$'
X4_WORDS=" ok bad allow allowance fits nofit off-use "
check_file_names() {
  local f base stem ext root_upper rest part acc
  for f in "${FILES[@]}"; do
    [[ -f "${f}" ]] || continue
    base="${f##*/}"
    glossary "${base%.*}" "${f}" all
    # R7: an environment part before the extension
    if [[ "${base}" =~ -(ovh|laptop)(\.[A-Za-z0-9]+){0,2}$ ]]; then
      viol R7 "${f}" "an environment variant is <name>.<env>.<ext>, not -${BASH_REMATCH[1]} before the extension"
    fi
    # X4: fixture case names
    if [[ "${f}" == tests/fixtures/* ]]; then
      rest="${f#tests/fixtures/}"
      acc="tests/fixtures"
      while [[ -n "${rest}" ]]; do
        part="${rest%%/*}"
        acc+="/${part}"
        [[ "${rest}" == */* ]] && rest="${rest#*/}" || rest=""
        stem="${part%%.*}"
        [[ "${X4_WORDS}" != *" ${stem} "* ]] || viol X4 "${acc}" "a fixture case is pass-<case> or fail-<case>, not '${stem}'"
      done
    fi
    # R4: case by extension; the dotfiles, the workflows (G2) and the ecosystem's own forms are not checked here
    [[ "${base}" != .* && "${f}" != .github/workflows/* ]] || continue
    case "${base}" in
      README.md | AGENTS.md | CLAUDE.md | CHANGELOG.md | CONTRIBUTING.md | SECURITY.md | CODE_OF_CONDUCT.md | LICENSE | Makefile | Chart.yaml | Chart.lock) continue ;; # R5: the files GitHub, agents, make and Helm look for
    esac
    root_upper=0
    [[ "${f}" != */* && "${base}" =~ ^[A-Z][A-Z0-9_]*(\.md)?$ ]] && root_upper=1 # R5: an UPPERCASE file at the root
    [[ "${root_upper}" == 0 ]] || continue
    case "${base}" in
      *.tftest.hcl) stem="${base%.tftest.hcl}" ext=tftest.hcl ;;
      *.test.yaml) stem="${base%.test.yaml}" ext=test.yaml ;; # promtool (X1)
      *.*) stem="${base%.*}" ext="${base##*.}" ;;
      *) continue ;;
    esac
    case "${ext}" in
      sh | bats | md | yaml | yml | json | tf | tftest.hcl | test.yaml)
        [[ "${stem}" =~ ${KEBAB} ]] || viol R4 "${f}" "a .${ext} file name is lowercase kebab-case (NAMING.md R4)"
        ;;
      py)
        [[ "${stem}" =~ ${SNAKE} ]] || viol R4 "${f}" "a .py file name is snake_case (NAMING.md R4)"
        ;;
    esac
  done
}

# --- M1: make targets -------------------------------------------------------------------------------------------------------------
# Whole-system verbs stand alone (M1); any other target has two or more kebab-case segments, <area>-<verb>[-<variant>]. Which word a verb is
# is the GLOSSARY rule's business, not M1's.
BARE=" help tools up down start stop check status plan apply render fmt lint test "
check_make() {
  [[ -f Makefile ]] || return 0
  local t
  while IFS= read -r t; do
    [[ -n "${t}" && "${t}" != .* ]] || continue
    glossary "${t}" "Makefile:${t}" target
    if [[ ! "${t}" =~ ^[a-z][a-z0-9]*(-[a-z0-9]+)*$ ]]; then
      viol M1 "Makefile:${t}" "a make target is lowercase kebab-case"
      continue
    fi
    if [[ "${t}" != *-* ]]; then
      [[ "${BARE}" == *" ${t} "* ]] || viol M1 "Makefile:${t}" "a bare target is a whole-system verb (up, down, start, stop, check, status, plan, apply, render, fmt, lint, test, help, tools); use <area>-<verb>"
      continue
    fi
  done < <(awk '
    /^\.PHONY[ \t]*:/ { s = $0; sub(/^[^:]*:/, "", s); n = split(s, a, /[ \t]+/); for (i = 1; i <= n; i++) if (a[i] != "") print a[i]; next }
    /^[A-Za-z0-9_.%-]+([ \t]+[A-Za-z0-9_.%-]+)*[ \t]*:([^=]|$)/ { s = $0; sub(/:.*/, "", s); n = split(s, a, /[ \t]+/); for (i = 1; i <= n; i++) if (a[i] != "") print a[i] }
  ' Makefile | sort -u)
}

# --- G2: workflows ----------------------------------------------------------------------------------------------------------------
check_workflows() {
  local f base job name
  for f in "${WF_FILES[@]}"; do
    base="${f##*/}"
    [[ "${base%.*}" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] || viol G2 "${f}" "a workflow file name is lowercase kebab-case"
    glossary "${base%.*}" "${f}" all
    while IFS=$'\t' read -r job name; do
      [[ "${job}" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] || viol G2 "${f}:${job}" "a job id is lowercase kebab-case"
      if [[ "${job}" == ci-ok && "${name}" != "CI OK" ]]; then viol G2 "${f}:${job}" "the aggregate job ci-ok is named \"CI OK\""; fi
    done < <(awk '
      /^jobs:/ { on = 1; next }
      on && /^[^ \t#]/ { on = 0 }
      on && /^  [A-Za-z0-9_-]+:/ { if (j != "") print j "\t" nm; j = $1; sub(/:$/, "", j); nm = "" }
      on && j != "" && /^    name:/ { nm = $0; sub(/^    name:[ \t]*/, "", nm); gsub(/^["'"'"']|["'"'"']$/, "", nm) }
      END { if (j != "") print j "\t" nm }
    ' "${f}")
    if [[ "${base}" == ci.yml ]] && ! grep -q '^  ci-ok:' "${f}"; then viol G2 "${f}:ci-ok" "the workflow has no aggregate job ci-ok"; fi
  done
}

# --- E3, E4: environment variables we assign --------------------------------------------------------------------------------------
# E3's reserved prefixes: read from the rule's cell in NAMING.md (one source), plus TALOS, which the ruling adds.
RESERVED=" $(awk -F'|' '/^\| E3 /{ s = $3; while (match(s, /`[A-Z_]+`/)) { printf "%s ", substr(s, RSTART + 1, RLENGTH - 2); s = substr(s, RSTART + RLENGTH) } }' "${NAMING}")TALOS "
# The names a tool or platform documents (E2): each may be assigned. One line of source each.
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
# base directory specification, the AWS CLI, uv, POSIX), or the two shared bare names of NAMING.md E4 (DRY_RUN, NO_COLOR).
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
        if [[ "${name}" == "${p}"* ]]; then rule=E3; fi
      done
      if [[ "${rule}" == E3 ]]; then
        viol E3 "${f}:${name}" "${name} sits under a prefix a tool reserves and is not one of that tool's documented names"
      elif [[ "${name}" != ORRERY_* && "${name}" != STUB_* ]]; then
        # E4 skips a one-command prefix on a tool (plumbing for that call) and a workflow env name no script reads
        [[ "${kind}" != inline-tool ]] || continue
        if [[ "${kind}" == env ]] && ! git grep -q -E -e "\\\$\\{?${name}([^A-Za-z0-9_]|\$)" -- scripts; then continue; fi
        viol E4 "${f}:${name}" "an environment variable of ours starts ORRERY_ (or is DRY_RUN, NO_COLOR or STUB_*)"
      fi
    done < <(env_names "${f}" | sort -u)
  done
}
# env_names FILE: the UPPER_SNAKE names the file exports, sets in front of a command, defaults with : "${NAME:=...}", or (a workflow) sets under env:.
env_names() {
  awk "${AWKLIB}"'
    function blank(s,   out, q, c, e, body) {
      out = ""
      while (length(s) > 0) {
        c = substr(s, 1, 1)
        if (c == "\"" || c == "'"'"'") {
          e = index(substr(s, 2), c)
          if (e == 0) { out = out s; break }
          body = substr(s, 2, e - 1)
          if (index(body, "$") > 0) out = out c body c; else out = out c c
          s = substr(s, e + 2)
        } else { out = out c; s = substr(s, 2) }
      }
      return out
    }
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
        k = (s ~ /^[ \t]+"?\$\{(here|ROOT|ORRERY_ROOT)\}\// || s ~ /^[ \t]+"?([^ \t]*\/)?scripts\//) ? "inline-ours" : "inline-tool"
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

# --- S-N: shell functions and globals -----------------------------------------------------------------------------------------------
OLD_GLOBALS=" KC KCFG TC PLAIN KEY BACKUP_S3 " # NAMING.md "old patterns" (KC, KCFG, TC) and the rename plan's PLAIN, KEY, BACKUP_S3
check_shell() {
  local f fn used g
  declare -A libfn=()
  for f in "${SH_FILES[@]}"; do
    while IFS= read -r fn; do
      [[ -n "${fn}" ]] || continue
      glossary "${fn}" "${f}:${fn}" all
      case "${fn}" in
        do_*) viol S-N3 "${f}:${fn}" "a subcommand handler is cmd_<verb>, not do_<verb>" ;;
        require_*) viol S-N3 "${f}:${fn}" "a guard that exits is need_<thing>, not require_<thing>" ;;
      esac
      if [[ "${f}" == scripts/lib/* && "${fn}" != _* ]]; then libfn["${f}|${fn}"]=1; fi
    done < <(awk "${AWKLIB}"'
      skiphd() { next }
      /^[ \t]*#/ { next }
      match($0, /^[ \t]*(function[ \t]+)?[A-Za-z_][A-Za-z0-9_]*[ \t]*\(\)/) { s = substr($0, RSTART, RLENGTH); sub(/^[ \t]*(function[ \t]+)?/, "", s); sub(/[ \t]*\(\)$/, "", s); print s }
    ' "${f}")
    for g in ${OLD_GLOBALS}; do
      if grep -qE "(^|[^A-Za-z0-9_])${g}\+?=" "${f}"; then viol S-N4 "${f}:${g}" "${g} is on NAMING.md's old-patterns list: a global is a spelled-out UPPER_SNAKE name"; fi
    done
  done
  # a library function that nothing outside its own file uses is private: it starts with _ (S-N2)
  for g in "${!libfn[@]}"; do
    f="${g%%|*}" fn="${g#*|}"
    used="$(git grep -l -w -F -e "${fn}" -- scripts tests Makefile .github | grep -vxF "${f}" || true)"
    [[ -n "${used}" ]] || viol S-N2 "${f}:${fn}" "only its own library uses it, so it is private and starts with _"
  done
}

# --- T1: OpenTofu identifiers -------------------------------------------------------------------------------------------------------
check_tofu() {
  local f kind name
  for f in "${TF_FILES[@]}"; do
    while IFS=$'\t' read -r kind name; do
      [[ -n "${name}" ]] || continue
      [[ "${name}" =~ ^[a-z][a-z0-9]*(_[a-z0-9]+)*$ ]] || viol T1 "${f}:${kind}.${name}" "an OpenTofu identifier is snake_case (NAMING.md T1)"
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

# --- K3: our own label and annotation prefix ----------------------------------------------------------------------------------------
check_labels() {
  local f key
  for f in "${YAML_FILES[@]}"; do
    while IFS= read -r key; do
      [[ -n "${key}" ]] || continue
      viol K3 "${f}:${key}" "our own label prefix is lodestar-platform.github.io/ (NAMING.md K3)"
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

# --- the exceptions ---------------------------------------------------------------------------------------------------------------
ER=() EG=() EL=() EUSED=()
BAD_EXC=0
load_exceptions() {
  [[ -f "${EXC_FILE}" ]] || return 0
  local n=0 line rule glob
  local re='^([A-Za-z0-9-]+)[[:space:]]+([^[:space:]#]+)[[:space:]]+#[[:space:]]*([^[:space:]].*)$'
  while IFS= read -r line || [[ -n "${line}" ]]; do
    n=$((n + 1))
    [[ "${line}" =~ ^[[:space:]]*(#.*)?$ ]] && continue
    if [[ "${line}" =~ ${re} ]]; then
      rule="${BASH_REMATCH[1]}" glob="${BASH_REMATCH[2]}"
      ER+=("${rule}") EG+=("${glob}") EL+=("${n}") EUSED+=(0)
    else
      fail "${EXC_FILE}:${n}: malformed (want: <RULE> <subject-glob>  # <reason>)"
      BAD_EXC=$((BAD_EXC + 1))
    fi
  done <"${EXC_FILE}"
}

# --- run --------------------------------------------------------------------------------------------------------------------------
check_file_names
check_make
check_workflows
check_env
check_shell
check_tofu
check_labels
load_exceptions

nviol=0 nexc=0
for i in "${!VR[@]}"; do
  excepted=0
  for j in "${!ER[@]}"; do
    # shellcheck disable=SC2053 # the exception's subject is a glob on purpose
    if [[ "${ER[j]}" == "${VR[i]}" && "${VS[i]}" == ${EG[j]} ]]; then
      EUSED[j]=1
      excepted=1
    fi
  done
  if [[ "${excepted}" == 1 ]]; then
    nexc=$((nexc + 1))
  else
    nviol=$((nviol + 1))
    printf 'names: %s %s: %s\n' "${VR[i]}" "${VS[i]}" "${VW[i]}"
  fi
done
for j in "${!ER[@]}"; do
  if [[ "${EUSED[j]}" == 0 ]]; then
    fail "${EXC_FILE}:${EL[j]}: stale exception, ${ER[j]} ${EG[j]} matches no violation"
    BAD_EXC=$((BAD_EXC + 1))
  fi
done
mode="blocking"
[[ "${REPORT}" == 0 ]] || mode="report only"
printf 'names: %s violations, %s excepted (%s)\n' "${nviol}" "${nexc}" "${mode}"
if [[ "${BAD_EXC}" -gt 0 ]]; then exit 1; fi
if [[ "${REPORT}" == 0 && "${nviol}" -gt 0 ]]; then exit 1; fi
exit 0
