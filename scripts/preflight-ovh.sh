#!/usr/bin/env bash
# preflight-ovh.sh: is the OVHcloud project ready for the machines? Read-only openstack calls only.
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck source=lib/ovh-env.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/ovh-env.sh"

usage() {
  cat <<'EOS'
preflight-ovh.sh: is the OVHcloud project ready for the machines? The credentials and the owner file, then read-only openstack calls.

Usage: scripts/preflight-ovh.sh [-q]
       scripts/preflight-ovh.sh -h

Checks, one ✓ or ✗ line each; the exit is 0, or 1 when any failed (a ✗ names what is missing or short):
  - the credentials file and the owner file (OWNER_CIDRS) are valid (a failure names the key or the line, never a value);
  - the compute flavor b3-16, the load balancer flavor small, the QoS policy small_router and the network Ext-Net exist;
  - the free compute quota (`openstack limits show --absolute`: max minus used) holds 3 instances, 12 cores and 49152 MB of RAM.
It only reads: no create, no delete, nothing is changed.

Environment:
  ORRERY_OVH_OPENSTACK_ENV  the credentials file, mode 600 (default ~/.config/orrery/ovh-openstack.env)
  ORRERY_OVH_ENV            the owner file, mode 600 (default ~/.config/orrery/ovh.env)
Examples:
  ORRERY_ENV=ovh scripts/preflight-ovh.sh
EOS
  help_common
}
parse_args "$@"
need_cmd openstack jq

banner "preflight (OVHcloud)" "credentials, flavors, QoS policy, Ext-Net, quota"
ovh_env_load "${ORRERY_OVH_OPENSTACK_ENV:-${HOME}/.config/orrery/ovh-openstack.env}"
ovh_owner_cidrs_load "${ORRERY_OVH_ENV:-${HOME}/.config/orrery/ovh.env}"
pass "the credentials file and the owner file are valid"

# shellcheck disable=SC2154 # OS_REGION_NAME comes from ovh_env_load
# exists WHAT NAME CMD...: one read-only `show`.
exists() {
  local what="$1" name="$2"
  shift 2
  if "$@" >/dev/null 2>&1; then pass "${what} ${name} exists in ${OS_REGION_NAME}"; else fail "${what} ${name} is missing in ${OS_REGION_NAME}"; fi
}
exists "compute flavor" b3-16 openstack flavor show b3-16 -f value -c name
exists "load balancer flavor" small openstack loadbalancer flavor show small -f value -c name
exists "QoS policy" small_router openstack network qos policy show small_router -f value -c name
exists "network" Ext-Net openstack network show Ext-Net -f value -c name

if limits=$(openstack limits show --absolute -f json 2>/dev/null); then
  # free WHAT MAX USED NEED: the quota left.
  free() {
    local have
    have=$(jq -r --arg m "$2" --arg u "$3" '(([.[] | select(.Name == $m) | .Value] | first // 0) - ([.[] | select(.Name == $u) | .Value] | first // 0))' <<<"${limits}") || have=0
    if [[ "${have}" =~ ^-?[0-9]+$ && "${have}" -ge "$4" ]]; then pass "free $1: ${have}, at least $4"; else fail "free $1 is short: ${have:-0}, need $4"; fi
  }
  free instances maxTotalInstances totalInstancesUsed 3
  free cores maxTotalCores totalCoresUsed 12
  free "RAM (MB)" maxTotalRAMSize totalRAMUsed 49152
else
  fail "the quota could not be read (openstack limits show --absolute)"
fi
summary
