#!/usr/bin/env bash
# Start the nodes in nodes.json that are not running. The preflight runs only if one needs starting, and sizes memory for those nodes.
# Usage: scripts/start.sh [-q]
# Environment: ORRERY_PREFLIGHT_FILE
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOS'
start.sh: start the node VMs that are not running (a lab script: it needs libvirt and refuses to run in CI).

Usage: scripts/start.sh [-q]
       scripts/start.sh -h

Reads the nodes from nodes.json. A node already running is left alone. If any node needs starting, the preflight runs first,
sized for those nodes, and a failing preflight stops the start with its exit code. Then each node is started.

Environment:
  ORRERY_PREFLIGHT_FILE  the preflight script (default: scripts/preflight.sh; the tests set a stub)
Examples:
  make start
  DRY_RUN=1 scripts/start.sh
EOS
  help_common
}
parse_args "$@"
[ ${#args[@]} -eq 0 ] || usage_error "no arguments expected, got: ${args[*]}"
need_local
need_lab
need_cmd python3

run_banner "start"
banner "start" "node VMs"
nodes=$(python3 -I -c 'import json,sys; print(*json.load(open(sys.argv[1])))' "${NODES_FILE}")

todo=()
errf=$(mktemp)
cleanup_add "${errf}"
for n in ${nodes}; do
  state=0
  out=$("${here}/virt.sh" domstate "${n}" 2>"${errf}") || state=$?
  # An undefined domain ("failed to get domain") is not running; any other domstate error is fatal.
  if [ "${state}" -ne 0 ]; then
    case $(<"${errf}") in
      *"failed to get domain"*) out=off ;;
      *)
        fail "${n}: virsh domstate failed: $(<"${errf}")"
        exit 1
        ;;
    esac
  fi
  if [ "${out}" = running ]; then
    ok "${n} is already running"
  else
    todo+=("${n}")
  fi
done
[ "${#todo[@]}" -gt 0 ] || {
  summary "every node is running"
  exit 0
}

step "preflight for ${todo[*]}"
"${ORRERY_PREFLIGHT_FILE:-${here}/preflight.sh}" "${todo[@]}" || exit $?
step "starting ${todo[*]}"
for n in "${todo[@]}"; do run "${here}/virt.sh" start "${n}"; done
summary "started ${#todo[@]} node(s)"
