#!/usr/bin/env bash
# The libvirt machines: preflight, the image, then tofu apply (up); tofu destroy (down).
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(orrery_machines_root) # machines, or ovh with ORRERY_ENV=ovh

usage() {
  cat <<'EOS'
machines.sh: the libvirt machines of the lab (a lab script: it needs libvirt and refuses to run in CI).

Usage: scripts/machines.sh [-q] up | down
       scripts/machines.sh -h

Subcommands:
  up     the preflight, then the Talos image (cached, pinned by sha256), then a guard (the plan must not replace or destroy the
         network while an orrery- VM runs: it refuses, naming the resource), the plan's summary line, a confirmation (type yes;
         ORRERY_YES=1 answers), and `tofu apply` of exactly that plan file (a saved plan applies without tofu's own prompt)
  down   ask to confirm, then `tofu destroy` of machines/ (image_path is only read when creating the base volume, so destroy
         gets a placeholder and downloads nothing)

DRY_RUN=1 prints the commands (the ▶ lines) and runs none of them. `up` and `down` ask you to type yes (ORRERY_YES=1 answers).

Environment:
  ORRERY_ENV         laptop (default) or ovh: ovh uses the ovh/ root and its own state directory
  ORRERY_YES=1       answer the confirmation of `down`
  ORRERY_NODES       the nodes file (make up NODES=<file>; default nodes.json): tofu gets -var nodes_file=<file>
  ORRERY_PREFLIGHT   the preflight script (tests; default scripts/preflight.sh)
  ORRERY_IMAGE       the image script (tests; default scripts/image.sh)
Examples:
  make machines-up
  ORRERY_YES=1 make machines-down
EOS
  help_common
}
parse_args "$@"
set -- "${ARGS[@]}"
sub="${1:-}"
[[ $# -le 1 ]] || usage_error "one subcommand expected, got: $*"
case "${sub}" in
  up | down) ;;
  '') usage_error "a subcommand is required" ;;
  *) usage_error "unknown subcommand: ${sub}" ;;
esac
require_lab
need_cmd python3

if [[ "${sub}" == up ]]; then
  banner "machines up" "preflight, image, tofu apply"
  step "preflight"
  run "${ORRERY_PREFLIGHT:-${here}/preflight.sh}"
  step "image"
  img="$(run "${ORRERY_IMAGE:-${here}/image.sh}")"
  : "${img:=<image path>}"
  export TF_VAR_image_path="${img}"
  if ! dry; then
    step "guard: the plan must not replace the network under running VMs"
    plan_dir=$(mktemp -d)
    cleanup_add "${plan_dir}"
    "${here}/tofu.sh" "${root}" plan -input=false -out="${plan_dir}/plan" "${NODES_VAR[@]}" >&2
    "${here}/tofu.sh" "${root}" show -json "${plan_dir}/plan" >"${plan_dir}/plan.json"
    running=$("${here}/virt.sh" list | awk '$2 ~ /^orrery-/ && $3 == "running" {print $2}' | paste -sd' ')
    if ! verdict=$(python3 -I -c '
import json, sys
try:
    changes = json.load(open(sys.argv[1]))["resource_changes"]
except Exception:
    print("could not read the plan"); sys.exit(2)
bad = [c["address"] for c in changes if c.get("type") == "libvirt_network" and "delete" in c["change"]["actions"]]
print(" ".join(bad)); sys.exit(1 if bad and sys.argv[2] else 0)' "${plan_dir}/plan.json" "${running}"); then
      if [[ "${verdict}" == "could not read the plan" ]]; then die "guard: could not read the plan (tofu show -json)"; fi
      fail "the plan replaces or destroys ${verdict} while ${running} run: stop the VMs first (make down)"
      summary
    fi
    ok "no network replace under running VMs"
    python3 -I -c '
import json, sys
n = {"create": 0, "update": 0, "delete": 0}
for c in json.load(open(sys.argv[1]))["resource_changes"]:
    for a in c["change"]["actions"]:
        if a in n:
            n[a] += 1
print("Plan: %d to add, %d to change, %d to destroy." % (n["create"], n["update"], n["delete"]))' "${plan_dir}/plan.json" >&2
    confirm "apply this plan to the machines?"
    step "tofu apply (machines): exactly the plan the guard read"
    run "${here}/tofu.sh" "${root}" apply "${plan_dir}/plan"
  else
    step "tofu apply (machines)"
    run "${here}/tofu.sh" "${root}" apply "${NODES_VAR[@]}"
  fi
  summary "the machines are up"
else
  banner "machines down" "tofu destroy of the libvirt machines"
  confirm "This destroys the libvirt machines: the VMs, their disks (the Longhorn data disks included), the network and the pool."
  export TF_VAR_image_path=/nonexistent/destroy-placeholder.qcow2
  run "${here}/tofu.sh" "${root}" destroy "${NODES_VAR[@]}"
  summary "the machines are destroyed"
fi
