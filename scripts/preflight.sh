#!/bin/bash
# Preflight: memory, network range and libvirt access. Exit 0, or 1 with one line per failure.
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
min=${ORRERY_MIN_FREE_GIB:-22}
fail=0
bad() { printf 'preflight: %s\n' "$*"; fail=1; }

kb=$(awk '/^MemAvailable:/ {print $2}' "${ORRERY_MEMINFO:-/proc/meminfo}")
if [ -z "$kb" ] || [ $((kb / 1048576)) -lt "$min" ]; then
  bad "MemAvailable is $(( ${kb:-0} / 1048576 )) GiB, need at least $min GiB (ORRERY_MIN_FREE_GIB)"
fi

conflicts=$(ip -o route show 2>/dev/null | python3 -I -c '
import ipaddress, re, sys
net = ipaddress.ip_network("10.231.0.0/24")
for line in sys.stdin:
    f = line.split()
    if not f or f[0] == "default":
        continue
    try:
        dest = ipaddress.ip_network(f[0], strict=False)
    except ValueError:
        continue
    m = re.search(r"\bdev (\S+)", line)
    dev = m.group(1) if m else "?"
    if dest.overlaps(net) and dev != "orrery-br0":
        print(f"{dest} via {dev}")
')
[ -z "$conflicts" ] || bad "10.231.0.0/24 is already routed: $conflicts (expected only orrery-br0)"

"$here/virt.sh" list --all >/dev/null 2>&1 || bad "no libvirt access: 'virt.sh list --all' failed at qemu:///system"

exit "$fail"
