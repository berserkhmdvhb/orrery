#!/usr/bin/env bash
# ovh-firewall.sh: apply a change of the owner's addresses to the OVHcloud load balancer listeners, and to nothing else.
# Usage: ORRERY_ENV=ovh scripts/ovh-firewall.sh [-q]      (make ovh-firewall ORRERY_ENV=ovh)
# Environment: none of its own (DRY_RUN and NO_COLOR are shared)
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 3 policy refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
use_lib ovh-env
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOS'
ovh-firewall.sh: apply a new OWNER_CIDRS (your address changed) to the load balancer listeners, and only that.

Usage: ORRERY_ENV=ovh scripts/ovh-firewall.sh [-q]      (make ovh-firewall ORRERY_ENV=ovh)
       scripts/ovh-firewall.sh -h

It re-reads ovh.env (through tofu.sh), runs `tofu plan -out`, and refuses unless every resource change in the plan is a listener
(openstack_lb_listener_v2): the nodes have no public address, so the listeners' allowed_cidrs are the only place the addresses live.
A security group rule change is refused. It prints the addresses and the actions of the changes, never a value (an address is a
resource address, not your IP). Then it asks to confirm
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
[[ "${ORRERY_ENV}" == ovh ]] || die "${G_FAIL} ovh-firewall needs ORRERY_ENV=ovh (it changes the OVHcloud listeners, not the local environment)" 2
need_lab
need_cmd jq

run_banner "ovh-firewall"
banner "ovh-firewall" "plan, check that only listeners change, apply that plan"
export TF_VAR_image_id=unchanged-placeholder
plan_dir=$(make_private_dir)
cleanup_add "${plan_dir}"
step "tofu plan"
ovh_env::plan_listeners_only "${plan_dir}" || refuse_policy "the plan changes more than the load balancer listeners: nothing was applied"
if [[ "${ovh_plan_changes}" == 0 ]]; then
  ok "no changes: the listeners already hold your addresses"
  summary "no changes"
  exit 0
fi
confirm "apply these listener changes?"
step "tofu apply: exactly the plan above"
run "${here}/tofu.sh" ovh apply "${plan_dir}/plan"
run "${here}/tofu.sh" ovh verify
summary "the firewall is updated"
