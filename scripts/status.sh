#!/bin/bash
# What orrery has in libvirt: domains, then leftovers (networks, pools, volumes, the -data volumes included).
# Volumes are listed from orrery-pool directly: a volume can outlive its pool's listing, and a missing pool
# is the clean case. --check exits 1 when anything is left; without it the exit is always 0.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
find_orrery() { { "$here/virt.sh" "$@" 2> /dev/null || true; } | grep orrery- || true; }

dom=$(find_orrery list --all)
if [ -n "$dom" ]; then printf '%s\n' "$dom"; else echo 'no orrery- domains'; fi

left=0
report() { # KIND TEXT
  [ -z "$2" ] && return 0
  while IFS= read -r l; do printf 'leftover %s: %s\n' "$1" "$l"; done <<< "$2"
  left=1
}
report network "$(find_orrery net-list --all)"
report pool "$(find_orrery pool-list --all)"
report volume "$(find_orrery vol-list --pool=orrery-pool)"
[ -n "$dom" ] && left=1
[ "$left" -eq 0 ] && [ -z "$dom" ] && echo 'no orrery- leftovers'
[ "${1:-}" != --check ] || exit "$left"
exit 0
