#!/usr/bin/env bash
# What orrery has in libvirt: domains, then leftovers (networks, pools, volumes, the -data volumes included).
# Volumes are listed from orrery-pool directly: a volume can outlive its pool's listing, and a missing pool
# is the clean case.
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

Volumes are listed from orrery-pool directly: a volume can outlive its pool's listing, and a missing pool is the clean case.
Without --check the exit is always 0 (it only reports). With --check it exits 1 when anything is left: the test that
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
require_lab

banner "status" "orrery- domains and leftovers in libvirt"
find_orrery() { { "${here}/virt.sh" "$@" 2>/dev/null || true; } | grep orrery- || true; }

dom=$(find_orrery list --all)
if [ -n "${dom}" ]; then printf '%s\n' "${dom}"; else pass 'no orrery- domains'; fi

left=0
report() { # KIND TEXT
  [ -z "$2" ] && return 0
  while IFS= read -r l; do warn "leftover $1: ${l}"; done <<<"$2"
  left=1
}
report network "$(find_orrery net-list --all)"
report pool "$(find_orrery pool-list --all)"
report volume "$(find_orrery vol-list --pool=orrery-pool)"
[ -z "${dom}" ] || left=1
if [ "${left}" -eq 0 ]; then
  pass 'no orrery- leftovers'
elif [ "${CHECK}" -eq 1 ]; then
  fail 'orrery- domains or leftovers remain (see above)'
fi
summary 'reported (use --check to fail when anything is left)'
