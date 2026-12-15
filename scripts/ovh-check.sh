#!/usr/bin/env bash
# ovh-check.sh: is the OVHcloud project empty? Counts what it holds per region and type; read-only `list` calls only.
# Usage: ORRERY_ENV=ovh scripts/ovh-check.sh [--keep-image] [-q]      (make ovh-check ORRERY_ENV=ovh [KEEP_IMAGE=1])
# Environment: ORRERY_OVH_OPENSTACK_ENV_FILE, ORRERY_OVH_CHECK_REGIONS
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
use_lib ovh-env

keep_image=0
script_opt() {
  [[ "$1" == --keep-image ]] || return 1
  keep_image=1
}
usage() {
  cat <<'EOS'
ovh-check.sh: after a teardown, does the OVHcloud project hold anything? (a lab script: it refuses to run in CI)

Usage: ORRERY_ENV=ovh scripts/ovh-check.sh [--keep-image] [-q]      (make ovh-check ORRERY_ENV=ovh [KEEP_IMAGE=1])
       scripts/ovh-check.sh -h

The project is used only by orrery, so it counts every resource the project owns, not only tagged or orrery- ones, in the
credentials file's region and in GRA11 (each once), but only in regions with a compute endpoint in the project's service
catalog (`openstack catalog list`): a candidate region the project has not enabled is a note, not a failure, since nothing can exist there.
The credentials' own region missing from the catalog, or a catalog that cannot be read, is a ✗. One line per region and type with its count, never an address, an ID, a name or
the project ID. Read-only `list` calls only.
  billable, exit 1 when any remains: servers, volumes, volume snapshots, floating IPs, load balancers, routers, private images
  listed, free: networks, subnets and ports (of the project; Ext-Net is not), security groups other than `default`, server groups
A list call that fails is a ✗ naming the type and region (never a 0), so an outage cannot look empty.
--keep-image allows the Talos image (from make ovh-image).

Environment:
  ORRERY_ENV                 must be ovh
  ORRERY_OVH_OPENSTACK_ENV_FILE   the credentials file, mode 600 (default ~/.config/orrery/ovh-openstack.env)
  ORRERY_OVH_CHECK_REGIONS   the regions to check, space separated (default: the file's OS_REGION_NAME and GRA11)
Examples:
  ORRERY_ENV=ovh make ovh-check
  ORRERY_ENV=ovh make ovh-check KEEP_IMAGE=1
EOS
  help_common
}
parse_args "$@"
[[ ${#args[@]} -eq 0 ]] || usage_error "no argument expected, got: ${args[*]}"
[[ "${ORRERY_ENV}" == ovh ]] || {
  fail "ovh-check needs ORRERY_ENV=ovh (it reads the OVHcloud project, not the local environment)"
  (summary) || {
    _SUMMARIZED=1
    exit 2
  } # the result line as before, then the usage code
}
need_lab
need_cmd openstack jq

run_banner "ovh-check"
banner "ovh-check" "what the OVHcloud project still holds"
ovh_env::load "$(orrery_ovh_openstack_env_file)"
# shellcheck disable=SC2154 # OS_REGION_NAME comes from ovh_env::load
regions=()
for r in ${ORRERY_OVH_CHECK_REGIONS:-${OS_REGION_NAME} GRA11}; do
  [[ " ${regions[*]:-} " == *" ${r} "* ]] || regions+=("${r}")
done

# check REGION LABEL BILLABLE FILTER CMD...: count the lines (FILTER=lines) or the entries of the JSON that are not `default` (FILTER=sg).
check() {
  local region="$1" label="$2" billable="$3" filter="$4" out n
  shift 4
  if [[ "${filter}" == sg ]]; then
    out=$(OS_REGION_NAME="${region}" retry --discard-stderr --timeout 60 -- openstack "$@" -f json) && n=$(jq '[.[] | select(.Name != "default")] | length' <<<"${out}" 2>/dev/null) || n=""
  else
    out=$(OS_REGION_NAME="${region}" retry --discard-stderr --timeout 60 -- openstack "$@" -f value -c ID) && n=$(grep -c . <<<"${out}" || true) || n=""
  fi
  if [[ ! "${n}" =~ ^[0-9]+$ ]]; then
    fail "${label} in ${region}: could not be listed, so it is not known to be empty"
  elif [[ "${n}" -gt 0 && "${billable}" == yes ]]; then
    fail "${label} in ${region}: ${n} remain (billable)"
  else
    pass "${label} in ${region}: ${n}"
  fi
}

# the regions the project can use: those with a compute endpoint in its service catalog (either shape OSC prints for Endpoints:
# a list of objects with region or region_id, or a formatted string with the region name at the start of a line)
if cat_json=$(retry --discard-stderr --timeout 60 -- openstack catalog list -f json) &&
  enabled=$(jq -r '.[] | select(.Type == "compute") | .Endpoints | if type == "array" then .[] | (.region // .region_id // empty) else (tostring | split("\n")[] | select(test("^[^\\s]")) | sub("\\s+$"; "")) end' <<<"${cat_json}" 2>/dev/null) &&
  [[ -n "${enabled}" ]]; then
  :
else
  fail "the service catalog could not be read or has no compute endpoint (openstack catalog list), so no region is known to be empty"
  summary
fi

for r in "${regions[@]}"; do
  if [[ ! $'\n'"${enabled}"$'\n' == *$'\n'"${r}"$'\n'* ]]; then
    if [[ "${r}" == "${OS_REGION_NAME}" ]]; then
      fail "${r}: the credentials' region has no compute endpoint in this project's catalog; the credentials point at a region the project cannot use"
    else
      pass "${r}: not enabled in this project (no compute endpoint), nothing can exist there"
    fi
    continue
  fi
  check "${r}" servers yes lines server list
  check "${r}" volumes yes lines volume list
  check "${r}" "volume snapshots" yes lines volume snapshot list
  check "${r}" "floating IPs" yes lines floating ip list
  check "${r}" "load balancers" yes lines loadbalancer list
  check "${r}" routers yes lines router list
  if [[ "${keep_image}" == 1 ]]; then img=no; else img=yes; fi
  check "${r}" images "${img}" lines image list --private
  # Ext-Net is not the project's: only what the project owns
  # shellcheck disable=SC2154 # OS_PROJECT_ID comes from ovh_env::load
  check "${r}" networks no lines network list --project "${OS_PROJECT_ID}"
  check "${r}" ports no lines port list --project "${OS_PROJECT_ID}"
  check "${r}" subnets no lines subnet list --project "${OS_PROJECT_ID}"
  check "${r}" "security groups" no sg security group list
  check "${r}" "server groups" no lines server group list
done
summary
