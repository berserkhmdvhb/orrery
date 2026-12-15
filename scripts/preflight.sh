#!/usr/bin/env bash
# preflight.sh [NODE...]: memory, network range and libvirt access.
# Usage: scripts/preflight.sh [-q] [NODE...]
# Environment: ORRERY_MIN_FREE_GIB, ORRERY_MEMINFO_FILE, ORRERY_NODES_FILE
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOS'
preflight.sh: is this machine ready to start the VMs? Memory, the network range and libvirt access.

Usage: scripts/preflight.sh [-q] [NODE...]
       scripts/preflight.sh -h

NODE names come from the nodes file; the memory floor is 4 GiB plus the memory_mib of the named nodes, rounded up to whole GiB.
With no NODE named, those are the nodes of the file that are not already running orrery- VMs (nothing running: all of them; adding
one node to a running cluster: that node). Each check prints a ✓ or ✗ line; the exit is 0, or 1 when any check failed.

Environment:
  ORRERY_MIN_FREE_GIB  overrides the memory floor (a positive integer)
  ORRERY_MEMINFO_FILE       the meminfo file to read (tests; default /proc/meminfo)
  ORRERY_NODES_FILE    the nodes file (make up NODES_FILE=<file>; default nodes.json)
Examples:
  scripts/preflight.sh
  scripts/preflight.sh orrery-cp2
EOS
  help_common
}
parse_args "$@"
set -- "${args[@]}"
need_cmd python3 awk

banner "preflight" "memory, network range, libvirt access"
if [ -n "${ORRERY_MIN_FREE_GIB:-}" ]; then
  min=${ORRERY_MIN_FREE_GIB}
else
  if [ $# -eq 0 ]; then
    # Nothing named: the nodes of the file that are not running yet. A libvirt that does not answer counts as not running.
    while IFS= read -r n; do
      [ "$("${here}/virt.sh" domstate "${n}" 2>/dev/null || true)" = running ] || set -- "$@" "${n}"
    done < <(python3 -I -c 'import json, sys; print(*json.load(open(sys.argv[1])), sep="\n")' "${NODES_FILE}")
  fi
  min=$(python3 -I -c '
import json, sys
n = json.load(open(sys.argv[1]))
mib = 4096 + sum(n[k]["memory_mib"] for k in sys.argv[2:])
print(-(-mib // 1024))' "${NODES_FILE}" "$@") || min=34
fi

case ${min} in '' | *[!0-9]* | 0)
  fail "ORRERY_MIN_FREE_GIB must be a positive integer, got '${min}'"
  min=34
  ;;
esac

kb=$(awk '/^MemAvailable:/ {print $2}' "${ORRERY_MEMINFO_FILE:-/proc/meminfo}") || kb=''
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
