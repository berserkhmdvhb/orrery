#!/usr/bin/env bash
# shellcheck shell=bash
# Sourced by lib/common.sh. Masks the values a person must not read (docs/operations/scripts.md, Redaction).
#   redact_add VALUE...   register literal values to hide; empty and shorter than 4 characters are ignored, a value with
#                         newlines is registered line by line
#   redact_stream         stdin to stdout: every registered value becomes ***, longest first; the API address becomes <api>;
#                         under ORRERY_ENV=ovh a UUID becomes <id>
#   run_redacted CMD...   CMD with stderr (and stdout, unless REDACT_STDOUT=0) through redact_stream; CMD's exit status
# The registered values live in an unexported array. They reach awk only as an assignment prefixed to the awk command alone,
# so no child process inherits them and no command line shows them.
# Sourced twice in one process (a script and a library both source common.sh), the second time changes nothing: it must not empty the list.
[[ -z "${_REDACTION_LOADED:-}" ]] || return 0
_REDACTION_LOADED=1
_REDACT=()
_REDACT_API=""

redact_add() {
  local v l
  for v in "$@"; do
    while IFS= read -r l || [[ -n "${l}" ]]; do
      [[ "${#l}" -ge 4 ]] && _REDACT+=("${l}")
    done <<<"${v}"
  done
  return 0
}

# _redact_api_set ADDRESS: the load balancer's address, shown as <api> (ORRERY_ENV=ovh).
_redact_api_set() { [[ "${#1}" -lt 4 ]] || _REDACT_API="$1"; }
# _redact_api_load: read it from endpoints.json when the environment has one (a missing file or address is not an error).
_redact_api_load() {
  local f api
  [[ "${ORRERY_ENV:-laptop}" == ovh ]] || return 0
  f="$(orrery_endpoints_file)"
  [[ -f "${f}" ]] || return 0
  api=$(jq -r '.api_address // empty' "${f}" 2>/dev/null) || api=""
  _redact_api_set "${api}"
}

# shellcheck disable=SC2016 # awk program
_REDACT_AWK='
function mask(s, v, r,   out, p, c, lead, trail) {
  lead = (v ~ /^[0-9]/); trail = (v ~ /[0-9]$/); out = ""
  while ((p = index(s, v)) > 0) {
    if (lead) { c = (p > 1) ? substr(s, p - 1, 1) : substr(out, length(out), 1); if (c ~ /[0-9]/) { out = out substr(s, 1, p); s = substr(s, p + 1); continue } }
    if (trail) { c = substr(s, p + length(v), 1); if (c ~ /[0-9]/) { out = out substr(s, 1, p); s = substr(s, p + 1); continue } }
    out = out substr(s, 1, p - 1) r; s = substr(s, p + length(v))
  }
  return out s
}
function rep(x, n,   o) { while (n-- > 0) o = o x; return o }
BEGIN {
  n = split(ENVIRON["REDACT_LIST"], raw, "\n")
  for (i = 1; i <= n; i++) if (raw[i] != "") v[++m] = raw[i]
  for (i = 2; i <= m; i++) { x = v[i]; for (j = i - 1; j >= 1 && length(v[j]) < length(x); j--) v[j + 1] = v[j]; v[j + 1] = x }
  h = "[0-9a-fA-F]"; uu = rep(h, 8) "-" rep(h, 4) "-" rep(h, 4) "-" rep(h, 4) "-" rep(h, 12)
  api = ENVIRON["REDACT_API"]
}
{
  line = $0
  if (api != "") line = mask(line, api, "<api>")
  for (i = 1; i <= m; i++) line = mask(line, v[i], "***")
  if (ovh) gsub(uu, "<id>", line)
  print line; fflush()
}'

redact_stream() {
  local ovh=0
  [[ "${ORRERY_ENV:-laptop}" != ovh ]] || ovh=1
  REDACT_LIST="$(printf '%s\n' ${_REDACT[@]+"${_REDACT[@]}"})" REDACT_API="${_REDACT_API}" awk -v ovh="${ovh}" "${_REDACT_AWK}"
}

# run_redacted CMD...: returns only after both filters have flushed, so a masked line never prints after the next step's output.
run_redacted() {
  local rc=0 o e po="" pe=""
  if [[ "${REDACT_STDOUT:-1}" != 0 ]]; then
    exec {o}> >(redact_stream)
    po=$!
  fi
  exec {e}> >(redact_stream >&2)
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
  usage() {
    cat <<'EOS'
Usage: source scripts/lib/common.sh      (it sources this file)

The redaction library: redact_add VALUE..., redact_stream and run_redacted CMD.... It masks the registered values in what a person reads
and does nothing when run. See docs/operations/scripts.md, Redaction.
EOS
    help_common
  }
  parse_args "$@"
  usage_error "this is a library: source it from a script"
fi
