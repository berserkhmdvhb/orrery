#!/usr/bin/env bash
# The OpenBao policies and login roles of the services and add-ons in gitops/openbao/projects.yaml, written out as the ConfigMaps of the config job.
# Usage: scripts/openbao-render.sh [-q] [--check] [PROJECTS_FILE OUT_DIR]
# Environment: none of its own (DRY_RUN and NO_COLOR are shared)
# Exit codes: 0 done, 1 the generated files are not up to date, 2 misuse or the input is refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS'
openbao-render.sh: the OpenBao policies and login roles of the services and add-ons, as files. It reads no cluster.

Usage: scripts/openbao-render.sh [-q] [--check] [PROJECTS_FILE OUT_DIR]
       scripts/openbao-render.sh -h

Reads gitops/openbao/projects.yaml and writes gitops/openbao/generated/:
  config-files.yaml   the ConfigMap openbao-config-files: an index with the number of names, and for each name its policy
                      (NAME.hcl), its role (NAME.role.json) and the role as OpenBao reads it back (NAME.expect)
  config-script.yaml  the ConfigMap openbao-config-script: scripts/openbao-apply.sh, which the config job runs
  snapshot-script.yaml  the ConfigMap openbao-snapshot-script: scripts/openbao-snapshot.sh, which the snapshot job runs
config-files.yaml also holds the snapshot job's policy and role, bao-snapshot (bao-snapshot.policy, .role, .readback).
Per service and environment: app-<service>-<env> for the namespace <service>-<env>, reading apps/data/<service>/<env>/*; with a
database also app-<service>-<env>-db for the namespace <service>-<env>-db, reading apps/data/<service>/<env>/db-password only.
A service with one environment and no database may name its namespace (key namespace) instead of <service>-<env>.
Per add-on (the list addons: name, namespace, serviceAccount): app-<name> for that namespace, reading platform/data/<name>/* only.
The ServiceAccount is external-secrets: the config job can write no role for another one.

--check  write nothing; exit 1 when the files in OUT_DIR differ from what the input gives (CI: make gitops-lint).

Refused with the entry named: a name or namespace outside ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ or over 40 characters (a generated
namespace: over 63), an unknown or missing key, another ServiceAccount than external-secrets, two entries that give the same name,
and two that give the same namespace.

Environment:
  none of its own (the shared DRY_RUN and NO_COLOR apply)
Exit codes:
  0    done, or the files are up to date
  1    --check: the files are not up to date
  2    misuse, or the input is refused (nothing is written)
EOS
  help_common
}
check=0
script_opt() {
  [[ "$1" == --check ]] || return 1
  check=1
}
parse_args "$@"
set -- "${args[@]}"
case $# in
  0) projects="${REPO_ROOT}/gitops/openbao/projects.yaml" out="${REPO_ROOT}/gitops/openbao/generated" ;;
  2) projects=$1 out=$2 ;;
  *) usage_error "takes no argument, or PROJECTS_FILE and OUT_DIR" ;;
esac
need_cmd yq

# bad_input MESSAGE: the input is wrong; nothing was written.
bad_input() { die "${projects##*/}: $1" 2; }
# ask QUERY: yq over the input.
ask() { yq "$1" "${projects}" || bad_input "cannot be read as YAML"; }
# name_of WHERE QUERY: sets name to the string at QUERY, checked as a name (service, environment, add-on, namespace).
name_of() {
  local v re='^"([a-z0-9]([a-z0-9-]*[a-z0-9])?)"$'
  v="$(ask "$2 | @json")"
  [[ "${v}" =~ ${re} ]] || bad_input "$1: the name ${v} is refused (lowercase letters, digits and inner hyphens)"
  name="${BASH_REMATCH[1]}"
  [[ ${#name} -le 40 ]] || bad_input "$1: the name ${name} is longer than 40 characters"
}

[[ -f "${projects}" ]] || bad_input "no such file"
[[ "$(ask tag)" == '!!map' && "$(ask 'keys | sort | join(",")')" =~ ^(addons,)?services$ && "$(ask '.services | tag')" == '!!seq' ]] ||
  bad_input "want the key services, with a list (an empty one is services: []), and at most the key addons beside it"
[[ "$(ask '.addons // [] | tag')" == '!!seq' ]] || bad_input "addons is a list"

declare -A policy_path=() namespace_of=() entry_of=() in_namespace=()
# add NAME NAMESPACE PATH ENTRY
add() {
  [[ -z "${entry_of[$1]:-}" ]] || bad_input "$4 and ${entry_of[$1]} give the same name $1"
  [[ ${#2} -le 63 ]] || bad_input "$4: the namespace $2 is longer than 63 characters"
  # one namespace, one login: two would let its ServiceAccount read both
  [[ -z "${in_namespace[$2]:-}" ]] || bad_input "$4 and ${in_namespace[$2]} give the same namespace $2"
  in_namespace[$2]=$4
  entry_of[$1]=$4 namespace_of[$1]=$2 policy_path[$1]=$3
}
count="$(ask '.services | length')"
for ((i = 0; i < count; i++)); do
  q=".services[${i}]"
  keys=''
  [[ "$(ask "${q} | tag")" != '!!map' ]] || keys="$(ask "${q} | keys | sort | join(\",\")")"
  [[ "${keys}" == database,environments,name || "${keys}" == database,environments,name,namespace ]] ||
    bad_input "entry $((i + 1)): want the keys name, environments and database, and at most namespace"
  name_of "entry $((i + 1))" "${q}.name"
  service="${name}"
  database="$(ask "${q}.database | tag + \" \" + (. | tostring)")"
  [[ "${database}" == '!!bool true' || "${database}" == '!!bool false' ]] || bad_input "service ${service}: database is true or false"
  envs="$(ask "${q}.environments | length")"
  [[ "$(ask "${q}.environments | tag")" == '!!seq' && "${envs}" -gt 0 ]] || bad_input "service ${service}: environments is a list of at least one"
  namespace=''
  if [[ "${keys}" == *namespace ]]; then
    [[ "${envs}" -eq 1 && "${database}" == '!!bool false' ]] || bad_input "service ${service}: namespace goes with one environment and database: false"
    name_of "service ${service}" "${q}.namespace"
    namespace="${name}"
  fi
  for ((j = 0; j < envs; j++)); do
    name_of "service ${service}" "${q}.environments[${j}]"
    ns="${service}-${name}" entry="service ${service}, environment ${name}"
    add "app-${ns}" "${namespace:-${ns}}" "apps/data/${service}/${name}/*" "${entry}"
    [[ "${database}" != '!!bool true' ]] || add "app-${ns}-db" "${ns}-db" "apps/data/${service}/${name}/db-password" "${entry} (database)"
  done
done
count="$(ask '.addons // [] | length')"
for ((i = 0; i < count; i++)); do
  q=".addons[${i}]"
  [[ "$(ask "${q} | tag")" == '!!map' && "$(ask "${q} | keys | sort | join(\",\")")" == name,namespace,serviceAccount ]] ||
    bad_input "add-on $((i + 1)): want exactly the keys name, namespace and serviceAccount"
  name_of "add-on $((i + 1))" "${q}.name"
  addon="${name}"
  name_of "add-on ${addon}" "${q}.namespace"
  ns="${name}"
  name_of "add-on ${addon}" "${q}.serviceAccount"
  [[ "${name}" == external-secrets ]] || bad_input "add-on ${addon}: the ServiceAccount is external-secrets (the config job can write no other role)"
  add "app-${addon}" "${ns}" "platform/data/${addon}/*" "add-on ${addon}"
done
names=()
[[ ${#entry_of[@]} -eq 0 ]] || mapfile -t names < <(printf '%s\n' "${!entry_of[@]}" | LC_ALL=C sort)

# config_map NAME: the head of a ConfigMap.
config_map() {
  printf '# Generated by scripts/openbao-render.sh from gitops/openbao/projects.yaml. Do not edit: change the input and render again.\n'
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: %s\n  namespace: openbao\ndata:\n' "$1"
}
# block KEY: stdin as a literal block under data.
block() {
  printf '  %s: |\n' "$1"
  sed 's/^\(.\)/    \1/'
}
# expect_role NAME NAMESPACE [ACCOUNT]: every field of the role as `bao read -format=json` gives it, without spaces and newlines. A role with
# anything else (a second namespace, a namespace selector, a period, another policy) differs from it.
expect_role() {
  printf '{"alias_name_source":"serviceaccount_uid","audience":"openbao","bound_service_account_names":["%s"],' "${3:-external-secrets}"
  printf '"bound_service_account_namespace_selector":"","bound_service_account_namespaces":["%s"],"token_bound_cidrs":[],' "$2"
  printf '"token_explicit_max_ttl":0,"token_max_ttl":600,"token_no_default_policy":false,"token_num_uses":0,"token_period":0,'
  printf '"token_policies":["%s"],"token_strictly_bind_ip":false,"token_ttl":600,"token_type":"default"}\n' "$1"
}
files_map() {
  local n
  config_map openbao-config-files
  {
    printf 'count %s\n' "${#names[@]}"
    [[ ${#names[@]} -eq 0 ]] || printf '%s\n' "${names[@]}"
  } | block index
  for n in "${names[@]}"; do
    printf 'path "%s" { capabilities = ["read"] }\n' "${policy_path[${n}]}" | block "${n}.hcl"
    printf '{"bound_service_account_names":["external-secrets"],"bound_service_account_namespaces":["%s"],"audience":"openbao","token_policies":["%s"],"token_ttl":"10m","token_max_ttl":"10m"}\n' \
      "${namespace_of[${n}]}" "${n}" | block "${n}.role.json"
    expect_role "${n}" "${namespace_of[${n}]}" | block "${n}.expect"
  done
  # The snapshot job's own login, always there. Other keys than the services': the index counts services only.
  printf 'path "sys/storage/raft/snapshot" { capabilities = ["read"] }\n' | block bao-snapshot.policy
  printf '{"bound_service_account_names":["bao-snapshot"],"bound_service_account_namespaces":["openbao"],"audience":"openbao","token_policies":["bao-snapshot"],"token_ttl":"10m","token_max_ttl":"10m"}\n' |
    block bao-snapshot.role
  expect_role bao-snapshot openbao bao-snapshot | block bao-snapshot.readback
}
script_map() {
  config_map openbao-config-script
  block openbao-apply.sh <"${REPO_ROOT}/scripts/openbao-apply.sh"
}
snapshot_script_map() {
  config_map openbao-snapshot-script
  block openbao-snapshot.sh <"${REPO_ROOT}/scripts/openbao-snapshot.sh"
}

tmp="$(mktemp -d)"
cleanup_add "${tmp}"
files_map >"${tmp}/config-files.yaml"
script_map >"${tmp}/config-script.yaml"
snapshot_script_map >"${tmp}/snapshot-script.yaml"
if [[ "${check}" == 1 ]]; then
  stale="$(diff -r "${tmp}" "${out}" 2>&1)" || {
    printf '%s\n' "${stale}" >&2
    die "the generated files are not up to date: run scripts/openbao-render.sh and commit the result"
  }
  pass "the generated OpenBao files are up to date (${#names[@]} policies and roles)"
elif dry; then
  summary "DRY_RUN: would write ${#names[@]} policies and roles to $(display_path "${out}")"
  exit 0
else
  mkdir -p "${out}"
  cp "${tmp}/config-files.yaml" "${tmp}/config-script.yaml" "${tmp}/snapshot-script.yaml" "${out}/"
  pass "wrote ${#names[@]} policies and roles to $(display_path "${out}")"
fi
summary
