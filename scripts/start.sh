#!/bin/bash
# Start the nodes in nodes.json that are not running. The preflight runs only if one needs starting, and sizes memory for those nodes.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
nodes=$(python3 -I -c 'import json,sys; print(*json.load(open(sys.argv[1])))' "$here/../nodes.json")

todo=()
for n in $nodes; do
  if [ "$("$here/virt.sh" domstate "$n")" = running ]; then
    printf 'start: %s is already running\n' "$n"
  else
    todo+=("$n")
  fi
done
[ "${#todo[@]}" -gt 0 ] || exit 0

"${ORRERY_PREFLIGHT:-$here/preflight.sh}" "${todo[@]}" || exit $?
for n in "${todo[@]}"; do "$here/virt.sh" start "$n"; done
