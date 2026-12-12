#!/usr/bin/env bash
# ovh-firewall.sh: apply a change of the owner's addresses to the OVHcloud security group rules and listeners, and to nothing else.
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOS'
ovh-firewall.sh: apply a new OWNER_CIDRS (your address changed) to the ovh root, and only that.

Usage: ORRERY_ENV=ovh scripts/ovh-firewall.sh [-q]      (make ovh-firewall ORRERY_ENV=ovh)
       scripts/ovh-firewall.sh -h

It re-reads ovh.env (through tofu.sh), runs `tofu plan -out`, and refuses unless every resource change in the plan is a security
group rule (openstack_networking_secgroup_rule_v2) or a listener (openstack_lb_listener_v2). It prints the addresses and the actions of
the changes, never a value (an address is a resource address: rules are keyed by position, not by your IP). Then it asks to confirm
(type yes; ORRERY_YES=1 answers) and applies exactly that saved plan. With no change it says so and exits 0.
It never runs ovh-image.sh (no 4 GiB download or upload for a firewall change): the image ID is a placeholder, which the servers'
lifecycle ignores. With no state the plan would create everything, and the type check refuses it.

Environment:
  ORRERY_ENV      must be ovh
  ORRERY_YES=1    answer the confirmation
Examples:
  ORRERY_ENV=ovh make ovh-firewall
EOS
  help_common
}
parse_args "$@"
[[ $# -eq 0 ]] || usage_error "no argument expected, got: $*"
[[ "${ORRERY_ENV}" == ovh ]] || {
  fail "ovh-firewall needs ORRERY_ENV=ovh (it changes the OVHcloud rules, not the laptop)"
  summary
}
require_lab
need_cmd jq

banner "ovh-firewall" "plan, check that only rules and listeners change, apply that plan"
export TF_VAR_image_id=unchanged-placeholder
plan_dir=$(mktemp -d)
cleanup_add "${plan_dir}"
step "tofu plan"
"${here}/tofu.sh" ovh plan -input=false -out="${plan_dir}/plan" >&2
"${here}/tofu.sh" ovh show -json "${plan_dir}/plan" >"${plan_dir}/plan.json"
# One line per change: address and actions. Never a value.
changes=$(jq -r '.resource_changes[]? | select(.change.actions != ["no-op"] and .change.actions != ["read"]) | "\(.type)\t\(.address)\t\(.change.actions | join(","))"' "${plan_dir}/plan.json") ||
  die "could not read the plan (tofu show -json)"
if [[ -z "${changes}" ]]; then
  ok "no changes: the rules and the listeners already hold your addresses"
  summary "no changes"
  exit 0
fi
bad=0
while IFS=$'\t' read -r type addr actions; do
  case "${type}" in
    openstack_networking_secgroup_rule_v2 | openstack_lb_listener_v2) info "change: ${addr} (${actions})" ;;
    *)
      fail "the plan also changes ${addr} (${actions}): this is not a firewall change; nothing was applied (use make machines-up)"
      bad=1
      ;;
  esac
done <<<"${changes}"
if [[ "${bad}" == 1 ]]; then summary; fi
confirm "apply these rule and listener changes?"
step "tofu apply: exactly the plan above"
run "${here}/tofu.sh" ovh apply "${plan_dir}/plan"
summary "the firewall is updated"
