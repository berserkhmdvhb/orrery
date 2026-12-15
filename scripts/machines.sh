#!/usr/bin/env bash
# The machines: preflight, the image, then tofu apply (up); tofu destroy (down). Libvirt VMs, or OVHcloud servers with ORRERY_ENV=ovh.
# Usage: scripts/machines.sh [-q] up | down
# Environment: ORRERY_NODES_FILE, ORRERY_PREFLIGHT_FILE, ORRERY_IMAGE_FILE
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
use_lib post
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
  down   ask to confirm, then `tofu destroy` of machines/ (image_file is only read when creating the base volume, so destroy
         gets a placeholder and downloads nothing)

With ORRERY_ENV=ovh: `up` runs ovh-preflight.sh (the flavors, the QoS policy, Ext-Net and the quota), then ovh-image.sh (an existing
image is reused; its ID is TF_VAR_image_id), plans the ovh/ root (no libvirt guard), asks, applies that plan, and writes endpoints.json
({"api_address", "nodes": {name: {talos_port, private_mac}}}, mode 600) into the state directory without printing it. `down` destroys the ovh root and removes endpoints.json.

DRY_RUN=1 prints the commands (the ▶ lines) and runs none of them. `up` and `down` ask you to type yes (ORRERY_YES=1 answers).

Environment:
  ORRERY_ENV         local (default) or ovh: ovh uses the ovh/ root and its own state directory
  ORRERY_YES=1       answer the confirmation of `down`
  ORRERY_NODES_FILE  the nodes file (make up NODES_FILE=<file>; default nodes.json): tofu gets -var nodes_file=<file>
  ORRERY_PREFLIGHT_FILE   the preflight script (tests; default scripts/preflight.sh, scripts/ovh-preflight.sh with ovh)
  ORRERY_IMAGE_FILE       the image script (tests; default scripts/image.sh, scripts/ovh-image.sh with ovh: it prints "<name> <id>")
Examples:
  make machines-up
  ORRERY_YES=1 make machines-down
EOS
  help_common
}
parse_args "$@"
set -- "${args[@]}"
sub="${1:-}"
[[ $# -le 1 ]] || usage_error "one subcommand expected, got: $*"
case "${sub}" in
  up | down) ;;
  '') usage_error "a subcommand is required" ;;
  *) usage_error "unknown subcommand: ${sub}" ;;
esac
need_lab
run_log_start "machines-${sub}"
need_cmd python3

if [[ "${sub}" == up ]]; then
  run_banner "machines up"
  env_lock machines-up
  banner "machines up" "preflight, image, tofu apply"
  step "preflight"
  if [[ "${ORRERY_ENV}" == ovh ]]; then
    run "${ORRERY_PREFLIGHT_FILE:-${here}/ovh-preflight.sh}"
    step "image"
    img="$(run "${ORRERY_IMAGE_FILE:-${here}/ovh-image.sh}")"
    : "${img:=<name> <image id>}"
    export TF_VAR_image_id="${img##* }"
  else
    run "${ORRERY_PREFLIGHT_FILE:-${here}/preflight.sh}"
    step "image"
    img="$(run "${ORRERY_IMAGE_FILE:-${here}/image.sh}")"
    : "${img:=<image path>}"
    export TF_VAR_image_file="${img}"
  fi
  if ! dry; then
    if [[ "${ORRERY_ENV}" == ovh ]]; then step "plan"; else step "guard: the plan must not replace the network under running VMs"; fi
    plan_dir=$(make_private_dir)
    cleanup_add "${plan_dir}"
    "${here}/tofu.sh" "${root}" plan -input=false -out="${plan_dir}/plan" "${NODES_VAR[@]}" >&2
    "${here}/tofu.sh" "${root}" show -json "${plan_dir}/plan" >"${plan_dir}/plan.json"
    if [[ "${ORRERY_ENV}" != ovh ]]; then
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
    fi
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
    step "verify: a second plan with the same arguments must show no changes"
    run "${here}/tofu.sh" "${root}" verify "${NODES_VAR[@]}"
    if [[ "${ORRERY_ENV}" == ovh ]]; then
      step "the endpoints file: the API address, the Talos listener ports and the private MACs, for the next step (mode 600, not printed)"
      need_cmd jq
      _endpoints() {
        { "${here}/tofu.sh" "${root}" output -json api_address && "${here}/tofu.sh" "${root}" output -json nodes; } |
          jq -c -s '{api_address: .[0], nodes: (.[1] | map_values({talos_port, private_mac}))}'
      }
      write_private "$(orrery_endpoints_file)" _endpoints || die "tofu output failed; $(display_path "$(orrery_endpoints_file)") is unchanged"
    fi
  else
    step "tofu apply (machines)"
    run "${here}/tofu.sh" "${root}" apply "${NODES_VAR[@]}"
  fi
  if ! dry; then
    if [[ "${ORRERY_ENV}" == ovh ]]; then
      step "post-check: every server is ACTIVE, every Talos listener member is ONLINE, no server is on Ext-Net"
    else
      step "post-check: every node runs and its Talos port answers"
    fi
    post::machines_up || summary
  fi
  summary "the machines are up"
else
  run_banner "machines down"
  env_lock machines-down
  banner "machines down" "tofu destroy of $(orrery_machines_desc)"
  if [[ "${ORRERY_ENV}" == ovh ]]; then
    confirm "This destroys the OVHcloud machines: the servers, their data volumes, the load balancer, the router and the network."
    export TF_VAR_image_id=destroy-placeholder
    ORRERY_YES=1 run "${here}/tofu.sh" "${root}" destroy "${NODES_VAR[@]}" # confirmed just above: asked once
    run rm -f "$(orrery_endpoints_file)"
  else
    confirm "This destroys the libvirt machines: the VMs, their disks (the Longhorn data disks included), the network and the pool."
    export TF_VAR_image_file=/nonexistent/destroy-placeholder.qcow2
    ORRERY_YES=1 run "${here}/tofu.sh" "${root}" destroy "${NODES_VAR[@]}" # confirmed just above: asked once
  fi
  if ! dry; then
    if [[ "${ORRERY_ENV}" == ovh ]]; then
      step "post-check: no server, volume, port, load balancer, router, network or tagged floating IP is left"
    else
      step "post-check: no domain, volume, pool or network is left"
    fi
    post::machines_down || summary
  fi
  summary "the machines are destroyed"
fi
