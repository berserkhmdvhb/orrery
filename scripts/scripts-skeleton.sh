#!/usr/bin/env bash
# S01 (the shebang above) and S02 (this header: purpose, usage, variables, exit codes).
# scripts-skeleton.sh: the template of an orrery script. Copy it, rename it by NAMING.md (an area word first), delete what you do not need.
# It writes one line to a file in the environment's state directory and reads it back: harmless, and every convention shows once.
# Usage: scripts/scripts-skeleton.sh [-q] [-v] [-n] [-y] [-t]
# Environment: ORRERY_ENV (local, the default, or ovh), DRY_RUN=1 (print the ▶ line, run nothing), NO_COLOR
# Exit codes: 0 done, 1 the post-check failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
# S03: strict mode
set -Eeuo pipefail
# S04: the library, sourced from the script's own directory (the directive lets shellcheck follow it); another library is loaded with
# use_lib NAME (use_lib post), never with a source line
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

# S10: -h prints usage on stdout and exits 0; usage ends with help_common (the shared options, environment and exit codes)
usage() {
  cat <<'EOS'
scripts-skeleton.sh: the template of an orrery script; it writes one line to a file in the state directory and reads it back.

Usage: scripts/scripts-skeleton.sh [-q] [-v] [-n] [-y] [-t]
       scripts/scripts-skeleton.sh -h

Environment:
  ORRERY_ENV   local (the default) or ovh: picks the state directory
Examples:
  DRY_RUN=1 scripts/scripts-skeleton.sh
EOS
  help_common # S11: the shared flags, environment and exit codes
}
# S11: the shared flags (-h, -q, -v, -n, -y, -t) are parsed by parse_args and described by help_common above; a script's own options go to script_opt; anything left over is misuse (exit 2)
parse_args "$@"
[ ${#args[@]} -eq 0 ] || usage_error "no arguments expected, got: ${args[*]}"

# S61: the post-check reads the outcome back, not the exit code, and prints one ✓ or ✗
# (a library post-check is post::<name> in scripts/lib/post.sh; a script's own function is snake_case, N5.2)
post_skeleton_file() {
  local got want
  # S21: a glyph comes from a printer (pass, fail, ok, warn), never as a literal character
  # S53, S54: a network read goes through retry, for example: retry --attempts 3 --timeout 30 --label "the nodes" -- kubectl ... get nodes
  got=$(cat "${1}") || got=""
  want=$(<"${2}")
  if [[ "${got}" == "${want}" ]]; then pass "$(display_path "${1}") holds what the run wrote"; else fail "$(display_path "${1}") does not hold what the run wrote"; fi
}

# S30: the guards come first, before anything changes: need_cmd for every tool
need_cmd cat
# S33: root refusal, for a script that touches machines, clusters or cloud accounts
refuse_root
# S35: need_local for a local-only script (one environment's inputs); S60: need_lab for a script that needs the VMs (pre-checks before a change)
# S24: the run banner, once, after the arguments are checked
run_banner "skeleton"
# S46: the run lock, for a script that changes state (it does nothing under DRY_RUN)
env_lock scripts-skeleton
# S35: a per-environment path comes only from a common.sh function, never spelled out
file="$(orrery_state_dir)/skeleton.txt"
text="hello from the skeleton"
# S52: a scratch directory is private (mode 700) and removed at exit; here it holds the text the post-check compares against
tmp=$(make_private_dir)
cleanup_add "${tmp}"
printf '%s\n' "${text}" >"${tmp}/expected"
# C07: a script that works in one environment only refuses the other with fail_usage MESSAGE ENV (need_local does it for ORRERY_ENV=local):
# a usage-class refusal, exit 2, naming the command to run. This script works in both, so it has none.
# S26: a step names a stage; the table at the end lists each with its duration
step "write the file"
# S25, S43: the action goes through run, which prints the ▶ line and runs nothing under DRY_RUN
run write_private "${file}" printf '%s\n' "${text}"
# S71: a read whose output can hold secrets goes through redaction::run, as in tofu.sh (here a harmless read)
dry || redaction::run cat "${file}"
# S61, S26: the post-check reads the outcome back (not under DRY_RUN, which changed nothing), and summary ends the run
dry || post_skeleton_file "${file}" "${tmp}/expected"
summary "nothing changed (DRY_RUN)"
