#!/bin/bash
# virsh wrapper: fixed URI qemu:///system, and mutating subcommands only on orrery- objects.
# Exit 2 on a refusal.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
source "$here/lib.sh"

uri=qemu:///system
unset LIBVIRT_DEFAULT_URI
refuse() { printf 'virt.sh: %s\n' "$*" >&2; exit 2; }

args=()
while [ $# -gt 0 ]; do
  case $1 in
    -c | --connect)
      [ "${2:-}" = "$uri" ] || refuse "only $uri is allowed"
      shift 2 ;;
    -c* | --connect=*)
      [ "${1#-c}" = "$uri" ] || [ "${1#--connect=}" = "$uri" ] || refuse "only $uri is allowed"
      shift ;;
    *) args+=("$1"); shift ;;
  esac
done

sub=""
idx=0
for i in "${!args[@]}"; do
  case ${args[$i]} in -*) ;; *) sub=${args[$i]}; idx=$i; break ;; esac
done

case $sub in
  start | shutdown | destroy | reboot | undefine | net-start | net-destroy | net-undefine | \
    pool-destroy | pool-delete | pool-undefine | vol-delete)
    n=0
    for a in "${args[@]:$((idx + 1))}"; do
      case $a in -*) continue ;; esac
      n=$((n + 1))
      case $a in orrery-*) ;; *) refuse "'$a' is not an orrery- object" ;; esac
    done
    [ "$n" -gt 0 ] || refuse "$sub needs an orrery- object (not an orrery- object given)"
    ;;
esac

with_libvirt_group "${ORRERY_VIRSH:-virsh}" -c "$uri" "${args[@]}"
