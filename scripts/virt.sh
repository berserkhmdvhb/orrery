#!/usr/bin/env bash
# virsh wrapper: fixed URI qemu:///system. Exit 2 on a refusal. Its output is virsh's, and other scripts call it in loops,
# so it prints no banner and no result line.
# Usage: scripts/virt.sh [-c qemu:///system] SUBCOMMAND [ARGS...]
# Environment: ORRERY_VIRSH
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
# stdout: data
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
data_script

usage() {
  cat <<'EOS'
virt.sh: virsh with a fixed URI (qemu:///system) and a guard on what it may touch.

Usage: scripts/virt.sh [-c qemu:///system] SUBCOMMAND [ARGS...]
       scripts/virt.sh -h

Read-only subcommands are allowed on any object:
  list net-list pool-list vol-list dominfo domstate domifaddr dumpxml net-info
  net-dumpxml net-dhcp-leases pool-info vol-info version uri hostname nodeinfo
Every other subcommand needs at least one object, and every non-option argument after it must start with "orrery-".
Options that take a value must be written --opt=value: a separate value word counts as an object and is refused.
Only -c/--connect qemu:///system may precede the subcommand; no subcommand (bare virsh opens a shell) and any ";" or newline
in an argument are refused (exit 2). It goes through `sg libvirt -c` when the session is not in the libvirt group.

Environment:
  ORRERY_VIRSH   the virsh binary (default: virsh; the tests set a stub)
Examples:
  scripts/virt.sh list --all
  scripts/virt.sh shutdown orrery-cp1
EOS
  help_common
}

# standard S11: a virsh wrapper; only -c is allowed before the subcommand
case "${1:-}" in -h | --help)
  usage
  exit 0
  ;;
esac

uri=qemu:///system
unset LIBVIRT_DEFAULT_URI
need_local

for a in "$@"; do
  case ${a} in *';'* | *$'\n'*) die "';' or newline in an argument is not allowed" 2 ;; esac
done

while [ $# -gt 0 ]; do
  case $1 in
    -c | --connect)
      [ "${2:-}" = "${uri}" ] || die "only ${uri} is allowed" 2
      shift 2
      ;;
    -c* | --connect=*)
      [ "${1#-c}" = "${uri}" ] || [ "${1#--connect=}" = "${uri}" ] || die "only ${uri} is allowed" 2
      shift
      ;;
    -*) usage_error "option '$1' is not allowed before the subcommand" ;;
    *) break ;;
  esac
done

[ $# -gt 0 ] || usage_error "a subcommand is required"
sub=$1
[[ ${sub} =~ ^[a-z][a-z-]*$ ]] || die "bad subcommand '${sub}'" 2

case ${sub} in
  list | net-list | pool-list | vol-list | dominfo | domstate | domifaddr | dumpxml | net-info | \
    net-dumpxml | net-dhcp-leases | pool-info | vol-info | version | uri | hostname | nodeinfo) ;;
  *)
    n=0
    for a in "${@:2}"; do
      case ${a} in -*) continue ;; esac
      n=$((n + 1))
      case ${a} in orrery-*) ;; *) die "'${a}' is not an orrery- object" 2 ;; esac
    done
    [ "${n}" -gt 0 ] || die "${sub} needs an orrery- object (not an orrery- object given)" 2
    ;;
esac

with_libvirt_group "${ORRERY_VIRSH:-virsh}" -c "${uri}" "$@"
