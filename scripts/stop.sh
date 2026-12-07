#!/bin/bash
# Stop every node in nodes.json: graceful shutdown, then a forced power-off after the timeout.
# ORRERY_STOP_TIMEOUT (seconds, default 60), ORRERY_STOP_POLL (seconds, default 2).
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
timeout=${ORRERY_STOP_TIMEOUT:-60}
poll=${ORRERY_STOP_POLL:-2}
case $timeout in '' | *[!0-9]* | 0) printf 'stop: ORRERY_STOP_TIMEOUT must be a positive integer, got %q\n' "$timeout" >&2; exit 1 ;; esac

state() { "$here/virt.sh" domstate "$1"; }
nodes=$(python3 -I -c 'import json,sys; print(*json.load(open(sys.argv[1])))' "$here/../nodes.json")

rc=0
running=()
for n in $nodes; do
  if [ "$(state "$n")" = running ]; then
    "$here/virt.sh" shutdown "$n"
    running+=("$n")
  else
    printf 'stop: %s is already off\n' "$n"
  fi
done

deadline=$((SECONDS + timeout))
for n in "${running[@]}"; do
  while [ "$(state "$n")" = running ] && [ "$SECONDS" -lt "$deadline" ]; do sleep "$poll"; done
  if [ "$(state "$n")" = running ]; then
    printf '%s did not shut down in %ss; forcing power off (Talos in maintenance mode ignores ACPI)\n' "$n" "$timeout" >&2
    "$here/virt.sh" destroy "$n"
  fi
  if [ "$(state "$n")" = running ]; then rc=1; else printf 'stop: %s is off\n' "$n"; fi
done
exit $rc
