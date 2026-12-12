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

# Run directly, this file is only a library.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  usage() {
    cat <<'EOS'
Usage: source scripts/lib/ovh-env.sh
       then: ovh_env_load FILE

A library: ovh_env_load reads the OVHcloud OpenStack credentials file (mode 600, the eight OS_* keys, each once) as data and exports
them; a failure names the key or the line, never a value. Source it; it does nothing when run. See docs/operations/scripts.md.
EOS
    help_common
  }
  parse_args "$@"
  usage_error "this is a library: source it from a script"
fi
