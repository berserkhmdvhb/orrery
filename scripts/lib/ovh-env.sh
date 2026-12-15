#!/usr/bin/env bash
# shellcheck shell=bash
# Needs lib/common.sh: sourced here when the caller has not.
# shellcheck source=common.sh
[[ -n "$(type -t ok)" ]] || source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
# ovh_env::load FILE: read the OVHcloud OpenStack credentials file and export its eight OS_* keys (docs/operations/scripts.md).
# The file is data: it is never sourced or evaluated, a value is taken literally (no quotes stripped, no expansion), and a failure
# names the key or the line number, never a value. It must have mode 600. Nothing is exported unless the whole file is valid.
OVH_ENV_KEYS=(OS_AUTH_URL OS_IDENTITY_API_VERSION OS_USER_DOMAIN_NAME OS_PROJECT_DOMAIN_NAME OS_PROJECT_ID OS_USERNAME OS_PASSWORD OS_REGION_NAME)
ovh_env::load() {
  local file="$1" line n=0 key k ok
  local -A seen=()
  need_secret_file "${file}" "ORRERY_OVH_OPENSTACK_ENV_FILE names another path"
  while IFS= read -r line || [[ -n "${line}" ]]; do
    n=$((n + 1))
    [[ -z "${line}" || "${line}" == '#'* ]] && continue
    [[ "${line}" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || die "$(display_path "${file}"): line ${n} is not NAME=value"
    key="${BASH_REMATCH[1]}"
    ok=0
    for k in "${OVH_ENV_KEYS[@]}"; do [[ "${k}" == "${key}" ]] && ok=1; done
    [[ "${ok}" == 1 ]] || die "$(display_path "${file}"): line ${n}: unknown key ${key}"
    [[ -z "${seen[${key}]+x}" ]] || die "$(display_path "${file}"): line ${n}: ${key} is set twice"
    seen[${key}]="${BASH_REMATCH[2]}"
  done <"${file}"
  for k in "${OVH_ENV_KEYS[@]}"; do
    [[ -n "${seen[${k}]:-}" ]] || die "$(display_path "${file}"): ${k} is missing or empty"
  done
  for k in "${OVH_ENV_KEYS[@]}"; do
    export "${k}=${seen[${k}]}"
  done
  redaction::add "${seen[OS_PASSWORD]}" "${seen[OS_USERNAME]}" "${seen[OS_PROJECT_ID]}" "${seen[OS_AUTH_URL]}"
}

# ovh_env::load_owner_cidrs FILE: read OWNER_CIDRS (the owner's addresses, comma separated) from the owner file and export it as TF_VAR_owner_cidrs,
# a JSON list. The file is data (mode 600, only that key, once). Each entry is an IPv4 CIDR from /24 to /32 or an IPv6 CIDR from /56 to
# /128: 0.0.0.0/0, ::/0 and anything broader is refused. A failure names the key, the line or the entry's position, never a value:
# the value is the owner's address.
ovh_env::load_owner_cidrs() {
  local file="$1" line n=0 value="" found=0 out
  need_secret_file "${file}" "ORRERY_OVH_ENV_FILE names another path"
  while IFS= read -r line || [[ -n "${line}" ]]; do
    n=$((n + 1))
    [[ -z "${line}" || "${line}" == '#'* ]] && continue
    [[ "${line}" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || die "$(display_path "${file}"): line ${n} is not NAME=value"
    [[ "${BASH_REMATCH[1]}" == OWNER_CIDRS ]] || die "$(display_path "${file}"): line ${n}: unknown key ${BASH_REMATCH[1]}"
    [[ "${found}" == 0 ]] || die "$(display_path "${file}"): line ${n}: OWNER_CIDRS is set twice"
    found=1
    value="${BASH_REMATCH[2]}"
  done <"${file}"
  [[ -n "${value}" ]] || die "$(display_path "${file}"): OWNER_CIDRS is missing or empty"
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
print(json.dumps(cidrs, separators=(",", ":")))') || die "$(display_path "${file}"): OWNER_CIDRS entry ${out:-?} is not an IPv4 CIDR from /24 to /32 or an IPv6 CIDR from /56 to /128 (the world and broad blocks are refused)"
  export TF_VAR_owner_cidrs="${out}"
  while IFS= read -r line; do redaction::add "${line}" "${line%%/*}"; done < <(jq -r '.[]' <<<"${out}")
}

# ovh_env::load_security_group: read ORRERY_OVH_SECURITY_GROUP_ENABLED (1, the default, or 0; is_on's values) and export TF_VAR_security_group_enabled
# (true or false). The old OVH_SECURITY_GROUP=on|off still works as 1|0 until RENAMES_END, with a ⚠. Anything else is exit 2.
# Off: no orrery-private group, the ports get the project's default one.
ovh_env::load_security_group() {
  if [[ -n "${OVH_SECURITY_GROUP+x}" ]]; then
    case "${OVH_SECURITY_GROUP}" in
      on) OVH_SECURITY_GROUP=1 ;;
      off) OVH_SECURITY_GROUP=0 ;;
      *) usage_error "OVH_SECURITY_GROUP must be on or off; it is now ORRERY_OVH_SECURITY_GROUP_ENABLED=1 or 0" ;;
    esac
  fi
  env_rename OVH_SECURITY_GROUP ORRERY_OVH_SECURITY_GROUP_ENABLED
  if is_on ORRERY_OVH_SECURITY_GROUP_ENABLED 1; then export TF_VAR_security_group_enabled=true; else export TF_VAR_security_group_enabled=false; fi
}

# ovh_env::plan DIR [TOFU-ARGS...]: `tofu plan -out` of the ovh root into DIR (plan, plan.json). Needs ORRERY_ENV=ovh and the image ID in the environment.
ovh_env::plan() {
  local dir="$1" tofu_sh
  shift
  tofu_sh="$(dirname "${BASH_SOURCE[0]}")/../tofu.sh"
  # explicit returns: the callers use this in `||` and `if`, where errexit is off, and a failed plan must never read as "no changes"
  "${tofu_sh}" ovh plan -input=false -out="${dir}/plan" "$@" >&2 || return 1
  "${tofu_sh}" ovh show -json "${dir}/plan" >"${dir}/plan.json" || return 1
}

# ovh_env::plan_listeners_only DIR [TOFU-ARGS...]: ovh_env::plan, then the guard: every resource change must be a listener (openstack_lb_listener_v2).
# It prints the address and actions of each change, never a value. Returns 0 (ovh_plan_changes holds the number of changes, 0 for none) or
# 1 after a ✗ for every other change. The caller confirms and applies exactly DIR/plan.
ovh_env::plan_listeners_only() {
  local dir="$1" changes type addr actions
  ovh_env::plan "$@" || die "tofu plan failed: nothing was applied"
  # One line per change: address and actions. Never a value.
  changes=$(jq -r '.resource_changes[]? | select(.change.actions != ["no-op"] and .change.actions != ["read"]) | "\(.type)\t\(.address)\t\(.change.actions | join(","))"' "${dir}/plan.json") ||
    die "could not read the plan (tofu show -json)"
  ovh_plan_changes=0
  [[ -n "${changes}" ]] || return 0
  local bad=0
  while IFS=$'\t' read -r type addr actions; do
    ovh_plan_changes=$((ovh_plan_changes + 1))
    case "${type}" in
      openstack_lb_listener_v2) info "change: ${addr} (${actions})" ;;
      *)
        fail "the plan also changes ${addr} (${actions}): this is not an allow-list change; nothing was applied (use make machines-up)"
        bad=1
        ;;
    esac
  done <<<"${changes}"
  [[ "${bad}" == 0 ]]
}

# Run directly, this file is only a library.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  ovh_env::usage() {
    cat <<'EOS'
Usage: source scripts/lib/ovh-env.sh
       then: ovh_env::load FILE
             ovh_env::load_owner_cidrs FILE

A library: ovh_env::load reads the OVHcloud OpenStack credentials file (mode 600, the eight OS_* keys, each once) as data and exports
them; a failure names the key or the line, never a value. Source it; it does nothing when run. See docs/operations/scripts.md.
EOS
    help_common
  }
  library_direct_run ovh_env::usage "$@"
fi
