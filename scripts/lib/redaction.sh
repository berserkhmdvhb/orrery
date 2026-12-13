#!/usr/bin/env bash
# shellcheck shell=bash
# Sourced by lib/common.sh. Masks the values a person must not read (docs/operations/scripts.md, Redaction).
#   redaction::add VALUE...   register literal values to hide; empty and shorter than 4 characters are ignored, a value with
#                         newlines is registered line by line
#   redaction::stream         stdin to stdout: every registered value becomes ***, longest first; the API address becomes <api>;
#                         under ORRERY_ENV=ovh a UUID becomes <id>
#   redaction::run [--stderr-only] CMD...   CMD with stderr (and stdout, unless --stderr-only) through redaction::stream; CMD's exit status
# The registered values live in an unexported array. They reach awk only as an assignment prefixed to the awk command alone,
# so no child process inherits them and no command line shows them. The run log's logger gets them from a mode-600 registrations file instead
# (_redaction::log_reg), because it must see values registered after it started.
# Sourced twice in one process (a script and a library both source common.sh), the second time changes nothing: it must not empty the list.
[[ -z "${_REDACTION_LOADED:-}" ]] || return 0
_REDACTION_LOADED=1
_REDACT=()
_REDACT_API=""

redaction::add() {
  local v l
  for v in "$@"; do
    while IFS= read -r l || [[ -n "${l}" ]]; do
      if [[ "${#l}" -ge 4 ]]; then
        _REDACT+=("${l}")
        _redaction::log_reg V "${l}"
      fi
    done <<<"${v}"
  done
  return 0
}

# _redaction::api_set ADDRESS: the load balancer's address, shown as <api> (ORRERY_ENV=ovh).
_redaction::api_set() {
  [[ "${#1}" -lt 4 ]] || {
    _REDACT_API="$1"
    _redaction::log_reg A "$1"
  }
}
# _redaction::log_reg KIND VALUE: while a run log is active (run_log_start), the logger masks what is registered at any point of the run, also by a
# child script: it re-reads this file, which lives in the run's private mode-700 directory and is removed on exit (docs/operations/scripts.md, Run log).
# V = a value, A = the API address. A builtin printf: the value is on no command line.
_redaction::log_reg() {
  [[ -z "${ORRERY_LOG_REGS:-}" || ! -f "${ORRERY_LOG_REGS}" ]] || printf '%s%s\n' "$1" "$2" >>"${ORRERY_LOG_REGS}"
  return 0
}
# _redaction::api_load: read it from endpoints.json when the environment has one (a missing file or address is not an error).
_redaction::api_load() {
  local f api
  [[ "${ORRERY_ENV:-local}" == ovh ]] || return 0
  f="$(orrery_endpoints_file)"
  [[ -f "${f}" ]] || return 0
  api=$(jq -r '.api_address // empty' "${f}" 2>/dev/null) || api=""
  _redaction::api_set "${api}"
}

# shellcheck disable=SC2016 # awk program
_REDACT_AWK_FUNCS='
function redact_value(s, v, r,   out, p, c, lead, trail) {
  lead = (v ~ /^[0-9]/); trail = (v ~ /[0-9]$/); out = ""
  while ((p = index(s, v)) > 0) {
    if (lead) { c = (p > 1) ? substr(s, p - 1, 1) : substr(out, length(out), 1); if (c ~ /[0-9]/) { out = out substr(s, 1, p); s = substr(s, p + 1); continue } }
    if (trail) { c = substr(s, p + length(v), 1); if (c ~ /[0-9]/) { out = out substr(s, 1, p); s = substr(s, p + 1); continue } }
    out = out substr(s, 1, p - 1) r; s = substr(s, p + length(v))
  }
  return out s
}
function rep(x, n,   o) { while (n-- > 0) o = o x; return o }'
# shellcheck disable=SC2016 # awk program
_REDACT_AWK="${_REDACT_AWK_FUNCS}"'
BEGIN {
  n = split(ENVIRON["REDACT_LIST"], raw, "\n")
  for (i = 1; i <= n; i++) if (raw[i] != "") v[++m] = raw[i]
  for (i = 2; i <= m; i++) { x = v[i]; for (j = i - 1; j >= 1 && length(v[j]) < length(x); j--) v[j + 1] = v[j]; v[j + 1] = x }
  h = "[0-9a-fA-F]"; uu = rep(h, 8) "-" rep(h, 4) "-" rep(h, 4) "-" rep(h, 4) "-" rep(h, 12)
  api = ENVIRON["REDACT_API"]
}
{
  line = $0
  if (api != "") line = redact_value(line, api, "<api>")
  for (i = 1; i <= m; i++) line = redact_value(line, v[i], "***")
  if (ovh) gsub(uu, "<id>", line)
  print line; fflush()
}'

# The run log's logger (run_log_start): the same masking, but the values come from the registrations file, re-read for every line, so a
# value registered after the log started (or by a child script) is masked from its next line on. Escape sequences (colour) are dropped.
# shellcheck disable=SC2016 # awk program
_REDACT_LOG_AWK="${_REDACT_AWK_FUNCS}"'
function refresh(file,   r, k, c, x, j) {
  c = 0
  while ((getline r < file) > 0) {
    if (++c <= done) continue
    k = substr(r, 1, 1); x = substr(r, 2)
    if (x == "") continue
    if (k == "A") api = x
    else if (k == "V") { for (j = m; j >= 1 && length(v[j]) < length(x); j--) v[j + 1] = v[j]; v[j + 1] = x; m++ }
  }
  close(file); done = c
}
BEGIN { h = "[0-9a-fA-F]"; uu = rep(h, 8) "-" rep(h, 4) "-" rep(h, 4) "-" rep(h, 4) "-" rep(h, 12) }
{
  refresh(regs); line = $0
  gsub(/\033\[[0-9;]*[A-Za-z]/, "", line)
  if (api != "") line = redact_value(line, api, "<api>")
  for (i = 1; i <= m; i++) line = redact_value(line, v[i], "***")
  if (ovh) gsub(uu, "<id>", line)
  print line; fflush()
}'

redaction::stream() {
  local ovh=0
  [[ "${ORRERY_ENV:-local}" != ovh ]] || ovh=1
  REDACT_LIST="$(printf '%s\n' ${_REDACT[@]+"${_REDACT[@]}"})" REDACT_API="${_REDACT_API}" awk -v ovh="${ovh}" "${_REDACT_AWK}"
}

# redaction::run [--stderr-only] CMD...: returns only after both filters have flushed, so a masked line never prints after the next step's output.
redaction::run() {
  local rc=0 o e po="" pe="" stdout=1
  if [[ "${1:-}" == --stderr-only ]]; then
    stdout=0
    shift
  fi
  if [[ "${stdout}" == 1 ]]; then
    exec {o}> >(redaction::stream)
    po=$!
  fi
  exec {e}> >(redaction::stream >&2)
  pe=$!
  if [[ -n "${po}" ]]; then
    "$@" >&"${o}" 2>&"${e}" {o}>&- {e}>&- || rc=$?
    exec {o}>&-
  else
    "$@" 2>&"${e}" {e}>&- || rc=$?
  fi
  exec {e}>&-
  wait ${po:+"${po}"} "${pe}" 2>/dev/null || true
  return "${rc}"
}

# Run directly, this file is only a library. common.sh sources this file, so it is loaded here by a path the linter does not follow.
if [[ "${BASH_SOURCE[0]}" == "$0" && -z "${_REDACTION_DIRECT:-}" ]]; then
  _REDACTION_DIRECT=1
  # shellcheck source=/dev/null
  source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
  redaction::usage() {
    cat <<'EOS'
Usage: source scripts/lib/common.sh      (it sources this file)

The redaction library: redaction::add VALUE..., redaction::stream and redaction::run CMD.... It masks the registered values in what a person reads
and does nothing when run. See docs/operations/scripts.md, Redaction.
EOS
    help_common
  }
  library_direct_run redaction::usage "$@"
fi
