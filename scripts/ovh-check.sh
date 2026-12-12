#!/usr/bin/env bash
# ovh-check.sh: is the OVHcloud project empty? Counts what it holds per region and type; read-only `list` calls only.
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck source=lib/ovh-env.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/ovh-env.sh"

KEEP_IMAGE=0
script_opt() {
  [[ "$1" == --keep-image ]] || return 1
  KEEP_IMAGE=1
}
usage() {
  cat <<'EOS'
ovh-check.sh: after a teardown, does the OVHcloud project hold anything? (a lab script: it refuses to run in CI)

Usage: ORRERY_ENV=ovh scripts/ovh-check.sh [--keep-image] [-q]      (make ovh-check ORRERY_ENV=ovh [ARGS=--keep-image])
       scripts/ovh-check.sh -h

The project is used only by orrery, so it counts every resource the project owns, not only tagged or orrery- ones, in the
credentials file's region and in GRA11 (each once). One line per region and type with its count, never an address, an ID, a name or
the project ID. Read-only `list` calls only.
  billable, exit 1 when any remains: servers, volumes, volume snapshots, floating IPs, load balancers, routers, private images
  listed, free: networks and ports (of the project; Ext-Net is not), security groups other than `default`, server groups
A list call that fails is a ✗ naming the type and region (never a 0), so an outage cannot look empty.
--keep-image allows the Talos image (from make ovh-image).

Environment:
  ORRERY_ENV                 must be ovh
  ORRERY_OVH_OPENSTACK_ENV   the credentials file, mode 600 (default ~/.config/orrery/ovh-openstack.env)
  ORRERY_OVH_CHECK_REGIONS   the regions to check, space separated (default: the file's OS_REGION_NAME and GRA11)
Examples:
  ORRERY_ENV=ovh make ovh-check
  ORRERY_ENV=ovh make ovh-check ARGS=--keep-image
EOS
  help_common
}
parse_args "$@"
[[ ${#ARGS[@]} -eq 0 ]] || usage_error "no argument expected, got: ${ARGS[*]}"
[[ "${ORRERY_ENV}" == ovh ]] || {
  fail "ovh-check needs ORRERY_ENV=ovh (it reads the OVHcloud project, not the laptop)"
  summary
}
require_lab
need_cmd openstack jq

banner "ovh-check" "what the OVHcloud project still holds"
ovh_env_load "${ORRERY_OVH_OPENSTACK_ENV:-${HOME}/.config/orrery/ovh-openstack.env}"
# shellcheck disable=SC2154 # OS_REGION_NAME comes from ovh_env_load
regions=()
for r in ${ORRERY_OVH_CHECK_REGIONS:-${OS_REGION_NAME} GRA11}; do
  [[ " ${regions[*]:-} " == *" ${r} "* ]] || regions+=("${r}")
done

# check REGION LABEL BILLABLE FILTER CMD...: count the lines (FILTER=lines) or the entries of the JSON that are not `default` (FILTER=sg).
check() {
  local region="$1" label="$2" billable="$3" filter="$4" out n
  shift 4
  if [[ "${filter}" == sg ]]; then
    out=$(openstack --os-region-name "${region}" "$@" -f json 2>/dev/null) && n=$(jq '[.[] | select(.Name != "default")] | length' <<<"${out}" 2>/dev/null) || n=""
  else
    out=$(openstack --os-region-name "${region}" "$@" -f value -c ID 2>/dev/null) && n=$(grep -c . <<<"${out}" || true) || n=""
  fi
  if [[ ! "${n}" =~ ^[0-9]+$ ]]; then
    fail "${label} in ${region}: could not be listed, so it is not known to be empty"
  elif [[ "${n}" -gt 0 && "${billable}" == yes ]]; then
    fail "${label} in ${region}: ${n} remain (billable)"
  else
    pass "${label} in ${region}: ${n}"
  fi
}

for r in "${regions[@]}"; do
  check "${r}" servers yes lines server list
  check "${r}" volumes yes lines volume list
  check "${r}" "volume snapshots" yes lines volume snapshot list
  check "${r}" "floating IPs" yes lines floating ip list
  check "${r}" "load balancers" yes lines loadbalancer list
  check "${r}" routers yes lines router list
  if [[ "${KEEP_IMAGE}" == 1 ]]; then img=no; else img=yes; fi
  check "${r}" images "${img}" lines image list --private
  # Ext-Net is not the project's: only what the project owns
  # shellcheck disable=SC2154 # OS_PROJECT_ID comes from ovh_env_load
  check "${r}" networks no lines network list --project "${OS_PROJECT_ID}"
  check "${r}" ports no lines port list --project "${OS_PROJECT_ID}"
  check "${r}" "security groups" no sg security group list
  check "${r}" "server groups" no lines server group list
done
summary
