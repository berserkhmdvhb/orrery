#!/usr/bin/env bash
# ovh-preflight.sh: is the OVHcloud project ready for the machines? Read-only openstack calls only.
# Usage: scripts/ovh-preflight.sh [-q]
# Environment: ORRERY_OVH_SECURITY_GROUP_ENABLED, ORRERY_OVH_OPENSTACK_ENV_FILE, ORRERY_OVH_ENV_FILE
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
use_lib ovh-env

usage() {
  cat <<'EOS'
ovh-preflight.sh: is the OVHcloud project ready for the machines? The credentials and the owner file, then read-only openstack calls.

Usage: scripts/ovh-preflight.sh [-q]
       scripts/ovh-preflight.sh -h

Checks, one ✓ or ✗ line each; the exit is 0, or 1 when any failed (a ✗ names what is missing or short):
  - the credentials file and the owner file (OWNER_CIDRS) are valid (a failure names the key or the line, never a value);
  - the compute flavor b3-16, the load balancer flavor small, the QoS policy small_router and the network Ext-Net exist;
  - the free compute quota (`openstack limits show --absolute`: max minus used, snake_case or camelCase names, -1 is unlimited) holds the servers
    still missing: 4 cores and 16384 MB of RAM each (all 3 nodes: 3 instances, 12 cores, 49152 MB). The servers that exist (`openstack server list`)
    are already in the quota's "in use", so they add no need; an `orrery-ovh-*` server outside the nodes file is a ⚠ (the apply leaves it alone);
    a server list that cannot be read is a ✗;
  - with ORRERY_OVH_SECURITY_GROUP_ENABLED=1 (the default), the network quota (`openstack quota show --network --usage`) leaves room for 1 security group
    and 4 rules on top of what is in use (a limit of -1 is unlimited); short is a ✗ naming ORRERY_OVH_SECURITY_GROUP_ENABLED=0 and the quota request.
    With 0, a ⚠ line says the private ports use the project's default group, and the quota is not read;
  - the Octavia quota of the project (`openstack loadbalancer quota show <project>`) allows 6 listeners, 6 pools, 6 health monitors and
    12 members (-1 is unlimited); too few is a ✗, a quota the user cannot read (a command error, or a missing key) is a ⚠. The project ID is never printed.
It only reads: no create, no delete, nothing is changed.

Environment:
  ORRERY_OVH_SECURITY_GROUP_ENABLED  1 (default) or 0; anything else is exit 2
  ORRERY_OVH_OPENSTACK_ENV_FILE  the credentials file, mode 600 (default ~/.config/orrery/ovh-openstack.env)
  ORRERY_OVH_ENV_FILE            the owner file, mode 600 (default ~/.config/orrery/ovh.env)
Examples:
  ORRERY_ENV=ovh scripts/ovh-preflight.sh
EOS
  help_common
}
parse_args "$@"
ovh_env::load_security_group
need_cmd openstack jq

banner "preflight (OVHcloud)" "credentials, flavors, QoS policy, Ext-Net, quotas"
ovh_env::load "$(orrery_ovh_openstack_env_file)"
ovh_env::load_owner_cidrs "$(orrery_ovh_owner_file)"
pass "the credentials file and the owner file are valid"
# One token request first: bad credentials are one ✗ here, not a ✗ per check. The token and openstack's stderr are never shown.
if ! retry --discard-stderr --timeout 60 -- run_read openstack token issue -f value -c id >/dev/null; then
  fail "OpenStack authentication failed (check the credentials file)"
  summary
fi

# shellcheck disable=SC2154 # OS_REGION_NAME comes from ovh_env::load
# exists WHAT NAME CMD...: one read-only `show`.
exists() {
  local what="$1" name="$2"
  shift 2
  if retry --discard-stderr --timeout 60 -- "$@" >/dev/null; then pass "${what} ${name} exists in ${OS_REGION_NAME}"; else fail "${what} ${name} is missing in ${OS_REGION_NAME}"; fi
}
exists "compute flavor" b3-16 openstack flavor show b3-16 -f value -c name
exists "load balancer flavor" small openstack loadbalancer flavor show small -f value -c name
exists "QoS policy" small_router openstack network qos policy show small_router -f value -c name
exists "network" Ext-Net openstack network show Ext-Net -f value -c name

# The servers still missing: the nodes of the nodes file with no server of that name. The existing ones are in the quota's "in use" already.
total=0 missing=0 sfx=""
if ! existing=$(retry --discard-stderr --timeout 60 -- run_read openstack server list --name '^orrery-ovh-' -f value -c Name); then
  fail "the existing servers could not be read (openstack server list): the capacity checks cannot tell what is still missing"
elif ! want_nodes=$(jq -r 'keys[]' "${NODES_FILE}" 2>/dev/null) || [[ -z "${want_nodes}" ]]; then
  fail "the nodes file ${NODES_FILE} could not be read"
else
  while IFS= read -r n; do
    [[ -n "${n}" ]] || continue
    if ! grep -qxF -- "${n}" <<<"${want_nodes}"; then info "${G_WARN} the server ${n} is not in the nodes file: the apply leaves it alone"; fi
  done <<<"${existing}"
  while IFS= read -r n; do
    total=$((total + 1))
    grep -qxF -- "${n}" <<<"${existing}" || missing=$((missing + 1))
  done <<<"${want_nodes}"
  [[ "${missing}" -eq "${total}" ]] || sfx=" ($((total - missing)) of ${total} servers exist)"
fi

if [[ -n "${want_nodes:-}" ]] && limits=$(retry --discard-stderr --timeout 60 -- run_read openstack limits show --absolute -f json); then
  # val NAME...: the value of the first of these limits that is present (empty when none is)
  val() {
    local n v
    for n in "$@"; do
      v=$(jq -r --arg n "${n}" '[.[] | select(.Name == $n) | .Value] | first // empty' <<<"${limits}" 2>/dev/null) || v=""
      [[ -z "${v}" ]] || {
        printf '%s' "${v}"
        return
      }
    done
  }
  # free WHAT MAX_SNAKE MAX_CAMEL USED_SNAKE USED_CAMEL NEED: the quota left; OSC 10.x names the limits in snake_case, older clients in camelCase; a max of -1 is unlimited
  free() {
    local max used
    max=$(val "$2" "$3")
    used=$(val "$4" "$5")
    if [[ ! "${max}" =~ ^-?[0-9]+$ ]]; then
      fail "the quota $1 could not be read (no $2 or $3 in \`openstack limits show --absolute\`)"
      return
    fi
    if [[ ! "${used}" =~ ^-?[0-9]+$ ]]; then
      fail "the quota $1 could not be read (no $4 or $5 in \`openstack limits show --absolute\`)"
      return
    fi
    if [[ "${max}" -eq -1 ]]; then
      pass "free $1: unlimited, at least $6"
      return
    fi
    local have=$((max - used)) word="at least"
    [[ -z "${sfx}" ]] || word="need"
    if [[ "${have}" -ge "$6" ]]; then pass "free $1: ${have}, ${word} $6${sfx}"; else fail "free $1 is short: ${have}, need $6${sfx}"; fi
  }
  free instances max_total_instances maxTotalInstances total_instances_used totalInstancesUsed "${missing}"
  free cores max_total_cores maxTotalCores total_cores_used totalCoresUsed $((missing * 4))
  free "RAM (MB)" max_total_ram_size maxTotalRAMSize total_ram_used totalRAMUsed $((missing * 16384))
elif [[ -n "${want_nodes:-}" ]]; then
  fail "the quota could not be read (openstack limits show --absolute)"
fi

# room USED LIMIT NEED: 0 when a limit of -1 or LIMIT - USED >= NEED
room() { [[ "$2" -eq -1 || $(($2 - $1)) -ge "$3" ]]; }
if [[ "${TF_VAR_security_group_enabled}" == false ]]; then
  info "${G_WARN} ORRERY_OVH_SECURITY_GROUP_ENABLED=0: the private ports use the project's default group, and the security group quota is not checked"
elif netq=$(retry --discard-stderr --timeout 60 -- run_read openstack quota show --network --usage -f json); then
  # nq RESOURCE FIELD: that field of that entry (Limit or "In Use"), empty when absent
  nq() { jq -r --arg r "$1" --arg f "$2" '[.[] | select(.Resource == $r)] | first | .[$f] // empty' <<<"${netq}" 2>/dev/null || true; }
  sg_short=0
  for want in "security_groups:security groups:1" "security_group_rules:security group rules:4"; do
    IFS=: read -r res label need <<<"${want}"
    lim=$(nq "${res}" Limit)
    used=$(nq "${res}" "In Use")
    if [[ ! "${lim}" =~ ^-?[0-9]+$ || ! "${used}" =~ ^-?[0-9]+$ ]]; then
      fail "the quota ${label} could not be read (no ${res} in \`openstack quota show --network --usage\`)"
      sg_short=1
    elif room "${used}" "${lim}" "${need}"; then
      pass "room for ${need} ${label}: limit ${lim}, in use ${used}"
    else
      fail "no room for ${need} ${label}: limit ${lim}, in use ${used}"
      sg_short=1
    fi
  done
  [[ "${sg_short}" == 0 ]] || info "the security group quota leaves no room: ask OVHcloud to raise it (the open quota request), or build with ORRERY_OVH_SECURITY_GROUP_ENABLED=0 (the ports then use the project's default group)"
else
  fail "the security group quota could not be read (openstack quota show --network --usage)"
fi

# The Octavia quota: the project ID comes from the credentials file and is never printed. Key names differ between versions, so the
# usual spellings are accepted; a quota the user cannot read, or a key that is absent, is a ⚠ (the apply would say if it is short).
# shellcheck disable=SC2154 # OS_PROJECT_ID comes from ovh_env::load
if lbq=$(retry --discard-stderr --timeout 60 -- run_read openstack loadbalancer quota show "${OS_PROJECT_ID}" -f json); then
  for want in "listeners:listener,listeners:6" "pools:pool,pools:6" "health monitors:healthmonitor,health_monitor,health_monitors:6" "members:member,members:12"; do
    IFS=: read -r label keys need <<<"${want}"
    lim=$(jq -r --arg k "${keys}" '. as $o | [($k | split(",")[]) | $o[.]? | select(. != null)] | first // empty' <<<"${lbq}" 2>/dev/null || true)
    if [[ ! "${lim}" =~ ^-?[0-9]+$ ]]; then
      info "${G_WARN} the Octavia quota for ${label} could not be read (none of ${keys} in the answer)"
    elif [[ "${lim}" -eq -1 || "${lim}" -ge "${need}" ]]; then
      pass "Octavia ${label}: limit ${lim}, need ${need}"
    else
      fail "Octavia ${label} is short: limit ${lim}, need ${need}"
    fi
  done
else
  info "${G_WARN} the Octavia quota could not be read (openstack loadbalancer quota show): the apply will say if it is short"
fi
summary
