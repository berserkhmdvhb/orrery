#!/usr/bin/env bash
# Tear the lab down: the cluster state, then the machines. Asks once.
# Usage: scripts/down.sh [-q]
# Environment: none of its own (DRY_RUN and NO_COLOR are shared)
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOS'
down.sh: tear the lab down: `cluster.sh down`, then `machines.sh down` (a lab script: it needs libvirt (local) or the OVHcloud credentials (ovh), and refuses to run in CI).

Usage: scripts/down.sh [-q]
       scripts/down.sh -h

Asks you to type yes once (ORRERY_YES=1 answers for an unattended run), then runs both. It does not remove what gitops-up put
in the cluster: run `make gitops-down` first so the Longhorn volumes are deleted in order. Each destroy runs from a saved plan after a line per change; tofu never asks.
DRY_RUN=1 prints the commands (the ▶ lines) of both and runs none of them.

Environment:
  ORRERY_YES=1  answer the confirmation
Examples:
  make down
  ORRERY_YES=1 make down
EOS
  help_common
}
parse_args "$@"
[[ ${#args[@]} -eq 0 ]] || usage_error "no arguments expected, got: ${args[*]}"
need_lab
run_log_start down

run_banner "down"
env_lock down
banner "down" "the Talos cluster state, then the machines"
confirm "This destroys the Talos cluster state and $(orrery_machines_desc)."
export ORRERY_YES=1 # asked once, here
"${here}/cluster.sh" down
"${here}/machines.sh" down
summary "the lab is down"
