#!/bin/bash
# Stop every node in nodes.json, workers first and then the control plane: graceful shutdown (the libvirt
# guest-agent path), then a forced power-off after the timeout.
# Why workers first: stopped together, the workers cannot drain against a control plane that is going down,
# and the whole stop took about 62 s; in order it takes 27 to 59 s (workers about 10 s, control plane 16 to 50 s). A node in Talos
# maintenance mode also shuts down gracefully (4 s for all three, through ACPI).
# Within a group the shutdown calls run in parallel and the group's deadline starts before them, so a slow
# call (a node with no guest agent) cannot delay it.
# ORRERY_STOP_TIMEOUT (seconds per group, default 120), ORRERY_STOP_POLL (seconds, default 2).
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
timeout=${ORRERY_STOP_TIMEOUT:-120}
poll=${ORRERY_STOP_POLL:-2}
case $timeout in '' | *[!0-9]* | 0) printf 'stop: ORRERY_STOP_TIMEOUT must be a positive integer, got %q\n' "$timeout" >&2; exit 1 ;; esac

state() { "$here/virt.sh" domstate "$1"; }
# One group per line: control plane names are printed last.
groups=$(python3 -I -c '
import json, sys
n = json.load(open(sys.argv[1]))
print(*[k for k, v in n.items() if v["role"] != "controlplane"])
print(*[k for k, v in n.items() if v["role"] == "controlplane"])' "$here/../nodes.json")

rc=0
stop_group() {
  local n running=() deadline=$((SECONDS + timeout))
  for n in "$@"; do
    if [ "$(state "$n")" = running ]; then
      "$here/virt.sh" shutdown "$n" || true &
      running+=("$n")
    else
      printf 'stop: %s is already off\n' "$n"
    fi
  done
  for n in "${running[@]}"; do
    while [ "$(state "$n")" = running ] && [ "$SECONDS" -lt "$deadline" ]; do sleep "$poll"; done
    if [ "$(state "$n")" = running ]; then
      printf '%s did not shut down in %ss; forcing power off (the node did not respond to a graceful shutdown)\n' "$n" "$timeout" >&2
      "$here/virt.sh" destroy "$n"
    fi
    if [ "$(state "$n")" = running ]; then rc=1; else printf 'stop: %s is off\n' "$n"; fi
  done
}

while IFS= read -r line; do
  # shellcheck disable=SC2086 # the names have no spaces
  [ -z "$line" ] || stop_group $line
done <<< "$groups"
wait
exit $rc
