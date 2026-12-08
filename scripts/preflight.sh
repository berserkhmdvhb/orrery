#!/usr/bin/env bash
# preflight.sh [NODE...]: memory, network range and libvirt access.
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOS'
preflight.sh: is this machine ready to start the VMs? Memory, the network range and libvirt access.

Usage: scripts/preflight.sh [-q] [NODE...]
       scripts/preflight.sh -h

NODE names come from nodes.json; the memory floor is 4 GiB plus the memory_mib of the named nodes (all of nodes.json when none
are named), rounded up to whole GiB. Each check prints a ✓ or ✗ line; the exit is 0, or 1 when any check failed.

Environment:
  ORRERY_MIN_FREE_GIB  overrides the memory floor (a positive integer)
  ORRERY_MEMINFO       the meminfo file to read (tests; default /proc/meminfo)
Examples:
  scripts/preflight.sh
  scripts/preflight.sh orrery-w1
EOS
  help_common
}
parse_args "$@"
set -- "${ARGS[@]}"
need_cmd python3 awk

banner "preflight" "memory, network range, libvirt access"
if [ -n "${ORRERY_MIN_FREE_GIB:-}" ]; then
  min=${ORRERY_MIN_FREE_GIB}
else
  min=$(python3 -I -c '
import json, sys
n = json.load(open(sys.argv[1]))
names = sys.argv[2:] or list(n)
mib = 4096 + sum(n[k]["memory_mib"] for k in names)
print(-(-mib // 1024))' "${here}/../nodes.json" "$@") || min=22
fi

case ${min} in '' | *[!0-9]* | 0)
  fail "ORRERY_MIN_FREE_GIB must be a positive integer, got '${min}'"
  min=22
  ;;
esac

kb=$(awk '/^MemAvailable:/ {print $2}' "${ORRERY_MEMINFO:-/proc/meminfo}") || kb=''
if [ -z "${kb}" ] || [ $((kb / 1048576)) -lt "${min}" ]; then
  fail "MemAvailable is $((${kb:-0} / 1048576)) GiB, need at least ${min} GiB (ORRERY_MIN_FREE_GIB)"
else
  pass "MemAvailable is $((kb / 1048576)) GiB, at least ${min} GiB"
fi

if routes=$(ip -o route show 2>/dev/null); then
  if conflicts=$(printf '%s\n' "${routes}" | python3 -I -c '
import ipaddress, re, sys
net = ipaddress.ip_network("10.231.0.0/16")
for line in sys.stdin:
    f = line.split()
    if f and f[0] in ("blackhole", "unreachable", "prohibit", "throw", "local"):
        f = f[1:]
    if not f or f[0] == "default":
        continue
    try:
        dest = ipaddress.ip_network(f[0], strict=False)
    except ValueError:
        continue
    m = re.search(r"\bdev (\S+)", line)
    dev = m.group(1) if m else "none"
    if dest.prefixlen >= 16 and dest.overlaps(net) and dev != "orrery-br0":
        print(f"{dest} via {dev}")
'); then
    if [ -z "${conflicts}" ]; then
      pass "10.231.0.0/16 is routed by nothing but orrery-br0"
    else
      fail "10.231.0.0/16 is already routed: ${conflicts} (expected only orrery-br0)"
    fi
  else
    fail "route check failed: python3 could not parse the routes"
  fi
else
  fail "route check failed: 'ip -o route show' returned an error"
fi

if "${here}/virt.sh" list --all >/dev/null 2>&1; then
  pass "libvirt answers at qemu:///system"
else
  fail "no libvirt access: 'virt.sh list --all' failed at qemu:///system"
fi

summary
