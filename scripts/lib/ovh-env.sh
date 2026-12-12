#!/usr/bin/env bash
# shellcheck shell=bash
# Needs lib/common.sh: sourced here when the caller has not.
# shellcheck source=common.sh
[[ -n "$(type -t ok)" ]] || source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
# ovh_env_load FILE: read the OVHcloud OpenStack credentials file and export its eight OS_* keys (docs/operations/scripts.md).
# The file is data: it is never sourced or evaluated, a value is taken literally (no quotes stripped, no expansion), and a failure
# names the key or the line number, never a value. It must have mode 600. Nothing is exported unless the whole file is valid.
OVH_ENV_KEYS=(OS_AUTH_URL OS_IDENTITY_API_VERSION OS_USER_DOMAIN_NAME OS_PROJECT_DOMAIN_NAME OS_PROJECT_ID OS_USERNAME OS_PASSWORD OS_REGION_NAME)
ovh_env_load() {
  local file="$1" line n=0 key k ok
  local -A seen=()
  need_file "${file}" 600 "ORRERY_OVH_OPENSTACK_ENV names another path"
  while IFS= read -r line || [[ -n "${line}" ]]; do
    n=$((n + 1))
    [[ -z "${line}" || "${line}" == '#'* ]] && continue
    [[ "${line}" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || die "${file}: line ${n} is not KEY=value"
    key="${BASH_REMATCH[1]}"
    ok=0
    for k in "${OVH_ENV_KEYS[@]}"; do [[ "${k}" == "${key}" ]] && ok=1; done
    [[ "${ok}" == 1 ]] || die "${file}: line ${n}: unknown key ${key}"
    [[ -z "${seen[${key}]+x}" ]] || die "${file}: line ${n}: ${key} is set twice"
    seen[${key}]="${BASH_REMATCH[2]}"
  done <"${file}"
  for k in "${OVH_ENV_KEYS[@]}"; do
    [[ -n "${seen[${k}]:-}" ]] || die "${file}: ${k} is missing or empty"
  done
  for k in "${OVH_ENV_KEYS[@]}"; do
    export "${k}=${seen[${k}]}"
  done
}

# ovh_owner_cidrs_load FILE: read OWNER_CIDRS (the owner's addresses, comma separated) from the owner file and export it as TF_VAR_owner_cidrs,
# a JSON list. The file is data (mode 600, only that key, once). Each entry is an IPv4 CIDR from /24 to /32 or an IPv6 CIDR from /56 to
# /128: 0.0.0.0/0, ::/0 and anything broader is refused. A failure names the key, the line or the entry's position, never a value:
# the value is the owner's address.
ovh_owner_cidrs_load() {
  local file="$1" line n=0 value="" found=0 out
  need_file "${file}" 600 "ORRERY_OVH_ENV names another path"
  while IFS= read -r line || [[ -n "${line}" ]]; do
    n=$((n + 1))
    [[ -z "${line}" || "${line}" == '#'* ]] && continue
    [[ "${line}" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || die "${file}: line ${n} is not KEY=value"
    [[ "${BASH_REMATCH[1]}" == OWNER_CIDRS ]] || die "${file}: line ${n}: unknown key ${BASH_REMATCH[1]}"
    [[ "${found}" == 0 ]] || die "${file}: line ${n}: OWNER_CIDRS is set twice"
    found=1
    value="${BASH_REMATCH[2]}"
  done <"${file}"
  [[ -n "${value}" ]] || die "${file}: OWNER_CIDRS is missing or empty"
  out=$(printf '%s' "${value}" | python3 -I -c '
import ipaddress, json, re, sys
cidrs = []
for i, e in enumerate(sys.stdin.read().split(","), 1):
    e = e.strip()
    try:
        if not re.fullmatch(r"[0-9A-Fa-f:.]+/[0-9]{1,3}", e):
            raise ValueError
        net = ipaddress.ip_network(e, strict=False)
        if net.prefixlen < (24 if net.version == 4 else 56):
            raise ValueError
    except ValueError:
        print(i)
        sys.exit(1)
    cidrs.append(e)
print(json.dumps(cidrs, separators=(",", ":")))') || die "${file}: OWNER_CIDRS entry ${out:-?} is not an IPv4 CIDR from /24 to /32 or an IPv6 CIDR from /56 to /128 (the world and broad blocks are refused)"
  export TF_VAR_owner_cidrs="${out}"
}

# Run directly, this file is only a library.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  usage() {
    cat <<'EOS'
Usage: source scripts/lib/ovh-env.sh
       then: ovh_env_load FILE
             ovh_owner_cidrs_load FILE

A library: ovh_env_load reads the OVHcloud OpenStack credentials file (mode 600, the eight OS_* keys, each once) as data and exports
them; a failure names the key or the line, never a value. Source it; it does nothing when run. See docs/operations/scripts.md.
EOS
    help_common
  }
  parse_args "$@"
  usage_error "this is a library: source it from a script"
fi
