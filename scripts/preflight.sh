#!/bin/bash
# preflight.sh [NODE...]: memory, network range and libvirt access. Exit 0, or 1 with one line per failure.
# The memory floor is 4 GiB plus the memory_mib of the named nodes (all of nodes.json when none are named),
# rounded up to whole GiB. ORRERY_MIN_FREE_GIB, when set, overrides it.
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
if [ -n "${ORRERY_MIN_FREE_GIB:-}" ]; then
  min=$ORRERY_MIN_FREE_GIB
else
  min=$(python3 -I -c '
import json, sys
n = json.load(open(sys.argv[1]))
names = sys.argv[2:] or list(n)
mib = 4096 + sum(n[k]["memory_mib"] for k in names)
print(-(-mib // 1024))' "$here/../nodes.json" "$@") || min=22
fi
fail=0
bad() { printf 'preflight: %s\n' "$*"; fail=1; }

case $min in '' | *[!0-9]* | 0) bad "ORRERY_MIN_FREE_GIB must be a positive integer, got '$min'"; min=22 ;; esac

kb=$(awk '/^MemAvailable:/ {print $2}' "${ORRERY_MEMINFO:-/proc/meminfo}")
if [ -z "$kb" ] || [ $((kb / 1048576)) -lt "$min" ]; then
  bad "MemAvailable is $(( ${kb:-0} / 1048576 )) GiB, need at least $min GiB (ORRERY_MIN_FREE_GIB)"
fi

if routes=$(ip -o route show 2>/dev/null); then
  if conflicts=$(printf '%s\n' "$routes" | python3 -I -c '
import ipaddress, re, sys
net = ipaddress.ip_network("10.231.0.0/24")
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
    if dest.prefixlen >= 24 and dest.overlaps(net) and dev != "orrery-br0":
        print(f"{dest} via {dev}")
'); then
    [ -z "$conflicts" ] || bad "10.231.0.0/24 is already routed: $conflicts (expected only orrery-br0)"
  else
    bad "route check failed: python3 could not parse the routes"
  fi
else
  bad "route check failed: 'ip -o route show' returned an error"
fi

"$here/virt.sh" list --all >/dev/null 2>&1 || bad "no libvirt access: 'virt.sh list --all' failed at qemu:///system"

exit "$fail"
