#!/bin/bash
# virsh wrapper: fixed URI qemu:///system. Exit 2 on a refusal.
# Read-only subcommands are allowed on any object:
#   list net-list pool-list vol-list dominfo domstate domifaddr dumpxml net-info
#   net-dumpxml net-dhcp-leases pool-info vol-info version uri hostname nodeinfo
# Every other subcommand needs at least one object, and every non-option
# argument after it must start with "orrery-".
# Options that take a value must be written --opt=value: a separate value word counts as an object and is refused.
# Only -c/--connect qemu:///system may precede the subcommand; no subcommand
# (bare virsh opens a shell) and any ";" or newline in an argument are refused.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
source "$here/lib.sh"

uri=qemu:///system
unset LIBVIRT_DEFAULT_URI
refuse() { printf 'virt.sh: %s\n' "$*" >&2; exit 2; }

for a in "$@"; do
  case $a in *';'* | *$'\n'*) refuse "';' or newline in an argument is not allowed" ;; esac
done

while [ $# -gt 0 ]; do
  case $1 in
    -c | --connect)
      [ "${2:-}" = "$uri" ] || refuse "only $uri is allowed"
      shift 2 ;;
    -c* | --connect=*)
      [ "${1#-c}" = "$uri" ] || [ "${1#--connect=}" = "$uri" ] || refuse "only $uri is allowed"
      shift ;;
    -*) refuse "option '$1' is not allowed before the subcommand" ;;
    *) break ;;
  esac
done

[ $# -gt 0 ] || refuse "a subcommand is required"
sub=$1
[[ $sub =~ ^[a-z][a-z-]*$ ]] || refuse "bad subcommand '$sub'"

case $sub in
  list | net-list | pool-list | vol-list | dominfo | domstate | domifaddr | dumpxml | net-info | \
    net-dumpxml | net-dhcp-leases | pool-info | vol-info | version | uri | hostname | nodeinfo) ;;
  *)
    n=0
    for a in "${@:2}"; do
      case $a in -*) continue ;; esac
      n=$((n + 1))
      case $a in orrery-*) ;; *) refuse "'$a' is not an orrery- object" ;; esac
    done
    [ "$n" -gt 0 ] || refuse "$sub needs an orrery- object (not an orrery- object given)"
    ;;
esac

with_libvirt_group "${ORRERY_VIRSH:-virsh}" -c "$uri" "$@"
