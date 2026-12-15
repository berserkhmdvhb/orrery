#!/usr/bin/env bash
# Moves local's state and the Talos secrets bundles to the per-environment layout (docs/operations/operate.md, "Move to the per-environment layout").
# It takes no run log: the log would sit in the logs/ directory it is moving. It never reads a file's contents (they hold secrets): names only.
# Usage: scripts/state.sh [-q] move
# Environment: none of its own (DRY_RUN and NO_COLOR are shared)
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS'
state.sh: move local's state and the Talos secrets bundles to the per-environment layout.

Usage: scripts/state.sh [-q] move
       scripts/state.sh -h

move   move what the local environment owns at the root of ~/.local/state/orrery (kubeconfig, talosconfig, the tofu states, orrery-ca.crt, logs/,
       host/, etcd/, drills/ and their backups) into ~/.local/state/orrery/local, and each Talos secrets bundle (and its .prev) into
       ~/.config/orrery/<env>/talos-secrets.yaml.age (local and ovh), the directories with mode 700. It takes the local run lock, prints each
       move before it runs it, removes the old .lock last, and leaves ovh/ and anything it does not own, naming them. It refuses (exit 2)
       when a name it would move is already in ~/.local/state/orrery/local, or a bundle already exists in its new place, and while another run holds
       the local or the ovh lock. Nothing is overwritten. A move that stopped half way is finished by running it again; when nothing is left it
       says so. It never reads a file's contents. DRY_RUN=1 prints the moves and runs none.

Examples:
  DRY_RUN=1 make state-move
  make state-move
EOS
  help_common
}
parse_args "$@"
set -- "${args[@]}"
case "${1:-}" in
  move) [[ $# -eq 1 ]] || usage_error "move takes no argument" ;;
  '') usage_error "a subcommand is required" ;;
  *) usage_error "unknown subcommand: $1" ;;
esac
need_local "state.sh move moves the local state and both bundles; run it without ORRERY_ENV=ovh"

run_banner "state move"
banner "state move" "local's state and the Talos secrets bundles to the per-environment layout"
_STATE_MOVE=1 # a split state (an earlier move that stopped) is what this script finishes
env_lock state-move

root="$(orrery_state_root)"
conf="$(orrery_config_dir)"
dest="${root}/local"
# The bundles of ovh move too, so no ovh run may be going: a second, non-blocking lock on ovh's, held to the end (a dry run takes none).
if [[ -d "${root}/ovh" ]] && ! dry; then
  (umask 077 && : >>"${root}/ovh/.lock")
  exec {ovh_fd}>>"${root}/ovh/.lock"
  if ! flock -n "${ovh_fd}"; then
    IFS= read -r h <"${root}/ovh/.lock" || true
    h="${h//[^[:print:]]/}"
    _refuse "another orrery run holds the ovh lock: ${h:-details not written yet} ($(display_path "${root}/ovh/.lock")); nothing was moved"
  fi
fi
shopt -s nullglob dotglob
clash=() # names that are at the root and already in local/
moves=() # SOURCE DESTINATION pairs
owned=() # the names at the root that are local's
for g in "${LOCAL_STATE_ROOT_NAMES[@]}"; do
  # shellcheck disable=SC2086 # the glob in ${g} is meant to expand
  for p in "${root}"/${g}; do
    [[ -e "${p}" || -L "${p}" ]] || continue # a name without a wildcard stays in the list when the file is not there
    owned+=("${p##*/}")
    moves+=("${p}" "${dest}/${p##*/}")
    if [[ -e "${dest}/${p##*/}" || -L "${dest}/${p##*/}" ]]; then clash+=("${p##*/}"); fi
  done
done
declare -A bundle_dirs=()
for e in local ovh; do
  old="$(orrery_legacy_bundle "${e}")"
  for suffix in '' .prev; do
    [[ -e "${old}${suffix}" || -L "${old}${suffix}" ]] || continue
    new="$(orrery_bundle_in "${e}")${suffix}"
    [[ ! -e "${new}" && ! -L "${new}" ]] || _refuse "$(display_path "${new}") exists already; $(display_path "${old}${suffix}") is not moved (nothing was moved)"
    bundle_dirs["${conf}/${e}"]=1
    moves+=("${old}${suffix}" "${new}")
  done
done

if [[ "${#moves[@]}" -eq 0 ]]; then
  summary "nothing to move: the state is in $(display_path "${dest}") and the bundles in $(display_path "${conf}")/<env>"
  exit 0
fi
if [[ "${#clash[@]}" -gt 0 ]]; then
  _refuse "these names are in both $(display_path "${root}") and $(display_path "${dest}"): ${clash[*]}; nothing was moved. Move or remove one of each, then run it again"
fi

left=()
for p in "${root}"/*; do
  n="${p##*/}"
  if [[ "${n}" != local && "${n}" != .lock && " ${owned[*]-} " != *" ${n} "* ]]; then left+=("${n}"); fi
done

run install -d -m 700 "${dest}"
for d in "${!bundle_dirs[@]}"; do run install -d -m 700 "${d}"; done
for ((i = 0; i < ${#moves[@]}; i += 2)); do run mv -- "${moves[i]}" "${moves[i + 1]}"; done
[[ ! -e "${root}/.lock" ]] || run rm -f -- "${root}/.lock"
if [[ "${#left[@]}" -gt 0 ]]; then info "left in $(display_path "${root}"), not local's: ${left[*]}"; fi
if dry; then
  summary "dry run: $((${#moves[@]} / 2)) moves printed, none run"
else
  summary "moved $((${#moves[@]} / 2)) entries (state to $(display_path "${dest}"), bundles to $(display_path "${conf}")/<env>)"
fi
