#!/bin/bash
# Preflight: memory, network range and libvirt access. Exit 0, or 1 with one line per failure.
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
min=${ORRERY_MIN_FREE_GIB:-22}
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
