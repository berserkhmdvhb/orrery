#!/usr/bin/env bash
# What orrery has in libvirt: domains, then leftovers (networks, pools, volumes, the -data volumes included).
# Volumes are listed only when orrery-pool exists (a missing pool is the clean case). A virsh error is a failure.
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

CHECK=0
script_opt() {
  case $1 in
    --check) CHECK=1 ;;
    *) return 1 ;;
  esac
}
usage() {
  cat <<'EOS'
status.sh: what orrery has in libvirt: the domains, then the leftovers (networks, pools, volumes, the -data volumes included).

Usage: scripts/status.sh [--check] [-q]
       scripts/status.sh -h

Volumes are listed when orrery-pool exists; a missing pool is the clean case. If libvirt cannot be listed (unreachable,
or list, net-list or pool-list fails) it prints a failure and exits 1, with or without --check.
Without --check the exit is otherwise 0 (it only reports). With --check it exits 1 when anything is left: the test that
`make down` really cleaned up.

Options:
  --check   exit 1 when a domain or a leftover exists
Examples:
  make status
  scripts/status.sh --check
EOS
  help_common
}
parse_args "$@"
[ ${#ARGS[@]} -eq 0 ] || usage_error "no arguments expected, got: ${ARGS[*]}"
require_laptop "on ovh, use make ovh-check"
require_lab

run_banner "status"
banner "status" "orrery- domains and leftovers in libvirt"
broken=0 dom='' net='' pool='' vol=''
# find_orrery VAR VIRSH-ARGS...: VAR gets the orrery- lines; a virsh error is a ✗ (once), never a clean answer.
find_orrery() {
  local var=$1 out
  shift
  printf -v "${var}" ''
  [ "${broken}" -eq 0 ] || return 0
  if out=$("${here}/virt.sh" "$@" 2>/dev/null); then
    printf -v "${var}" '%s' "$(printf '%s\n' "${out}" | grep orrery- || true)"
  else
    broken=1
    fail "libvirt could not be listed (virsh $*)"
  fi
}

find_orrery dom list --all
find_orrery net net-list --all
find_orrery pool pool-list --all
if awk '$1=="orrery-pool"{f=1} END{exit !f}' <<<"${pool}"; then find_orrery vol vol-list --pool=orrery-pool; fi

if [ -n "${dom}" ]; then printf '%s\n' "${dom}"; elif [ "${broken}" -eq 0 ]; then pass 'no orrery- domains'; fi
left=0
report() { # KIND TEXT
  [ -z "$2" ] && return 0
  while IFS= read -r l; do warn "leftover $1: ${l}"; done <<<"$2"
  left=1
}
report network "${net}"
report pool "${pool}"
report volume "${vol}"
[ -z "${dom}" ] || left=1
if [ "${broken}" -eq 1 ]; then
  :
elif [ "${left}" -eq 0 ]; then
  pass 'no orrery- leftovers'
elif [ "${CHECK}" -eq 1 ]; then
  fail 'orrery- domains or leftovers remain (see above)'
fi
summary 'reported (use --check to fail when anything is left)'
