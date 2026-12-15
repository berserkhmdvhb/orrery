#!/usr/bin/env bash
# Stop every node in nodes.json, workers first and then the control plane: graceful shutdown (the libvirt
# guest-agent path), then a forced power-off after the timeout.
# Why workers first: stopped together, the workers cannot drain against a control plane that is going down,
# and the whole stop took about 62 s; in order it takes 27 to 59 s (workers about 10 s, control plane 16 to 50 s). A node in Talos
# maintenance mode also shuts down gracefully (4 s for all three, through ACPI).
# Within a group the shutdown calls run in parallel and the group's deadline starts before them, so a slow
# call (a node with no guest agent) cannot delay it.
# Usage: scripts/stop.sh [-q]
# Environment: ORRERY_STOP_TIMEOUT_SECONDS, ORRERY_STOP_POLL_SECONDS
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOS'
stop.sh: stop every node VM, workers first and then the control plane (a lab script: it needs libvirt and refuses to run in CI).

Usage: scripts/stop.sh [-q]
       scripts/stop.sh -h

Graceful shutdown (the libvirt guest-agent path), then a forced power-off after the timeout. Workers first: stopped together,
they cannot drain against a control plane that is going down. Within a group the shutdown calls run in parallel and the group's
deadline starts before them. A graceful stop needs no confirmation; a forced power-off asks you to type yes first (it can lose unsynced etcd and Longhorn writes).

Environment:
  ORRERY_STOP_TIMEOUT_SECONDS  seconds per group before the forced power-off (default 120)
  ORRERY_STOP_POLL_SECONDS     seconds between state checks (default 2)
  ORRERY_YES=1         answer the confirmation of a forced power-off
Examples:
  make stop
  ORRERY_STOP_TIMEOUT_SECONDS=60 scripts/stop.sh
EOS
  help_common
}
parse_args "$@"
# renamed in task 10c: the old name works until RENAMES_END, with a ⚠
env_rename ORRERY_STOP_TIMEOUT ORRERY_STOP_TIMEOUT_SECONDS
[ ${#args[@]} -eq 0 ] || usage_error "no arguments expected, got: ${args[*]}"
need_local
need_lab
need_cmd python3

timeout=${ORRERY_STOP_TIMEOUT_SECONDS:-120}
poll=${ORRERY_STOP_POLL_SECONDS:-2}
case ${timeout} in '' | *[!0-9]* | 0) die "ORRERY_STOP_TIMEOUT_SECONDS must be a positive integer, got $(printf '%q' "${timeout}")" ;; esac

run_banner "stop"
banner "stop" "node VMs, workers first"
# 0 when the node is running. An undefined domain ("failed to get domain") is off; any other domstate error stops the script.
errf=$(mktemp)
cleanup_add "${errf}"
is_running() {
  local out
  out=$("${here}/virt.sh" domstate "$1" 2>"${errf}") || case $(<"${errf}") in
    *"failed to get domain"*) return 1 ;;
    *)
      fail "${1}: virsh domstate failed: $(<"${errf}")"
      exit 1
      ;;
  esac
  [ "${out}" = running ]
}
# One group per line: control plane names are printed last.
groups=$(python3 -I -c '
import json, sys
n = json.load(open(sys.argv[1]))
print(*[k for k, v in n.items() if v["role"] != "controlplane"])
print(*[k for k, v in n.items() if v["role"] == "controlplane"])' "${NODES_FILE}")

rc=0
stopped=0
stop_group() {
  local n running=() deadline=$((SECONDS + timeout))
  for n in "$@"; do
    if is_running "${n}"; then
      run "${here}/virt.sh" shutdown "${n}" || true &
      running+=("${n}")
    else
      ok "${n} is already off"
    fi
  done
  local stuck=()
  for n in "${running[@]}"; do
    while is_running "${n}" && [ "${SECONDS}" -lt "${deadline}" ]; do sleep "${poll}"; done
    if is_running "${n}"; then
      warn "${n} did not shut down in ${timeout}s; forcing power off (the node did not respond to a graceful shutdown)"
      stuck+=("${n}")
    fi
  done
  if [ "${#stuck[@]}" -gt 0 ]; then
    confirm "A forced power-off of ${stuck[*]} loses what the guests have not synced to disk (etcd and Longhorn writes)."
    for n in "${stuck[@]}"; do run "${here}/virt.sh" destroy "${n}"; done
  fi
  for n in "${running[@]}"; do
    if is_running "${n}"; then
      rc=1
      err "${n} is still running"
    else
      ok "${n} is off"
      stopped=$((stopped + 1))
    fi
  done
}

while IFS= read -r line; do
  # shellcheck disable=SC2086 # the names have no spaces
  [ -z "${line}" ] || stop_group ${line}
done <<<"${groups}"
wait
[ "${rc}" -eq 0 ] || exit "${rc}"
summary "every node is off"
