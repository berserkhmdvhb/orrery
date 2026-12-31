#!/usr/bin/env bash
# shellcheck shell=bash
# standard S01: common.sh is run directly on purpose (-h says it is a library: tests/common.bats), so it keeps its shebang and its execute bit
# The one library every orrery script sources (docs/operations/scripts.md). Source it first, then define usage() and call parse_args:
#   source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"      (scripts/check/ uses ../lib/common.sh)
# It sets strict mode and an ERR trap, and gives every script the same logging, banner, command printing (run, DRY_RUN),
# checks (need_cmd, need_file, the guards (refuse_root, need_secret_file, need_cluster), confirm, need_lab), cleanup and result line (pass, fail, summary).
# Presentation goes to stderr, so a script's stdout stays data. Colour only on a terminal, never with NO_COLOR or TERM=dumb.
# Sourced twice (a library sourcing the library) is a no-op; not exported, so a child script still loads its own copy.
# S05, the first statements, in syntax bash 3 parses: _bash_ok MAJOR refuses a bash older than 5 (exit 2); a function so a test can give it a number
# (BASH_VERSINFO is read-only).
_bash_ok() {
  [[ "$1" -ge 5 ]] && return 0
  printf 'orrery needs bash 5 or newer (found %s); install it with your package manager\n' "${BASH_VERSION%%[!0-9.]*}" >&2
  _SUMMARIZED=1 # the exit trap, when it is set (a test calls this late), adds no line of its own
  exit 2
}
_bash_ok "${BASH_VERSINFO[0]}"
[[ -z "${_ORRERY_COMMON_SOURCED:-}" ]] || return 0
_ORRERY_COMMON_SOURCED=1
set -Eeuo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly REPO_ROOT
# The pinned tools of `make tools` come first, unless PATH already holds them (the Makefile prepends them; the tests put stubs before).
case ":${PATH}:" in *":${REPO_ROOT}/.tools/bin:"*) ;; *) PATH="${REPO_ROOT}/.tools/bin:${PATH}" ;; esac
_ME="${ORRERY_SCRIPT:-$(basename "${BASH_SOURCE[${#BASH_SOURCE[@]} - 1]}")}"
_T0=${SECONDS}
# One id per run: make sets it once; a script started outside make makes its own, and the scripts it starts inherit it.
[[ -n "${ORRERY_RUN_ID:-}" ]] || ORRERY_RUN_ID=$(printf '%06x' $(((RANDOM * 32768 + RANDOM) & 0xffffff)))
export ORRERY_RUN_ID
quiet=0 # -q: only failures and the result line
_PASS=0 _FAIL=0
_SUMMARIZED=0 # 1 once the result line is printed (or the script's output is data and has none)
_GROUP=0
_CLEAN=()
# shellcheck source=redaction.sh
source "$(dirname "${BASH_SOURCE[0]}")/redaction.sh"

# _tty2: stderr is a terminal, or was one before run_log_start put the log's tee in front of it (a child script inherits ORRERY_TTY2).
_tty2() { [[ -t 2 || "${ORRERY_TTY2:-}" == 1 ]]; }
if _tty2 && [[ -z "${NO_COLOR:-}" && "${TERM:-dumb}" != dumb ]]; then
  C_RED=$'\033[31m' C_GRN=$'\033[32m' C_YEL=$'\033[33m' C_DIM=$'\033[2m' C_BOLD=$'\033[1m' C_OFF=$'\033[0m'
else
  C_RED='' C_GRN='' C_YEL='' C_DIM='' C_BOLD='' C_OFF=''
fi

_gha() { [[ "${GITHUB_ACTIONS:-}" == true ]]; }
# is_on NAME [DEFAULT]: the boolean setting NAME (NAMING.md N3.5): 0 for 1, true, yes or on; 1 for 0, false, no, off or empty; unset is DEFAULT (empty
# unless given). Anything else is `✗ NAME=<value>: use 1 or 0`, exit 2. Every boolean environment read goes through it.
is_on() {
  case "${!1-${2:-}}" in
    1 | true | yes | on) return 0 ;;
    0 | false | no | off | '') return 1 ;;
    *)
      err "${G_FAIL} $1=${!1}: use 1 or 0"
      _SUMMARIZED=1
      exit 2
      ;;
  esac
}

# --- logging: all of it on stderr, with the script's name -----------------------------------------------------------------
info() { [[ "${quiet}" == 1 ]] || printf '%s: %s\n' "${_ME}" "$*" >&2; }
ok() { [[ "${quiet}" == 1 ]] || printf '%s: %s%s%s %s\n' "${_ME}" "${C_GRN}" "${G_OK}" "${C_OFF}" "$*" >&2; }
warn() {
  if _gha; then printf '::warning::%s: %s\n' "${_ME}" "$*" >&2; else printf '%s: %swarning:%s %s\n' "${_ME}" "${C_YEL}" "${C_OFF}" "$*" >&2; fi
}
err() {
  if _gha; then printf '::error::%s: %s\n' "${_ME}" "$*" >&2; else printf '%s: %s%s%s\n' "${_ME}" "${C_RED}" "$*" "${C_OFF}" >&2; fi
}
# die MSG [CODE]: 1 by default, 2 for misuse or a refusal, 124 for a wait that ran out of time, 127 for a missing tool.
die() {
  err "$1"
  exit "${2:-1}"
}

# --- glyphs (S21): UTF-8, or ASCII when ORRERY_ASCII=1 or the locale names no UTF-8 (LC_ALL, else LC_CTYPE, else LANG; all unset is UTF-8) --
# Every printer takes its symbols from here, never a literal. The ASCII set: ok, x, !, >, +-| for the box, ... for the ellipsis.
_ascii_wanted() {
  is_on ORRERY_ASCII && return 0
  local loc="${LC_ALL:-${LC_CTYPE:-${LANG:-}}}"
  [[ -n "${loc}" ]] || return 1
  case "${loc,,}" in *utf-8* | *utf8*) return 1 ;; esac
  return 0
}
# shellcheck disable=SC2034 # G_WAIT is read by ui.sh
G_OK=✓ G_FAIL=✗ G_WARN=⚠ G_RUN=▶ G_READ=▷ G_ELLIPSIS=… G_DOT=· G_ARROW=→ G_DASH=─ G_WAIT=⏳
G_BOX_TL=╔ G_BOX_TR=╗ G_BOX_BL=╚ G_BOX_BR=╝ G_BOX_H=═ G_BOX_V=║
if _ascii_wanted; then
  # shellcheck disable=SC2034 # G_WAIT is read by ui.sh
  G_OK=ok G_FAIL=x G_WARN='!' G_RUN='>' G_READ='<' G_ELLIPSIS=... G_DOT=- G_ARROW='->' G_DASH=- G_WAIT=wait
  G_BOX_TL=+ G_BOX_TR=+ G_BOX_BL=+ G_BOX_BR=+ G_BOX_H=- G_BOX_V='|'
fi
# shellcheck disable=SC2034 # G_WAIT is read by ui.sh
readonly G_OK G_FAIL G_WARN G_RUN G_READ G_ELLIPSIS G_DOT G_ARROW G_DASH G_WAIT G_BOX_TL G_BOX_TR G_BOX_BL G_BOX_BR G_BOX_H G_BOX_V

# _script_command: the running script and its arguments as given, as the banner's command line shows them (repo-relative path, secrets masked).
_script_command() {
  local src cmd
  src="${BASH_SOURCE[${#BASH_SOURCE[@]} - 1]}"
  src="$(cd "$(dirname "${src}")" && pwd)/$(basename "${src}")"
  cmd="${src#"${REPO_ROOT}"/}"
  [[ "${#argv[@]}" -eq 0 ]] || cmd+=" $(_quote_argv "${argv[@]}")"
  _redact_api "${cmd% }"
}
# _rerun_hint ENV: "run it as: ORRERY_ENV=ENV make <target>" (the target the banner shows), or the script call when it did not start from make.
_rerun_hint() {
  if [[ -n "${ORRERY_MAKE_TARGET:-}" ]]; then
    printf 'run it as: ORRERY_ENV=%s make %s\n' "$1" "${ORRERY_MAKE_TARGET}"
  else
    printf 'run it as: ORRERY_ENV=%s %s\n' "$1" "$(_script_command)"
  fi
}
# --- output ---------------------------------------------------------------------------------------------------------------
# banner TITLE [SUBTITLE]: opens a ::group:: under GitHub Actions.
banner() {
  [[ "${quiet}" == 1 ]] && return 0
  if _gha; then
    _GROUP=1
    printf '::group::%s\n' "$1" >&2
  else
    printf '%s%s%s %s %s%s%s\n' "${C_BOLD}" "${G_BOX_H}" "${G_BOX_H}" "$1" "${G_BOX_H}" "${G_BOX_H}" "${C_OFF}" >&2
  fi
  [[ -z "${2:-}" ]] || printf '%s%s%s\n' "${C_DIM}" "$2" "${C_OFF}" >&2
}
# step TEXT: the ==> line, and the step's name and start time for the step table (S26).
_STEP_NAMES=() _STEP_STARTS=()
step() {
  _STEP_NAMES+=("$*")
  _STEP_STARTS+=("${SECONDS}")
  [[ "${quiet}" == 1 ]] || printf '%s==>%s %s\n' "${C_BOLD}" "${C_OFF}" "$*" >&2
}
# _step_table: before the closing line, one line per step (its name cut to 48 characters, its duration in seconds up to the next step or now),
# 60 columns at most like the banner; in a ::group:: under GITHUB_ACTIONS. Nothing under -q, in a data_script (they set quiet) or without a step.
# Printed once: the list is emptied.
_step_table() {
  local i end n="${#_STEP_NAMES[@]}"
  [[ "${quiet}" != 1 && "${n}" -gt 0 ]] || return 0
  if _gha; then
    _end_group
    printf '::group::steps\n' >&2
  else
    printf '%ssteps:%s\n' "${C_DIM}" "${C_OFF}" >&2
  fi
  for ((i = 0; i < n; i++)); do
    end="${_STEP_STARTS[i + 1]:-${SECONDS}}"
    printf '  %-48s %7s\n' "$(_cut 48 "${_STEP_NAMES[i]}")" "$((end - _STEP_STARTS[i]))s" >&2
  done
  ! _gha || printf '::endgroup::\n' >&2
  _STEP_NAMES=() _STEP_STARTS=()
}
# run_banner TITLE: the run's header on stderr: what runs (title), where (environment, region once loaded, git state), when (UTC) and the
# command (make target → script and arguments, masked like the ▶ lines). Once per run: a script started by one that showed it prints one line.
# Form: ORRERY_BANNER=box|plain|group (off: test-only, prints nothing), else a box on a terminal, a ::group:: under GITHUB_ACTIONS, plain lines otherwise. Nothing under -q or data_script.
run_banner() {
  [[ "${quiet}" == 1 || "${ORRERY_BANNER:-}" == off ]] && return 0
  local LC_ALL=C.UTF-8 form="${ORRERY_BANNER:-}" envl region when cmd src br sha dirty line rule
  if [[ -z "${form}" ]]; then
    if _gha; then
      form=group
    elif _tty2 && [[ -z "${NO_COLOR:-}" && "${TERM:-dumb}" != dumb ]]; then
      form=box
    else
      form=plain
    fi
  fi
  envl="environment ${ORRERY_ENV}"
  # On ovh the region is the credentials file's OS_REGION_NAME: read here (not a secret, not exported), because the parent scripts load it only in tofu.sh.
  region="${OS_REGION_NAME:-}"
  if [[ -z "${region}" && "${ORRERY_ENV}" == ovh && -r "$(orrery_ovh_openstack_env_file)" ]]; then
    while IFS= read -r line || [[ -n "${line}" ]]; do
      [[ "${line}" =~ ^OS_REGION_NAME=([A-Za-z0-9_-]+)$ ]] && region="${BASH_REMATCH[1]}"
    done <"$(orrery_ovh_openstack_env_file)"
  fi
  [[ -z "${region}" ]] || envl+=" ${G_DOT} region ${region}"
  if command -v git >/dev/null && [[ "$(git -C "${REPO_ROOT}" rev-parse --is-inside-work-tree 2>/dev/null)" == true ]]; then
    br=$(git -C "${REPO_ROOT}" rev-parse --abbrev-ref HEAD 2>/dev/null) || br=HEAD
    sha=$(git -C "${REPO_ROOT}" rev-parse --short HEAD 2>/dev/null) || sha=''
    dirty=clean
    [[ -z "$(git -C "${REPO_ROOT}" status --porcelain 2>/dev/null)" ]] || dirty=dirty
    envl+=" ${G_DOT} ${br}@${sha} (${dirty})"
  fi
  when="$(TZ=UTC printf '%(%Y-%m-%d %H:%M:%SZ)T' -1) ${G_DOT} run ${ORRERY_RUN_ID}"
  cmd="$(_script_command)"
  if [[ "${ORRERY_BANNER_SHOWN:-}" == "${ORRERY_RUN_ID}" ]]; then # a script of this run already showed the header: one line
    printf '%s\n' "$(_cut 60 "${G_DASH}${G_DASH} orrery ${G_DOT} $1 ${G_DOT} ${cmd}")" >&2
    return 0
  fi
  [[ -z "${ORRERY_MAKE_TARGET+x}" ]] || cmd="make${ORRERY_MAKE_TARGET:+ ${ORRERY_MAKE_TARGET}} ${G_ARROW} ${cmd}"
  cmd="command: ${cmd}"
  export ORRERY_BANNER_SHOWN="${ORRERY_RUN_ID}"
  if [[ "${form}" == box ]]; then
    printf -v rule '%58s' ''
    printf '%s%s%s\n' "${G_BOX_TL}" "${rule// /${G_BOX_H}}" "${G_BOX_TR}" >&2
    for line in "orrery ${G_DOT} $1" "${envl}" "${when}" "${cmd}"; do
      line="$(_cut 56 "${line}")"
      printf '%s %s%*s %s\n' "${G_BOX_V}" "${line}" $((56 - ${#line})) '' "${G_BOX_V}" >&2
    done
    printf '%s%s%s\n' "${G_BOX_BL}" "${rule// /${G_BOX_H}}" "${G_BOX_BR}" >&2
  elif [[ "${form}" == group ]]; then
    _GROUP=1
    printf '::group::orrery %s %s\n%s\n%s\n%s\n' "${G_DOT}" "$1" "${envl}" "${when}" "${cmd}" >&2
  else
    printf '%s\n%s\n%s\n%s\n' "$(_cut 60 "orrery ${G_DOT} $1")" "$(_cut 60 "${envl}")" "$(_cut 60 "${when}")" "$(_cut 60 "${cmd}")" >&2
  fi
}
# _cut N TEXT: TEXT, cut to N characters with … when longer.
_cut() {
  local LC_ALL=C.UTF-8
  if [[ "${#2}" -gt "$1" ]]; then printf '%s%s' "${2:0:$1-${#G_ELLIPSIS}}" "${G_ELLIPSIS}"; else printf '%s' "$2"; fi
}
_end_group() {
  [[ "${_GROUP}" == 1 ]] || return 0
  _GROUP=0
  printf '::endgroup::\n' >&2
}

# --- running commands -----------------------------------------------------------------------------------------------------
# _quote_argv ARG...: the arguments as one pasteable line (trailing space), each masked raw first by redaction::stream, then quoted: a changed argument
# is single-quoted (an embedded ' as '\''), any other is %q-quoted. Quoting first would escape a secret's space, $, ! or quote and the mask, which
# matches the raw value, would miss it. A path under the repository root is shown without it (display_path), after the masking.
_quote_argv() {
  local a m s
  for a in "$@"; do
    m="$(printf '%s' "${a}" | redaction::stream)"
    s="${m}"
    [[ "${m}" != "${REPO_ROOT}"/?* ]] || s="$(display_path "${m}")" # display only: a path under the repository root reads scripts/...
    if [[ "${m}" != "${a}" ]]; then printf "'%s' " "${s//\'/\'\\\'\'}"; else printf '%q ' "${s}"; fi
  done
}
# run CMD...: print "▶ CMD..." (quoted so it can be pasted), then run it; DRY_RUN=1 prints without running.
# Secrets never travel in argv (they go by stdin or the environment), so every command is safe to print.
# _print_line GLYPH CMD...: the line "GLYPH CMD..." on stdout (quoted so it can be pasted, the load balancer address masked); the callers send it to stderr.
_print_line() {
  local g=$1 s
  shift
  s="$(_redact_api "$(_quote_argv "$@")")"
  printf '%s%s%s %s\n' "${C_DIM}" "${g}" "${C_OFF}" "${s% }"
}
# _print_cmd CMD...: print "▶ CMD..." on stderr unless quiet; run and certs.sh's show print through it.
_print_cmd() { [[ "${quiet}" == 1 ]] || _print_line "${G_RUN}" "$@" >&2; }
# _VERBOSE_FD: a saved copy of the script's stderr, where the ▷ lines go, so the caller's redirections on a call (2>/dev/null, 2>&1 into a capture) never
# touch them. 2 until _verbose_fd_refresh runs; it runs wherever the library sets up or restores the script's stderr (parse_args, stamp_output,
# _stamp_finish, run_log_start, _log_finish), so the line carries the time (-t) and reaches the run log like any other stderr line.
_VERBOSE_FD=2
_verbose_fd_refresh() {
  [[ "${_VERBOSE_FD}" == 2 ]] || exec {_VERBOSE_FD}>&-
  _VERBOSE_FD=2
  exec {_VERBOSE_FD}>&2 || _VERBOSE_FD=2
}
_RUN_ARGV=() # the argv of the run in progress: _on_err prints it (the trap sees only the wrapper's "$@")
run() {
  _RUN_ARGV=("$@")
  _print_cmd "$@"
  is_on DRY_RUN || "$@"
}
# run_read CMD...: a read: print "▷ CMD..." (masked like the ▶ line) when verbose is on (-v, ORRERY_VERBOSE=1, V=1 make <target>, make <target> V=1), then run it,
# also under DRY_RUN (a read changes nothing); same argv, same exit status. Every external tool call goes through run (a write) or run_read (a read).
# The ▷ line goes to _VERBOSE_FD, so `run_read cmd 2>/dev/null` and `x=$(run_read cmd 2>&1)` show it and capture only the command's own output.
run_read() {
  _RUN_ARGV=("$@")
  ! is_on ORRERY_VERBOSE || _print_line "${G_READ}" "$@" >&"${_VERBOSE_FD}"
  "$@"
}
dry() { is_on DRY_RUN; }
# _redact_api TEXT: TEXT with the load balancer's address shown as <api> (ORRERY_ENV=ovh, endpoints.json present); for printing only.
_redact_api() {
  local f api
  f="$(orrery_endpoints_file)"
  if [[ "${ORRERY_ENV}" == ovh && -f "${f}" ]]; then
    api=$(jq -r '.api_address // empty' "${f}" 2>/dev/null) || api=""
    [[ -z "${api}" ]] || {
      _redaction::api_set "${api}"
      printf '%s' "${1//"${api}"/<api>}"
      return 0
    }
  fi
  printf '%s' "$1"
}

# retry [--attempts N] [--delay S] [--discard-stderr] [--label TEXT] --timeout S -- CMD...: an idempotent read, tried up to N times (default 3), each try under
# `timeout --kill-after=10 S`. The pause before the next try starts at S (default 10), doubles and stops at 60. It returns the last try's
# status (124 for a try that timed out). CMD is an external command, never a shell function (timeout cannot run one); never an apply,
# create, set, delete or upgrade (docs/operations/scripts.md, Retries). The warning names the command, never its arguments.
# --foreground: without it timeout moves the command to a new process group and a terminal Ctrl-C never reaches it (a 900 s plan would
# ignore it). The cost: on a timeout only the command itself is signalled, not its children (tofu stops its own providers).
# 126, 127 and 130 return at once: they are not transient.
# CMD may start with run_read: retry prints its ▷ line (with -v) once per try and gives timeout the rest; `run` is refused (exit 2): a write is never retried.
# --label TEXT: the warning names TEXT in place of the command's base name (a wrapper such as `bash -c` says nothing about what is awaited); TEXT must not hold a secret or an address.
# --discard-stderr drops CMD's own stderr (it can carry a token or an address) and keeps the warning, which a caller's 2>/dev/null would hide.
# The two failing returns of retry carry the same text, `return "${retry_rc}"`: _on_err then prints the source line of the call (the text, never the values), where for run it prints the expanded argv.
# _retry_num NAME VALUE: a whole number of 1 or more, else exit 2.
_retry_num() { [[ "$2" =~ ^[1-9][0-9]*$ ]] || die "retry: --$1 needs a whole number of 1 or more" 2; }
retry() {
  local attempts=3 delay=10 limit="" quiet_cmd=0 n=1 retry_rc label="" read_wrap=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --attempts) attempts="${2:-}" && _retry_num attempts "${attempts}" && shift 2 ;;
      --delay) delay="${2:-}" && _retry_num delay "${delay}" && shift 2 ;;
      --discard-stderr) quiet_cmd=1 && shift ;;
      --label) label="${2:-}" && shift 2 ;;
      --timeout) limit="${2:-}" && _retry_num timeout "${limit}" && shift 2 ;;
      --) shift && break ;;
      *) die "retry: unknown option: $1" 2 ;;
    esac
  done
  [[ -n "${limit}" ]] || die "retry: --timeout is required" 2
  [[ $# -gt 0 ]] || die "retry: no command" 2
  [[ "$1" != run ]] || die "retry: a write is never retried (run); retry takes a read: -- run_read CMD…" 2
  # `retry … -- run_read CMD…`: timeout cannot execute a shell function, so the wrapper's job is done here, once per try (the ▷ line), and timeout gets CMD alone.
  [[ "$1" != run_read ]] || { read_wrap=1 && shift; }
  [[ $# -gt 0 ]] || die "retry: no command" 2
  while :; do
    retry_rc=0
    [[ "${read_wrap}" == 0 ]] || ! is_on ORRERY_VERBOSE || _print_line "${G_READ}" "$@" >&"${_VERBOSE_FD}"
    if [[ "${quiet_cmd}" == 1 ]]; then
      timeout --foreground --kill-after=10 "${limit}" "$@" 2>/dev/null || retry_rc=$?
    else
      timeout --foreground --kill-after=10 "${limit}" "$@" || retry_rc=$?
    fi
    # not transient: not executable, not found, interrupted
    case "${retry_rc}" in 126 | 127 | 130) return "${retry_rc}" ;; esac
    [[ "${retry_rc}" != 0 && "${n}" -lt "${attempts}" ]] || return "${retry_rc}"
    printf '%s: %s %s failed (exit %s), attempt %s of %s in %ss\n' "${_ME}" "${G_WARN}" "${label:-$(basename "$1")}" "${retry_rc}" $((n + 1)) "${attempts}" "${delay}" >&2
    sleep "${delay}"
    n=$((n + 1))
    delay=$((delay * 2 > 60 ? 60 : delay * 2))
  done
}

# use_kubeconfig FILE: the two kubectl arrays every call goes through (docs/operations/scripts.md, kubectl). KC: a short call (get, apply, patch,
# delete, label, create), the API must answer within 30 s. KCW: a verb that waits (wait, rollout status, drain, logs, exec, port-forward),
# no request timeout; the verb carries its own --timeout. A read inside a wait is `retry --attempts 1 --timeout 30 -- "${KC[@]}" ...`.
# shellcheck disable=SC2034 # KC and KCW are read by the scripts that call this
use_kubeconfig() {
  KC=(kubectl --kubeconfig "$1" --request-timeout=30s)
  KCW=(kubectl --kubeconfig "$1")
}

# Run CMD directly when the session is in the libvirt group, else through `sg libvirt -c`.
with_libvirt_group() {
  if [[ " $(id -nG) " == *" libvirt "* ]]; then
    "$@"
  else
    local cmd
    cmd=$(printf '%q ' "$@")
    sg libvirt -c "${cmd}"
  fi
}

# --- checks ---------------------------------------------------------------------------------------------------------------
# need_cmd NAME...: a missing tool exits 127 with the fix hint.
need_cmd() {
  local c
  for c in "$@"; do
    command -v "${c}" >/dev/null || die "${c} not found; run make tools" 127
  done
}
# need_file PATH [MODE [HINT]]: the file exists and, when MODE is given, has that mode.
need_file() {
  if [[ ! -f "$1" ]]; then
    local lit=''
    # shellcheck disable=SC2088,SC2016 # the literal ~ is what is matched
    [[ "$1" != '~'* ]] || lit=' (the shell did not expand ~: use $HOME)'
    die "$(display_path "$1") is missing${3:+ ($3)}${lit}"
  fi
  [[ -z "${2:-}" || "$(stat -c %a "$1")" == "$2" ]] || die "$(display_path "$1") must have mode $2 (run: chmod $2 $(display_path "$1"))"
}
# _refuse MSG: a guard's ✗ line, exit 2 (nothing has run yet).
_refuse() { die "${G_FAIL} $1" 2; }
# _uid: the user id; a function so a test can stub it.
_uid() { id -u; }
# refuse_root: orrery never needs root (a root run would also leave root-owned state); need_lab calls it, scripts/check/* never does.
refuse_root() { [[ "$(_uid)" != 0 ]] || _refuse "orrery never needs root; run it as your user"; }
# need_secret_file PATH [HINT]: a secret file is a regular file (not a symlink), owned by you, with mode 600 or stricter. Never reads it.
need_secret_file() {
  local f="$1" p owner mode
  p="$(display_path "${f}")"
  [[ -e "${f}" || -L "${f}" ]] || _refuse "${p} is missing${2:+ ($2)}"
  [[ ! -L "${f}" ]] || _refuse "${p} is a symlink; point it at the real file"
  [[ -f "${f}" ]] || _refuse "${p} is not a regular file"
  read -r owner mode < <(stat -c '%u %a' -- "${f}")
  [[ "${owner}" == "${EUID}" ]] || _refuse "${p} is owned by another user (uid ${owner}); it must be yours"
  (((8#${mode} & 8#077) == 0)) || _refuse "${p} must have mode 600 (run: chmod 600 ${p})"
}
# _lab_nodes_off: "OFF TOTAL" (the orrery- VMs that are shut off, and all of them) read from libvirt as status.sh does, read-only; nothing
# and a failure when the environment is not local, libvirt is not there or answers no orrery- VM.
_lab_nodes_off() {
  local list
  [[ "${ORRERY_ENV}" == local && (-n "${ORRERY_VIRSH:-}" || -n "$(type -P virsh)") ]] || return 1
  list=$(run_read "${REPO_ROOT}/scripts/virt.sh" list --all 2>/dev/null) || return 1
  awk '$2 ~ /^orrery-/ { n++; if ($3 " " $4 == "shut off") off++ } END { if (!n) exit 1; print off + 0, n }' <<<"${list}"
}
# need_cluster [KUBECONFIG]: the API answers /readyz (a read, 10 s at most), with the environment's kubeconfig unless one is given.
# A local lab with VMs shut off says so and names make start.
need_cluster() {
  local kc="${1:-$(orrery_state_dir)/kubeconfig}"
  need_cmd kubectl
  local -a probe=(kubectl --kubeconfig "${kc}" --request-timeout=10s) # the 10 s probe, not the 30 s of use_kubeconfig
  run_read "${probe[@]}" get --raw /readyz >/dev/null 2>&1 && return 0
  local off total
  read -r off total < <(_lab_nodes_off) || off=0
  if [[ "${off:-0}" -gt 0 && "${off}" == "${total}" ]]; then
    _refuse "the lab is stopped (${off} of ${total} nodes shut off): run make start"
  elif [[ "${off:-0}" -gt 0 ]]; then
    _refuse "the Kubernetes API does not answer (${off} of ${total} nodes shut off): run make start"
  fi
  _refuse "the Kubernetes API does not answer (kubeconfig $(display_path "${kc}")); run make status"
}
# backup_read [FILE]: the owner's R2 file (default orrery_backup_s3_file: ORRERY_BACKUP_S3_FILE), checked with need_secret_file, into the array BK, read line by line as NAME=value
# (an optional pair of quotes around the value is dropped), never sourced, so nothing in it runs. Used by gitops.sh and etcd-offsite.sh.
declare -A BK=()
# _pairs_read FILE: FILE, checked with need_secret_file, into the array BK, read line by line as NAME=value (an optional pair of quotes around
# the value is dropped), never sourced, so nothing in it runs.
_pairs_read() {
  local line key val n=0 shown
  shown="$(display_path "$1")"
  need_secret_file "$1"
  declare -gA BK=() # nothing of a file read before may fill a gap in this one
  while IFS= read -r line || [[ -n "${line}" ]]; do
    n=$((n + 1))
    line="${line%$'\r'}"
    [[ "${line}" =~ ^[[:space:]]*(#.*)?$ ]] && continue
    [[ "${line}" =~ ^[[:space:]]*([A-Z0-9_]+)=(.*)$ ]] || die "${shown}, line ${n}, is neither a comment nor NAME=value (its content is not shown)"
    key="${BASH_REMATCH[1]}"
    val="${BASH_REMATCH[2]}"
    [[ "${val}" =~ ^\"(.*)\"$ || "${val}" =~ ^\'(.*)\'$ ]] && val="${BASH_REMATCH[1]}"
    BK["${key}"]="${val}"
  done <"$1"
}
backup_read() {
  local k file shown
  file="${1:-$(orrery_backup_s3_file)}"
  shown="$(display_path "${file}")"
  _pairs_read "${file}"
  k="${BK[S3_ENDPOINT]:-}"
  redaction::add "${k}" "${k#https://}" "${BK[S3_BUCKET]:-}" "${BK[S3_ACCESS_KEY_ID]:-}" "${BK[S3_SECRET_ACCESS_KEY]:-}"
  for k in S3_ENDPOINT S3_BUCKET S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY; do
    [[ -n "${BK[${k}]:-}" ]] || die "${shown} has no value for ${k}"
  done
  [[ "${BK[S3_ENDPOINT]}" == https://* ]] || die "S3_ENDPOINT in ${shown} must start with https:// (the value is not shown)"
}
# telegram_read: the alert bot's file (orrery_telegram_file), into BK like backup_read.
telegram_read() {
  local k file
  file="$(orrery_telegram_file)"
  _pairs_read "${file}"
  redaction::add "${BK[TELEGRAM_BOT_TOKEN]:-}" "${BK[TELEGRAM_CHAT_ID]:-}"
  for k in TELEGRAM_BOT_TOKEN TELEGRAM_CHAT_ID; do
    [[ -n "${BK[${k}]:-}" ]] || die "$(display_path "${file}") has no value for ${k}"
  done
}
# _prompt TEXT: a prompt (no newline). While the output is stamped (start_output) it goes to /dev/tty: the line filter holds back a partial line.
_prompt() {
  if [[ -n "${ORRERY_TS_ACTIVE:-}" ]] && { printf '%s' "$1" >/dev/tty; } 2>/dev/null; then return 0; fi
  printf '%s' "$1" >&2
}
# confirm PROMPT: type yes. ORRERY_YES=1 answers for you; with no terminal and no ORRERY_YES it refuses.
confirm() {
  local ans=''
  if is_on ORRERY_YES; then
    info "ORRERY_YES=1: confirmed: $1"
    return 0
  fi
  if ! [[ -t 0 ]] || ! _tty2; then die "$1 Refusing without a terminal: set ORRERY_YES=1 to confirm unattended." 2; fi
  _prompt "$(printf '%s%s%s Type yes to continue: ' "${C_BOLD}" "$1" "${C_OFF}")"
  IFS= read -r ans || ans=''
  [[ "${ans}" == yes ]] || die "not confirmed (the answer was not yes); nothing was changed"
}
# confirm_break_glass OP: the confirmation of a break-glass operation, OP being its name (etcd-recover, certs-rotate, ...;
# docs/operations/scripts.md, "Confirmations", lists them).
# ORRERY_YES=1 and -y do not answer it: only ORRERY_BREAK_GLASS=OP (exactly) or typing OP on a terminal. Otherwise ✗ naming the variable, exit 2.
confirm_break_glass() {
  local op="$1" ans=''
  if [[ "${ORRERY_BREAK_GLASS:-}" == "${op}" ]]; then
    info "ORRERY_BREAK_GLASS=${op}: confirmed"
    return 0
  fi
  if ! [[ -t 0 ]] || ! _tty2; then
    die "${G_FAIL} ${op} is a break-glass operation: ORRERY_YES=1 and -y do not answer it. Refusing without a terminal: set ORRERY_BREAK_GLASS=${op} to confirm unattended." 2
  fi
  _prompt "$(printf '%sBreak-glass: %s. Type %s to continue: %s' "${C_BOLD}" "${op}" "${op}" "${C_OFF}")"
  IFS= read -r ans || ans=''
  [[ "${ans}" == "${op}" ]] || die "not confirmed (the answer was not ${op}); nothing was changed"
}
# refuse_policy MSG: a policy refusal (the request is understood and the rules say no): ✗ MSG, the result line, exit 3.
refuse_policy() {
  fail "$1"
  (summary) || :
  _SUMMARIZED=1
  exit 3
}
# start_output: applies ORRERY_TS=1 (-t): from here on the terminal's lines carry the UTC time, for a script without a run log (run_log_start calls it
# first). Once per run: a child script of a stamping run inherits ORRERY_TS_ACTIVE and does not stamp again. The terminal stays the terminal for
# confirm and the log: ORRERY_TTY2 is exported before stderr becomes a pipe.
start_output() {
  is_on ORRERY_TS || return 0
  [[ -z "${ORRERY_TS_ACTIVE:-}" ]] || return 0
  ! _tty2 || export ORRERY_TTY2=1
  export ORRERY_TS_ACTIVE=1
  stamp_output
}
# stamp_output: from here on, prefix every line of stdout and stderr with the UTC time (HH:MM:SSZ). The script's exit status is
# unchanged (the filters are process substitutions; _stamp_finish, from the EXIT trap, waits for them). Not before a prompt: a partial line
# waits in the filter until its newline.
_STAMPED=0 _STAMP_OUT='' _STAMP_ERR='' _STAMP_PO='' _STAMP_PE=''
stamp_output() {
  [[ "${_STAMPED}" == 0 ]] || return 0
  _STAMPED=1
  exec {_STAMP_OUT}>&1 {_STAMP_ERR}>&2
  exec > >(_stamp_lines)
  _STAMP_PO=$!
  exec 2> >(_stamp_lines >&2)
  _STAMP_PE=$!
  _verbose_fd_refresh
}
# _stamp_finish: restore stdout and stderr, which closes the script's ends of the filters' pipes, then wait for both filters (_log_wait: at most
# 5 s each), so no line is lost or late once the script returns. Once only; a child script that did not stamp has no filters to wait for.
_stamp_finish() {
  [[ -n "${_STAMP_PO}" ]] || return 0
  local po="${_STAMP_PO}" pe="${_STAMP_PE}"
  _STAMP_PO='' _STAMP_PE=''
  exec 1>&"${_STAMP_OUT}" 2>&"${_STAMP_ERR}" {_STAMP_OUT}>&- {_STAMP_ERR}>&-
  _verbose_fd_refresh
  _log_wait "${po}"
  _log_wait "${pe}"
}
_stamp_lines() {
  local l
  while IFS= read -r l || [[ -n "${l}" ]]; do TZ=UTC printf '%(%H:%M:%SZ)T %s\n' -1 "${l}"; done
}
# display_path PATH: a path as a person reads it: repo-relative under the repository, ~/... under $HOME, otherwise unchanged.
display_path() {
  if [[ "$1" == "${REPO_ROOT}"/* ]]; then
    printf '%s\n' "${1#"${REPO_ROOT}"/}"
  elif [[ -n "${HOME:-}" && "$1" == "${HOME}"/* ]]; then
    printf '%s/%s\n' '~' "${1#"${HOME}"/}"
  else
    printf '%s\n' "$1"
  fi
}
# expand_home PATH: a leading ~/ is $HOME/ and a lone ~ is $HOME (zsh leaves the ~ in NAME=~/x, so a script gets it literally); ~user and any other path are unchanged.
# shellcheck disable=SC2088 # the literal ~ is what is matched
expand_home() {
  case "$1" in
    '~') printf '%s\n' "${HOME}" ;;
    '~/'*) printf '%s/%s\n' "${HOME}" "${1#'~/'}" ;;
    *) printf '%s\n' "$1" ;;
  esac
}
# need_lab [cluster]: a lab script needs the VMs, so it refuses in CI and when libvirt is not there. `cluster` skips the libvirt
# check (gitops talks to the cluster, not to libvirt). ORRERY_VIRSH set means a test double: nothing to look for. ORRERY_ENV=ovh has no
# libvirt either: it still refuses in CI.
need_lab() {
  if [[ (-n "${CI:-}" && "${CI}" != false) || "${GITHUB_ACTIONS:-}" == true ]]; then
    die "${_ME} is a lab script (it needs the VMs); it refuses to run in CI (CI is set)" 2
  fi
  refuse_root
  [[ "${1:-}" == cluster || "${ORRERY_ENV}" == ovh || -n "${ORRERY_VIRSH:-}" || -S /var/run/libvirt/libvirt-sock || -S /var/run/libvirt/virtqemud-sock ]] ||
    die "${_ME} is a lab script: qemu:///system is not reachable (is libvirt installed and running?)" 2
}

# --- cleanup and result ---------------------------------------------------------------------------------------------------
# cleanup_add PATH...: the EXIT trap removes each one, whatever the exit (after the exit hooks and the run log's closing).
cleanup_add() { _CLEAN+=("$@"); }
# cleanup_keep PATH...: exempt a path from the cleanup (a registered directory that holds it stays too): the state and the saved plan of an apply.
_KEEP=()
cleanup_keep() { _KEEP+=("$@"); }
# exit_hook_add CMD: run CMD (a function name or a command line) at every exit and on INT, TERM and HUP, in the order added, before the run log's
# closing line and the cleanup. It sees $? as the run's own status; its own status is dropped. Scripts use it instead of an EXIT trap (one library trap).
_EXIT_HOOKS=()
exit_hook_add() { _EXIT_HOOKS+=("$*"); }
# write_private FILE CMD...: CMD's stdout becomes FILE (mode 600), atomically: it goes to a temp file in FILE's directory and is renamed over
# FILE only when CMD succeeded (a pipeline counts as failed when any stage failed). On failure the temp file is removed, FILE stays as it was
# (or absent) and the return status is 1. CMD may be a function.
write_private() {
  local f="$1" t
  shift
  t=$(umask 077 && mktemp "${f}.XXXXXX") || return 1
  cleanup_add "${t}"
  if "$@" >"${t}"; then
    mv -f -- "${t}" "${f}"
  else
    rm -f -- "${t}"
    return 1
  fi
}

# pass TEXT / fail TEXT: one ✓ or ✗ line per thing compared; summary counts them (alert, below, does not).
pass() {
  _PASS=$((_PASS + 1))
  [[ "${quiet}" == 1 ]] || printf '%s%s%s %s\n' "${C_GRN}" "${G_OK}" "${C_OFF}" "$*" >&2
}
fail() {
  _FAIL=$((_FAIL + 1))
  if _gha; then printf '::error::%s\n' "$*" >&2; else printf '%s%s %s%s\n' "${C_RED}" "${G_FAIL}" "$*" "${C_OFF}" >&2; fi # under Actions the annotation is the line
}
# alert TEXT: one ⚠ line for a thing that needs a look but is not counted as a check (no prefix, like pass and fail).
alert() {
  printf '%s%s %s%s\n' "${C_YEL}" "${G_WARN}" "$*" "${C_OFF}" >&2
  ! _gha || printf '::warning::%s\n' "$*" >&2
}
_plural() { [[ "$1" == 1 ]] && printf 'check' || printf 'checks'; }
# summary [TEXT]: the result line with the time taken; exits 1 (_SUMMARY_FAIL_CODE, which only fail_usage sets) when a check failed. TEXT is the result when no check was counted.
summary() {
  local total=$((_PASS + _FAIL)) secs=$((SECONDS - _T0))
  _SUMMARIZED=1
  _step_table
  if [[ "${_FAIL}" -gt 0 ]]; then
    if [[ -n "${_SUMMARY_FAIL_CODE:-}" ]]; then # a refusal (fail_usage), not a failed check
      printf '%s%s refused (exit %s, %ss)%s\n' "${C_RED}" "${G_FAIL}" "${_SUMMARY_FAIL_CODE}" "${secs}" "${C_OFF}" >&2
    else
      printf '%s%s %s of %s %s failed%s (%ss)\n' "${C_RED}" "${G_FAIL}" "${_FAIL}" "${total}" "$(_plural "${total}")" "${C_OFF}" "${secs}" >&2
    fi
    _end_group
    exit "${_SUMMARY_FAIL_CODE:-1}"
  fi
  if [[ "${total}" -gt 0 ]]; then
    printf '%s%s %s %s passed%s (%ss)\n' "${C_GRN}" "${G_OK}" "${total}" "$(_plural "${total}")" "${C_OFF}" "${secs}" >&2
  else
    printf '%s%s %s%s (%ss)\n' "${C_GRN}" "${G_OK}" "${1:-done}" "${C_OFF}" "${secs}" >&2
  fi
  _end_group
}
# fail_usage MESSAGE [ENV]: a usage-class refusal (the wrong ORRERY_ENV, a root that does not belong): the ✗ line, with ENV the line naming the command
# to run in that environment, then `✗ refused (exit 2, Ns)`, exit 2.
fail_usage() {
  fail "$1"
  [[ -z "${2:-}" ]] || info "$(_rerun_hint "$2")"
  _SUMMARY_FAIL_CODE=2 summary
}
# data_script: for a script whose stdout is data or that is called in a loop (virt.sh): no banner and no result line.
data_script() {
  quiet=1
  _SUMMARIZED=1
}

# --- the run log ------------------------------------------------------------------------------------------------------------
# run_log_start TARGET: from here on stdout and stderr also go to a private log, $(orrery_state_dir)/logs/<UTC time>-<run id>-TARGET.log
# (mode 600, directory 700, the newest 30 kept), each line with a UTC time and masked like redaction::stream. Call it right after parse_args
# in a mutating target, never in a data_script. ORRERY_LOG_ENABLED=0 turns it off; a child script of a logging run writes into the same log.
# Plumbing, in the run's private directory (mktemp -d, mode 700, removed on exit): each stream goes through tee to a FIFO, a timestamp filter
# merges them line by line into a third FIFO and the logger (awk) masks and appends. The logger reads the values to mask from the
# registrations file of that directory (redaction::add and _redaction::api_set append to it while ORRERY_LOG_REGS is set), so a value
# registered after this call, or by a child, is masked too. The EXIT trap closes the streams, waits for the logger and removes the directory.
_LOG_PRESTAMPED=0 _LOG_DIR='' _LOG_FILE='' _LOG_OUT='' _LOG_ERR='' _LOG_LW='' _LOG_TO='' _LOG_TE='' _LOG_FO='' _LOG_FE='' _LOG_LG=''
run_log_start() {
  start_output
  { is_on ORRERY_LOG_ENABLED 1 && [[ -z "${ORRERY_LOG_ACTIVE:-}" ]]; } || return 0
  local d ldir f v fs n base ovh=0
  base="$(_log_base)"
  _log_sweep "${base}"
  ldir="$(orrery_state_dir)/logs"
  f="${ldir}/$(TZ=UTC printf '%(%Y%m%dT%H%M%SZ)T' -1)-${ORRERY_RUN_ID}-$1.log"
  if ! d=$(umask 077 && mkdir -p "${ldir}" && chmod 700 "${ldir}" && : >>"${f}" && mktemp -d "${base}/orrery-run.XXXXXX" 2>/dev/null); then
    warn "no run log: cannot write $(display_path "${ldir}")"
    return 0
  fi
  chmod 600 "${f}"
  printf '%s\n' "$$" >"${d}/pid" # the owner, for _log_sweep
  fs=("${ldir}"/*.log)
  n=${#fs[@]}
  [[ "${n}" -le 30 ]] || rm -f -- "${fs[@]:0:n-30}"
  mkfifo "${d}/log" "${d}/out" "${d}/err"
  (umask 077 && : >"${d}/regs")
  {
    for v in ${_REDACT[@]+"${_REDACT[@]}"}; do printf 'V%s\n' "${v}"; done
    [[ -z "${_REDACT_API}" ]] || printf 'A%s\n' "${_REDACT_API}"
  } >>"${d}/regs"
  _LOG_DIR="${d}" _LOG_FILE="${f}"
  _LOG_PRESTAMPED="${_STAMPED}" # 1: start_output stamped before the log, so the terminal's fds _log_finish restores stamp the closing line themselves
  export ORRERY_LOG_ACTIVE=1 ORRERY_LOG_REGS="${d}/regs"
  ! _tty2 || export ORRERY_TTY2=1
  [[ "${ORRERY_ENV}" != ovh ]] || ovh=1
  awk -v regs="${d}/regs" -v ovh="${ovh}" "${_REDACT_LOG_AWK}" <"${d}/log" >>"${f}" &
  _LOG_LG=$!
  exec {_LOG_LW}>"${d}/log" # the shell's own writer keeps the logger open until the closing line is written
  _stamp_lines <"${d}/out" >"${d}/log" {_LOG_LW}>&- &
  _LOG_FO=$!
  _stamp_lines <"${d}/err" >"${d}/log" {_LOG_LW}>&- &
  _LOG_FE=$!
  exec {_LOG_OUT}>&1 {_LOG_ERR}>&2
  exec 2> >(tee "${d}/err" >&2 {_LOG_LW}>&-)
  _LOG_TE=$!
  exec > >(tee "${d}/out" {_LOG_LW}>&-)
  _LOG_TO=$!
  _verbose_fd_refresh
}
# _log_base: where the private directory goes: XDG_RUNTIME_DIR (a user-only tmpfs, cleared at logout) when it is a real directory of this user
# with mode 700, else ${TMPDIR:-/tmp}.
_log_base() {
  local x="${XDG_RUNTIME_DIR:-}"
  if [[ -n "${x}" && -d "${x}" && ! -L "${x}" && -O "${x}" && "$(stat -c %a "${x}")" == 700 ]]; then printf '%s\n' "${x}"; else printf '%s\n' "${TMPDIR:-/tmp}"; fi
}
# _log_sweep BASE: remove the private directories of runs that were killed (SIGKILL skips every trap): owned by this user, not a symlink, with a
# pid file naming a process that is gone. A directory without a pid file, or with a live pid, is never touched.
_log_sweep() {
  local p pid
  for p in "$1"/orrery-run.*; do
    [[ -d "${p}" && ! -L "${p}" && -O "${p}" && -f "${p}/pid" ]] || continue
    pid=$(<"${p}/pid") || continue
    [[ "${pid}" =~ ^[0-9]+$ ]] || continue
    kill -0 "${pid}" 2>/dev/null || rm -rf -- "${p}"
  done
}
# _log_wait PID: wait for a log process to end, at most 5 s (a background process of the run can still hold a stream open); then stop it.
_log_wait() {
  local i
  [[ -n "$1" ]] || return 0
  for ((i = 0; i < 50; i++)); do
    kill -0 "$1" 2>/dev/null || break
    sleep 0.1
  done
  kill "$1" 2>/dev/null || true
  wait "$1" 2>/dev/null || true
}
# _log_finish: give the terminal back, let every filter drain, then the closing line (naming the log) goes to the terminal and, last, into the log.
_log_finish() {
  [[ -n "${_LOG_DIR}" ]] || return 0
  local d="${_LOG_DIR}" line
  _LOG_DIR=''
  [[ "${_LOG_PRESTAMPED}" == 1 ]] || _stamp_finish # stamping came after the log: its filters sit on top of the log's tees, so they end first
  exec 1>&"${_LOG_OUT}" 2>&"${_LOG_ERR}" {_LOG_OUT}>&- {_LOG_ERR}>&-
  _verbose_fd_refresh
  _log_wait "${_LOG_TO}"
  _log_wait "${_LOG_TE}"
  _log_wait "${_LOG_FO}"
  _log_wait "${_LOG_FE}"
  line="log: $(display_path "${_LOG_FILE}")"
  if [[ "${_STAMPED}" == 1 && "${_LOG_PRESTAMPED}" != 1 ]]; then # stamp_output came after the log: the restored terminal is not stamped, so stamp this line
    TZ=UTC printf '%(%H:%M:%SZ)T %s%s%s\n' -1 "${C_DIM}" "${line}" "${C_OFF}" >&2
  else
    printf '%s%s%s\n' "${C_DIM}" "${line}" "${C_OFF}" >&2
  fi
  TZ=UTC printf '%(%H:%M:%SZ)T %s\n' -1 "${line}" >&"${_LOG_LW}"
  exec {_LOG_LW}>&-
  _log_wait "${_LOG_LG}"
  rm -rf -- "${d}"
  unset ORRERY_LOG_ACTIVE ORRERY_LOG_REGS
}

# _on_err EXIT-CODE COMMAND: the ERR line names the first frame outside scripts/lib/ (file:line) and the failing command's text; a command run
# through `run` shows the wrapper's expanded argv (%q-quoted, masked like the ▶ line), never its source text "$@".
_on_err() {
  [[ "$1" != 141 ]] || return 0 # SIGPIPE: the reader (head) went away; not a failure to report
  local cmd i lib n="${#BASH_SOURCE[@]}" src
  lib="${REPO_ROOT}/scripts/lib"
  for ((i = 1; i < n; i++)); do
    src="${BASH_SOURCE[i]}"
    [[ "$(cd "$(dirname "${src}")" 2>/dev/null && pwd)" == "${lib}" ]] || break
  done
  [[ "${i}" -lt "${n}" ]] || i=1
  # shellcheck disable=SC2016 # the literal texts of run's and retry's return, as BASH_COMMAND holds them
  if [[ ("${FUNCNAME[1]:-}" == run || "${FUNCNAME[1]:-}" == run_read) && "$2" == '"$@"' ]]; then
    cmd=$(_redact_api "$(_quote_argv "${_RUN_ARGV[@]}")")
    cmd="${cmd% }"
  elif [[ "$2" == 'return "${retry_rc}"' ]]; then
    # the source line of the retry call (frame 1: the trap fires in the caller, after retry returned), unexpanded: no value in it
    cmd="$(sed -n "${BASH_LINENO[0]}p" "${BASH_SOURCE[1]}" 2>/dev/null)" || cmd=''
    cmd="${cmd#"${cmd%%[![:space:]]*}"}"
    [[ -n "${cmd}" ]] || cmd="retry (source line not found)"
  else
    cmd="$2"
  fi
  cmd=$(printf '%s' "${cmd}" | redaction::stream) || cmd='(not shown)'
  printf '%s: %s%s:%s: command failed (exit %s): %s%s\n' "${_ME}" "${C_RED}" "$(display_path "${BASH_SOURCE[i]}")" "${BASH_LINENO[i - 1]}" "$1" "${cmd}" "${C_OFF}" >&2
}
# _on_exit: the one EXIT trap. In this order: the exit hooks (each sees the run's status in $?), the closing line and the run log's flush, the
# cleanup registry. The status is the run's own, saved on entry; nothing here changes it. Signals are ignored meanwhile: it must finish.
_on_exit() {
  local rc=$? p k h keep
  local -a hooks
  trap - ERR
  trap '' INT TERM HUP
  set +e
  hooks=(${_EXIT_HOOKS[@]+"${_EXIT_HOOKS[@]}"})
  _EXIT_HOOKS=()
  for h in ${hooks[@]+"${hooks[@]}"}; do
    (exit "${rc}")
    eval "${h}" || true
  done
  if [[ "${rc}" -ne 0 && "${rc}" -ne 141 && "${_SUMMARIZED}" != 1 ]]; then
    _step_table
    printf '%s%s %s failed (exit %s, %ss)%s\n' "${C_RED}" "${G_FAIL}" "${_ME}" "${rc}" "$((SECONDS - _T0))" "${C_OFF}" >&2
  fi
  _end_group
  _log_finish || true
  _stamp_finish || true
  for p in ${_CLEAN[@]+"${_CLEAN[@]}"}; do
    [[ -n "${p}" && "${p}" != / ]] || continue
    keep=0
    for k in ${_KEEP[@]+"${_KEEP[@]}"}; do
      [[ "${k}" == "${p}" || "${k}" == "${p}"/* || "${p}" == "${k}"/* ]] && keep=1
    done
    [[ "${keep}" == 1 ]] || rm -rf -- "${p}"
  done
  return "${rc}"
}
# _on_signal NAME CODE: INT, TERM and HUP end the run with one line naming the signal and the shell convention's exit code (130, 143, 129);
# the EXIT trap (_on_exit) then runs the hooks, the run log's closing and the cleanup. A foreground child finishes first (bash defers the trap).
_on_signal() {
  _SUMMARIZED=1
  printf '%s%s %s stopped by SIG%s (exit %s, %ss)%s\n' "${C_RED}" "${G_FAIL}" "${_ME}" "$1" "$2" "$((SECONDS - _T0))" "${C_OFF}" >&2
  exit "$2"
}
trap '_on_err "$?" "$BASH_COMMAND"' ERR
trap _on_exit EXIT
trap '_on_signal INT 130' INT
trap '_on_signal TERM 143' TERM
trap '_on_signal HUP 129' HUP

# --- the run lock -----------------------------------------------------------------------------------------------------------
# env_lock TARGET: one mutating run per environment. Call it after run_log_start and run_banner (a refused run still shows its banner and leaves a
# log naming the holder). A non-blocking flock on $(orrery_state_dir)/.lock (mode 600); the holder writes "pid=N target=T run=ID started=UTC"
# into it. A second run refuses at once: ✗ naming the holder, exit 2. The descriptor is inherited on purpose: an orphaned child of a dead run
# keeps the lock while it may still write state, and the lock goes with the last process that holds it, SIGKILL included (the file is never
# deleted). A child script of the holder, in the same run, does not refuse: ORRERY_LOCK_HELD=<run id> is exported, like ORRERY_BANNER_SHOWN.
# DRY_RUN=1 changes nothing, so it takes no lock.
_LOCK_FD=''
env_lock() {
  [[ "${ORRERY_LOCK_HELD:-}" != "${ORRERY_RUN_ID}" ]] || return 0
  ! dry || return 0
  # A run that changes state on half the files can plan against an empty tfstate: only the move itself may run on a split state.
  [[ "${_STATE_SPLIT}" != 1 || "${_STATE_MOVE}" == 1 ]] || _refuse "the local state is split between ~/.local/state/orrery and ~/.local/state/orrery/local; make state-move finishes the move"
  command -v flock >/dev/null || die "flock not found; install util-linux (it ships flock)" 127
  local d f h='' pid='' hint=''
  d="$(orrery_state_dir)"
  f="${d}/.lock"
  (umask 077 && mkdir -p "${d}" && : >>"${f}" && chmod 600 "${f}") || die "cannot write the lock file $(display_path "${f}")" 2
  exec {_LOCK_FD}>>"${f}"
  if ! flock -n "${_LOCK_FD}"; then
    exec {_LOCK_FD}>&-
    IFS= read -r h <"${f}" || true
    h="${h//[^[:print:]]/}"
    if [[ -z "${h}" ]]; then
      h="details not written yet"
    elif [[ "${h}" =~ ^pid=([0-9]+)\  ]]; then
      pid="${BASH_REMATCH[1]}"
      kill -0 "${pid}" 2>/dev/null || hint="; if that pid is gone, a child of that run is still running: ps -eo pid,etime,args | grep -E 'tofu|talosctl|kubectl'"
    fi
    _refuse "another orrery run holds the $(orrery_env_label) lock: ${h} ($(display_path "${f}"))${hint}"
  fi
  printf 'pid=%s target=%s run=%s started=%s\n' "$$" "$1" "${ORRERY_RUN_ID}" "$(TZ=UTC printf '%(%Y-%m-%d %H:%M:%SZ)T' -1)" >"${f}"
  export ORRERY_LOCK_HELD="${ORRERY_RUN_ID}"
}

# --- libraries ------------------------------------------------------------------------------------------------------------
# use_lib NAME: source the library scripts/lib/NAME.sh (S04: the one way a script loads a library other than this one). One case per library, each with
# its literal shellcheck directive so the linter follows it. The library is sourced inside this function, so a top-level declare, typeset or local in it would make a local variable that vanishes on return (tests/use-lib.bats). An unknown name exits 2. Every file of scripts/lib/ other than common.sh has its case (tests/use-lib.bats).
use_lib() {
  case "${1:-}" in
    ovh-env)
      # shellcheck source=lib/ovh-env.sh disable=SC1091 # followed from scripts/, never from scripts/lib/ (a library as the root would cycle)
      source "${REPO_ROOT}/scripts/lib/ovh-env.sh"
      ;;
    post)
      # shellcheck source=lib/post.sh disable=SC1091 # followed from scripts/, never from scripts/lib/ (a library as the root would cycle)
      source "${REPO_ROOT}/scripts/lib/post.sh"
      ;;
    redaction)
      # shellcheck source=lib/redaction.sh disable=SC1091 # followed from scripts/, never from scripts/lib/ (a library as the root would cycle)
      source "${REPO_ROOT}/scripts/lib/redaction.sh"
      ;;
    rolling)
      # shellcheck source=lib/rolling.sh disable=SC1091 # followed from scripts/, never from scripts/lib/ (a library as the root would cycle)
      source "${REPO_ROOT}/scripts/lib/rolling.sh"
      ;;
    *) die "use_lib: unknown library: ${1:-(none)}" 2 ;;
  esac
}

# --- help and arguments ---------------------------------------------------------------------------------------------------
# help_common: the options, environment and exit codes every script shares; each usage() ends with it.
help_common() {
  cat <<'EOS'

Common options:
  -h, --help        print this help and exit 0
  -q, --quiet       print only failures and the result line
  -v, --verbose     also print each read command (the ▷ lines), masked; not with -q (ORRERY_VERBOSE=1)
  -n, --dry-run     the same as DRY_RUN=1
  -y, --yes         the same as ORRERY_YES=1: answers the confirmation; it never answers a break-glass operation
  -t, --timestamps  start every output line with the UTC time (ORRERY_TS=1)
Common environment:
  ORRERY_VERBOSE=1  the same as -v (V=1 make <target> or make <target> V=1)
  DRY_RUN=1    print each command that would change something (the ▶ lines) and run none of them
  NO_COLOR=1   no colour (colour only ever shows on a terminal)
Exit codes:
  0    success
  1    the operation or a check failed (or you did not confirm)
  2    misuse (unknown option or subcommand), or a guard or lab script refused to run (CI, root, no libvirt, an unsafe secret file, an API that does not answer, another run holds the lock, no terminal to confirm on, a break-glass operation without ORRERY_BREAK_GLASS)
  3    a policy refused the request (it is understood; the rules say no, for example an ovh-firewall plan that changes more than listeners)
  124  a wait ran out of time (the message names what it waited for), or retry gave up on its time limit
  127  a required tool is missing (make tools)
EOS
}
# usage_synopsis: the Usage: block of the script's own -h (from the line starting Usage: to the first blank line), so it never drifts from -h.
usage_synopsis() { usage | awk '/^Usage:/ { p = 1 } p && /^$/ { p = 0; done = 1 } p && !done'; }
# usage_error MSG: the message, the synopsis and a pointer to -h on stderr (never the whole help), exit 2.
usage_error() {
  err "$1"
  usage_synopsis >&2
  printf 'Run %s -h for the full help.\n' "$0" >&2
  _SUMMARIZED=1
  exit 2
}
# library_direct_run USAGE_FUNCTION "$@": what a library does when it is run instead of sourced (its usage function is <library>::usage,
# which parse_args and usage_error cannot call by name): -h/--help prints it and exits 0; anything else is a usage error, exit 2.
library_direct_run() {
  local usage_function=$1
  shift
  case "${1:-}" in
    -h | --help)
      "${usage_function}"
      _SUMMARIZED=1
      exit 0
      ;;
  esac
  err "this is a library: source it from a script"
  "${usage_function}" >&2
  _SUMMARIZED=1
  exit 2
}
# parse_args "$@": the leading -h/--help, -q/--quiet, -v/--verbose (ORRERY_VERBOSE=1), -n/--dry-run (DRY_RUN=1), -y/--yes (ORRERY_YES=1; it never answers a break-glass operation)
# and -t/--timestamps (ORRERY_TS=1), leading only: `script.sh sub -n` leaves -n to the script. Any other leading option goes to script_opt (if the script defines it:
# return 0 when it took the option), else it is a usage error. The rest is left in args: `set -- "${args[@]}"`.
args=()
argv=() # the script's own arguments as given, for run_banner
parse_args() {
  argv=("$@")
  local verbose_flag=0 quiet_flag=0
  while [[ $# -gt 0 ]]; do
    case $1 in
      -h | --help)
        usage
        _SUMMARIZED=1
        exit 0
        ;;
      -q | --quiet) quiet=1 quiet_flag=1 ;;
      -v | --verbose) export ORRERY_VERBOSE=1 verbose_flag=1 ;;
      -n | --dry-run) export DRY_RUN=1 ;;
      -y | --yes) export ORRERY_YES=1 ;;
      -t | --timestamps) export ORRERY_TS=1 ;; # only sets the variable: run_log_start or start_output applies it
      --)
        shift
        break
        ;;
      -*)
        if declare -F script_opt >/dev/null && script_opt "$1"; then :; else usage_error "unknown option: $1"; fi
        ;;
      *) break ;;
    esac
    shift
  done
  # -q and -v together are a usage error; -q with ORRERY_VERBOSE=1 from the environment (V=1 make <target>) wins: verbose is off for this run and its children.
  # (a data_script sets quiet itself, before this: only a -q on the command line counts)
  if [[ "${quiet_flag}" == 1 ]]; then
    [[ "${verbose_flag}" == 0 ]] || usage_error "-q and -v cannot be used together (-v prints more, -q less)"
    unset ORRERY_VERBOSE
  fi
  is_on ORRERY_VERBOSE || :
  _verbose_fd_refresh
  # shellcheck disable=SC2034 # read by the scripts, after parse_args
  args=("$@")
}

# --- renamed names (hardening task 10c): the old name keeps working, with one warning per run, until RENAMES_END ------------
# The Makefile sets the same date (tests/renames.bats checks that the two match). ORRERY_RENAMES_WARNED, exported, lists the old names already
# warned about as :NAME:, so a child script and a sub-make stay quiet.
readonly RENAMES_END=2027-01-15
# renamed_warn OLD NEW: the line "⚠ OLD is now NEW; OLD stops working on <date>", once per run. A parser calls it for a renamed option or
# sub-command (`--old) renamed_warn --old --new; ...`); env_rename calls it for a variable.
# A pipe filter (scripts/redact.sh) sets _renames_quiet before sourcing this file: the script it filters prints each ⚠ itself.
renamed_warn() {
  [[ -z "${_renames_quiet:-}" && "${ORRERY_RENAMES_WARNED:-}" != *":$1:"* ]] || return 0
  printf '%s: %s%s %s is now %s; %s stops working on %s%s\n' "${_ME}" "${C_YEL}" "${G_WARN}" "$1" "$2" "$1" "${RENAMES_END}" "${C_OFF}" >&2
  export ORRERY_RENAMES_WARNED="${ORRERY_RENAMES_WARNED:-}:$1:"
}
# env_rename OLD NEW: OLD set and NEW not -> export NEW with OLD's value, with the warning; both set to different values -> one ✗ line naming
# both, exit 2. Both set to the same value: only the warning. A third argument LABEL is the new name as the messages print it (an option's
# value is a script variable: `env_rename PROBE_HOST host --host`).
env_rename() {
  local old="$1" new="$2" label="${3:-$2}"
  [[ -n "${!old:-}" ]] || return 0
  if [[ -n "${!new:-}" && "${!new}" != "${!old}" ]]; then
    err "${G_FAIL} ${old} and ${label} are both set, to different values; set only ${label}"
    _SUMMARIZED=1
    exit 2
  fi
  renamed_warn "${old}" "${label}"
  export "${new}=${!old}"
  unset "${old}" # a child script that gets another value under the new name must not see the old one too
}

# --- environments: ORRERY_ENV is local (default) or ovh; the differences are named here, not branched on in the scripts -------
ORRERY_ENV="${ORRERY_ENV:-local}"
# laptop was the name of local until 2027-01-15: accepted, with the warning, and passed on as local.
if [[ "${ORRERY_ENV}" == laptop ]]; then
  renamed_warn ORRERY_ENV=laptop ORRERY_ENV=local
  export ORRERY_ENV=local
fi
# orrery_state_dir: ~/.local/state/orrery/<env>: kubeconfig, talosconfig, tfstate and saved plans. orrery_machines_root: the tofu root of the machines.
# orrery_hosts_file (the address plan) and orrery_nodes_file (the nodes) are repo-relative paths.
# orrery_endpoints_file: the API address, Talos ports and private MACs machines.sh writes (ovh; read by talos_endpoint, probe.sh, tofu.sh).
# orrery_machines_desc: what machines.sh down destroys, for a confirmation. orrery_env_label: local or ovh, for a banner.
# need_local [HINT]: a local-only script (it talks to libvirt) refuses ORRERY_ENV=ovh: ✗ and exit 2, before anything runs.
# orrery_secrets_bundle: the age-encrypted Talos secrets bundle of the environment's cluster ~/.config/orrery/<env>/talos-secrets.yaml.age; one path per cluster, so one never overwrites another.
# Until `make state-move` (scripts/state.sh) ran, local's files may still sit in the old places (the state at the root of ~/.local/state/orrery,
# the bundles as ~/.config/orrery/talos-secrets.yaml.age and talos-secrets-ovh.yaml.age): then the old place is used, with one warning per run.
# The files local's state had at the root of ~/.local/state/orrery before the per-environment layout (globs); scripts/state.sh moves exactly these,
# and .lock last. Anything else there (ovh/, what the owner put) is not local's.
LOCAL_STATE_ROOT_NAMES=(kubeconfig 'kubeconfig.*' talosconfig 'talosconfig.*' talos.tfstate 'talos.tfstate.*' machines.tfstate 'machines.tfstate.*' orrery-ca.crt logs host etcd drills)
_STATE_LEGACY=0 _BUNDLE_LEGACY=0 _STATE_SPLIT=0 _STATE_MOVE=0 # _STATE_MOVE: state.sh sets it (a move may run on a split state)
case "${ORRERY_ENV}" in
  local)
    orrery_state_dir() { if [[ "${_STATE_LEGACY}" == 1 ]]; then printf '%s\n' "${HOME}/.local/state/orrery"; else printf '%s\n' "${HOME}/.local/state/orrery/local"; fi; }
    orrery_machines_root() { printf 'machines\n'; }
    orrery_hosts_file() { printf 'network/hosts.json\n'; }
    orrery_nodes_file() { printf 'nodes.json\n'; }
    orrery_secrets_bundle() { if [[ "${_BUNDLE_LEGACY}" == 1 ]]; then printf '%s\n' "${HOME}/.config/orrery/talos-secrets.yaml.age"; else printf '%s\n' "${HOME}/.config/orrery/local/talos-secrets.yaml.age"; fi; }
    orrery_machines_desc() { printf 'the libvirt VMs, their disks and the network\n'; }
    orrery_env_label() { printf 'local\n'; }
    ;;
  ovh)
    orrery_state_dir() { printf '%s\n' "${HOME}/.local/state/orrery/ovh"; }
    orrery_machines_root() { printf 'ovh\n'; }
    orrery_hosts_file() { printf 'network/hosts.ovh.json\n'; }
    orrery_nodes_file() { printf 'nodes.ovh.json\n'; }
    orrery_secrets_bundle() { if [[ "${_BUNDLE_LEGACY}" == 1 ]]; then printf '%s\n' "${HOME}/.config/orrery/talos-secrets-ovh.yaml.age"; else printf '%s\n' "${HOME}/.config/orrery/ovh/talos-secrets.yaml.age"; fi; }
    orrery_machines_desc() { printf 'the OVHcloud servers, their data volumes, the load balancer, the router and the network\n'; }
    orrery_env_label() { printf 'ovh\n'; }
    ;;
  *)
    fail "ORRERY_ENV must be local or ovh, got: ${ORRERY_ENV}"
    _SUMMARIZED=1
    exit 2
    ;;
esac
# orrery_state_root: the folder that holds every environment's state directory (and, until make state-move, local's files). orrery_config_dir: the
# owner's folder (credentials, keys, passphrase) and the per-environment bundle folders. orrery_bundle_in ENV: ENV's bundle in its folder;
# orrery_legacy_bundle ENV: where it was before them.
orrery_state_root() { printf '%s\n' "${HOME}/.local/state/orrery"; }
orrery_config_dir() { printf '%s\n' "${HOME}/.config/orrery"; }
# The kept, age-encrypted copy of OpenBao's unseal key (scripts/openbao-key.sh), one for each environment.
orrery_openbao_key_file() { printf '%s/%s/openbao-unseal.key.age\n' "$(orrery_config_dir)" "${ORRERY_ENV}"; }
# The kept, age-encrypted copy of OpenBao's recovery key (scripts/openbao.sh recovery-keygen), beside it.
orrery_openbao_recovery_file() { printf '%s/%s/openbao-recovery.key.age\n' "$(orrery_config_dir)" "${ORRERY_ENV}"; }
# The owner's bucket files of OpenBao's snapshots: the upload key, which `gitops.sh up` puts into the cluster, and the read-only one.
orrery_openbao_snapshot_s3_file() { printf '%s\n' "${ORRERY_OPENBAO_SNAPSHOT_S3_FILE:-$(orrery_config_dir)/openbao-snapshot-s3.env}"; }
orrery_openbao_restore_s3_file() { printf '%s\n' "${ORRERY_OPENBAO_RESTORE_S3_FILE:-$(orrery_config_dir)/openbao-restore-s3.env}"; }
# The root CA of scripts/openbao-ca.sh: the age-encrypted key, and the public certificate beside it.
orrery_openbao_ca_key_file() { printf '%s/%s/openbao-ca-root.key.age\n' "$(orrery_config_dir)" "${ORRERY_ENV}"; }
orrery_openbao_ca_cert_file() { printf '%s/%s/openbao-ca-root.crt\n' "$(orrery_config_dir)" "${ORRERY_ENV}"; }
# orrery_openbao_ca_half: when only one of those two files exists, what to do about it, on stdout; status 1 when both or none do.
orrery_openbao_ca_half() {
  local cert key have missing
  cert="$(orrery_openbao_ca_cert_file)" key="$(orrery_openbao_ca_key_file)"
  if [[ -e "${cert}" && ! -e "${key}" ]]; then
    have=${cert} missing=${key}
  elif [[ ! -e "${cert}" && -e "${key}" ]]; then
    have=${key} missing=${cert}
  else
    return 1
  fi
  printf 'put back your copy of %s; if there never was one, a create was cut off and nothing was signed: move %s away and run make openbao-ca-keygen again\n' \
    "$(display_path "${missing}")" "$(display_path "${have}")"
}
# The SHA-256 of the canary value of the restore rehearsal (scripts/openbao-rehearsal.sh canary).
orrery_openbao_canary_file() { printf '%s/openbao-canary.sha256\n' "$(orrery_state_dir)"; }
orrery_bundle_in() { printf '%s/%s/talos-secrets.yaml.age\n' "$(orrery_config_dir)" "$1"; }
orrery_legacy_bundle() { if [[ "$1" == local ]]; then printf '%s\n' "${HOME}/.config/orrery/talos-secrets.yaml.age"; else printf '%s\n' "${HOME}/.config/orrery/talos-secrets-$1.yaml.age"; fi; }
# _layout_check: the per-environment layout, or the old place when the files are still there, with one ⚠ per run (a function that prints cannot
# remember it: orrery_state_dir runs in $(...)), so it is decided once, here, when the library is sourced.
_layout_check() {
  local root g old
  [[ -n "${HOME:-}" ]] || return 0 # no home (a bare environment): the new layout, nothing to look for
  root="$(orrery_state_root)"
  if [[ "${ORRERY_ENV}" == local && ! -d "${root}/local" ]]; then
    for g in "${LOCAL_STATE_ROOT_NAMES[@]}" .lock; do
      compgen -G "${root}/${g}" >/dev/null || continue
      _STATE_LEGACY=1
      _layout_warn state-layout "the local state is still in ~/.local/state/orrery; make state-move moves it to ~/.local/state/orrery/local"
      break
    done
  fi
  if [[ "${ORRERY_ENV}" == local && -d "${root}/local" ]]; then # a move that stopped half way: some of local's files in local/, the rest at the root
    for g in "${LOCAL_STATE_ROOT_NAMES[@]}"; do
      compgen -G "${root}/${g}" >/dev/null || continue
      _STATE_SPLIT=1
      _layout_warn state-split "the local state is split between ~/.local/state/orrery and ~/.local/state/orrery/local; make state-move finishes the move"
      break
    done
  fi
  old="$(orrery_legacy_bundle "${ORRERY_ENV}")"
  if [[ ! -e "$(orrery_bundle_in "${ORRERY_ENV}")" && -e "${old}" ]]; then
    _BUNDLE_LEGACY=1
    _layout_warn bundle-layout "the ${ORRERY_ENV} Talos secrets bundle is still ~/.config/orrery/${old##*/}; make state-move moves it to ~/.config/orrery/${ORRERY_ENV}/talos-secrets.yaml.age"
  fi
}
# _layout_warn KEY TEXT: a ⚠ line once per run (the marker is shared with renamed_warn, so a child script stays quiet).
_layout_warn() {
  [[ -z "${_renames_quiet:-}" && "${ORRERY_RENAMES_WARNED:-}" != *":$1:"* ]] || return 0
  printf '%s: %s%s %s%s\n' "${_ME}" "${C_YEL}" "${G_WARN}" "$2" "${C_OFF}" >&2
  export ORRERY_RENAMES_WARNED="${ORRERY_RENAMES_WARNED:-}:$1:"
}
_layout_check
# orrery_tmpdir VAR: a private directory (mode 700) in $XDG_RUNTIME_DIR, else in the state directory; its path goes into VAR (not stdout: the
# cleanup is registered in this shell), and the exit path removes it.
orrery_tmpdir() {
  local tmpdir_base tmpdir_made # not `d` or `base`: the caller names the variable, and a local of that name would shadow it
  tmpdir_base="${XDG_RUNTIME_DIR:-$(orrery_state_dir)}"
  tmpdir_made=$(umask 077 && mkdir -p "${tmpdir_base}" && mktemp -d "${tmpdir_base}/orrery-XXXXXX") || die "cannot make a private directory in $(display_path "${tmpdir_base}")" 2
  cleanup_add "${tmpdir_made}"
  printf -v "$1" '%s' "${tmpdir_made}"
}
# make_private_dir [BASE]: a new directory, mode 700, under BASE (default: $XDG_RUNTIME_DIR, else $TMPDIR, else /tmp); its path on stdout. The umask
# is set in a subshell only (S52: no global umask). The caller registers the removal (cleanup_add). A directory that can hold a large file passes
# its own BASE (the S52 comment at the call says why): $XDG_RUNTIME_DIR is a small tmpfs.
make_private_dir() {
  local base="${1:-${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}}"
  (umask 077 && mktemp -d "${base}/orrery-XXXXXX") || die "cannot make a private directory in $(display_path "${base}")" 2
}
orrery_endpoints_file() { printf '%s/endpoints.json\n' "$(orrery_state_dir)"; }
# The owner's three credential files, each with its override (the tests and other paths): the OVHcloud OpenStack credentials, the owner file
# (OWNER_CIDRS) and the R2 file, and the Telegram bot's file. One place, so scripts/redact.sh loads exactly what the other scripts load.
orrery_ovh_openstack_env_file() { printf '%s\n' "${ORRERY_OVH_OPENSTACK_ENV_FILE:-${HOME}/.config/orrery/ovh-openstack.env}"; }
orrery_ovh_owner_file() { printf '%s\n' "${ORRERY_OVH_ENV_FILE:-${HOME}/.config/orrery/ovh.env}"; }
orrery_backup_s3_file() { printf '%s\n' "${ORRERY_BACKUP_S3_FILE:-${HOME}/.config/orrery/backup-s3.env}"; }
orrery_telegram_file() { printf '%s\n' "${ORRERY_TELEGRAM_FILE:-${HOME}/.config/orrery/telegram.env}"; }
# renamed in task 10c: the old names work until RENAMES_END, with a ⚠
env_rename ORRERY_OVH_OPENSTACK_ENV ORRERY_OVH_OPENSTACK_ENV_FILE
env_rename ORRERY_OVH_ENV ORRERY_OVH_ENV_FILE
env_rename ORRERY_LOG ORRERY_LOG_ENABLED
need_local() {
  local hint="${1:-}"
  [[ "${ORRERY_ENV}" != ovh ]] && return 0
  fail "${_ME} works on the local environment only"
  [[ -z "${hint}" ]] || info "${hint}"
  info "$(_rerun_hint local)"
  _SUMMARIZED=1
  exit 2
}
# The nodes file: ORRERY_NODES_FILE (make up NODES_FILE=<file>; the old ORRERY_NODES and NODES= still work until RENAMES_END) or the environment's
# (nodes.json for local). NODES_FILE is the path in use, set here from orrery_nodes_file and the variable, never read from the environment.
# NODES_VAR hands a given file to tofu as -var nodes_file=<abs path>.
env_rename ORRERY_NODES ORRERY_NODES_FILE
[[ -z "${ORRERY_NODES_FILE:-}" || "${ORRERY_NODES_FILE}" == /* ]] || ORRERY_NODES_FILE="${PWD}/${ORRERY_NODES_FILE}"
# shellcheck disable=SC2034 # read by the scripts that source this file
NODES_FILE="${ORRERY_NODES_FILE:-${REPO_ROOT}/$(orrery_nodes_file)}"
# shellcheck disable=SC2034 # an array cannot be exported; machines.sh and cluster.sh read it
if [[ -n "${ORRERY_NODES_FILE:-}" ]]; then NODES_VAR=(-var "nodes_file=${ORRERY_NODES_FILE}"); else NODES_VAR=(); fi
# HOSTS_FILE: the address plan of the environment (an absolute path).
# shellcheck disable=SC2034 # read by the scripts that source this file
HOSTS_FILE="${REPO_ROOT}/$(orrery_hosts_file)"

# talos_endpoint IP: where talosctl connects for the node at IP: `ep=$(talos_endpoint "${ip}")`, then `--nodes "${ip}" --endpoints "${ep}"`.
# local: the IP. ovh: the nodes have no public address, so the load balancer's Talos listener of that node, <api_address>:<talos_port>
# (endpoints.json, written by machines.sh). Assign it first (a die inside an argument's $(...) would not stop the command).
# No message shows endpoints.json or the address.
talos_endpoint() {
  local ip="$1" f name port api
  if [[ "${ORRERY_ENV}" != ovh ]]; then
    printf '%s\n' "${ip}"
    return 0
  fi
  f="$(orrery_endpoints_file)"
  [[ -f "${f}" ]] || die "$(display_path "${f}") is missing: run ORRERY_ENV=ovh make machines-up first"
  name=$(jq -r --arg ip "${ip}" '.[] | select(.ip == $ip) | .name' "${HOSTS_FILE}" | head -n 1)
  [[ -n "${name}" ]] || die "${ip} is not a node of ${HOSTS_FILE}"
  api=$(jq -r '.api_address // empty' "${f}")
  port=$(jq -r --arg n "${name}" '.nodes[$n].talos_port // empty' "${f}")
  _redaction::api_set "${api}"
  [[ -n "${api}" && -n "${port}" ]] || die "$(display_path "${f}") has no api_address or no talos_port for ${name}: run ORRERY_ENV=ovh make machines-up first"
  printf '%s:%s\n' "${api}" "${port}"
}

# Run directly, this file is only a library.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  usage() {
    cat <<'EOS'
Usage: source scripts/lib/common.sh

The shared library of every orrery script: strict mode, logging (info ok warn err die), banner and step, run and DRY_RUN,
need_cmd, need_file, confirm, need_lab, need_local, cleanup_add, pass, fail and summary. Source it; it does nothing when run.
See docs/operations/scripts.md.
EOS
    help_common
  }
  parse_args "$@"
  usage_error "this is a library: source it from a script"
fi
