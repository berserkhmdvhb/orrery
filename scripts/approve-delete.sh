#!/usr/bin/env bash
# Lets one protected object be deleted: writes the deletion guard's approval on it, waits, and takes the approval back.
# Usage: scripts/approve-delete.sh [-q] KIND NAME [NAMESPACE]
# Environment: ORRERY_ENV, ORRERY_KUBECONFIG_FILE, ORRERY_APPROVE_HOLD_SECONDS, ORRERY_APPROVE_POLL_SECONDS
# Exit codes: 0 done, 1 the approval could not be written or taken back, 2 misuse or a guard refused (nothing was changed), 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS'
approve-delete.sh: the approval of one deletion that the deletion guard asks for (a lab script: it needs the cluster and refuses to
run in CI). Runbook: docs/operations/deletion-guard.md.

Usage: scripts/approve-delete.sh [-q] KIND NAME [NAMESPACE]
       make approve-delete KIND=KIND NAME=NAME [NAMESPACE=NAMESPACE]

It shows the object, asks for its name typed out, and writes the approval: the object's UID and the time. It then waits while you
delete the object yourself; it never deletes anything. It takes the approval back when you press Enter, when you stop it, and after
one hour. It needs a terminal, and your user name in `approvers` of gitops/values/deletion-guard.yaml.

Environment:
  ORRERY_ENV                    local (the default) or ovh: picks the kubeconfig
  ORRERY_KUBECONFIG_FILE        another kubeconfig than the environment's
  ORRERY_APPROVE_HOLD_SECONDS   how long it waits, at most 3600 (the default)
  ORRERY_APPROVE_POLL_SECONDS   seconds between looks at the object (default 5)
Examples:
  make approve-delete KIND=application NAME=kyverno NAMESPACE=argocd
  make approve-delete KIND=namespace NAME=openbao
EOS
  help_common
}
parse_args "$@"
[[ ${#args[@]} -eq 2 || ${#args[@]} -eq 3 ]] || usage_error "takes KIND, NAME and, for an object in a namespace, NAMESPACE"
kind=${args[0]} object=${args[1]} namespace=${args[2]:-}
[[ "${kind}" =~ ^[A-Za-z][A-Za-z0-9.-]*$ ]] || die "KIND is a kind as kubectl takes it, as application or pvc" 2
for v in "${object}" "${namespace:-x}"; do
  [[ "${v}" =~ ^[a-z0-9][a-z0-9._:-]*$ ]] || die "NAME and NAMESPACE are names of one object, not options" 2
done
hold=3600
[[ "${ORRERY_APPROVE_HOLD_SECONDS:-}" =~ ^[0-9]{1,4}$ ]] && ((ORRERY_APPROVE_HOLD_SECONDS < hold)) && hold=${ORRERY_APPROVE_HOLD_SECONDS}
poll="${ORRERY_APPROVE_POLL_SECONDS:-5}"
run_banner "approve delete"
[[ -t 0 ]] || die "it needs a terminal: the object's name is typed by hand" 2
KUBECONFIG_FILE="${ORRERY_KUBECONFIG_FILE:-$(orrery_state_dir)/kubeconfig}"
need_lab cluster
need_cmd kubectl jq
need_file "${KUBECONFIG_FILE}" "" "run: make up"
use_kubeconfig "${KUBECONFIG_FILE}"
need_cluster "${KUBECONFIG_FILE}"
# a closed terminal must not end the script before the approval is taken back
trap '' PIPE

prefix=lodestar-platform.github.io
object_json="$(run_read "${KC[@]}" get "${kind}" "${object}" ${namespace:+-n "${namespace}"} -o json)" || die "no such object here: nothing was changed" 2
IFS=$'\t' read -r shown resource uid age protected namespace <<<"$(jq -r --arg label "${prefix}/protected" '
  [.kind, (.kind | ascii_downcase) + (if .apiVersion | contains("/") then "." + (.apiVersion | split("/")[0]) else "" end), .metadata.uid,
   ((now - (.metadata.creationTimestamp | fromdateiso8601)) | if . >= 86400 then "\(. / 86400 | floor)d" elif . >= 3600 then "\(. / 3600 | floor)h" else "\(. / 60 | floor)m" end),
   (.metadata.labels[$label] != null | tostring), (.metadata.namespace // "")] | @tsv' <<<"${object_json}")"
# a Deployment can be a switch of the guard, which needs no label
[[ "${protected}" == true || "${shown}" == Deployment ]] ||
  die "it is not protected (no label ${prefix}/protected): delete it without an approval" 2
target=("${resource}" "${object}")
[[ -z "${namespace}" ]] || target+=(-n "${namespace}")
printf 'cluster: %s\nkind: %s\nname: %s\nnamespace: %s\nUID: %s\nage: %s\n' \
  "$(display_path "${KUBECONFIG_FILE}")" "${shown}" "${object}" "${namespace:-(cluster-wide)}" "${uid}" "${age}" >&2
# count ARG...: how many objects `kubectl get` lists, or that it is unknown
count() {
  local out
  out="$(run_read "${KC[@]}" get "$@" -o name 2>/dev/null)" || {
    printf 'count unknown'
    return 0
  }
  grep -c . <<<"${out}" || true
}
# what goes along with these two, before anybody types a name
case ${shown} in
  CustomResourceDefinition)
    alert "every object of this kind goes too, protected ones included, and the guard is not asked for them"
    printf 'Objects of the kind, in all namespaces: %s\n' "$(count "${object}" --all-namespaces)" >&2
    ;;
  Namespace)
    alert "everything in this namespace goes"
    printf 'Protected volume claims in it (each needs an approval of its own): %s\n' "$(count persistentvolumeclaims -n "${object}" -l "${prefix}/protected")" >&2
    ;;
esac
if dry; then
  run "${KC[@]}" annotate "${target[@]}" --overwrite "${prefix}/delete-approved=${uid}" "${prefix}/delete-approved-at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  info "DRY_RUN: no approval was written"
  exit 0
fi
_prompt "Type the object's name to approve its deletion: "
typed=''
IFS= read -r typed || true
[[ "${typed}" == "${object}" ]] || die "the name was not typed: nothing was changed" 2

# --- the approval, and its end ------------------------------------------------------------------------------------------------
written=0
printf -v cluster 'kubectl --kubeconfig %q' "${KUBECONFIG_FILE}"
back="${cluster} annotate ${target[*]} ${prefix}/delete-approved- ${prefix}/delete-approved-at-"
# take_back: once. It also runs from the exit trap, where the terminal may be gone.
take_back() {
  [[ "${written}" == 1 ]] || return 0
  written=0
  if run "${KC[@]}" annotate "${target[@]}" "${prefix}/delete-approved-" "${prefix}/delete-approved-at-" >/dev/null; then
    info "the approval is taken back" || :
    return 0
  fi
  err "the approval could not be taken back (the guard's job does it after an hour). By hand:" || :
  printf '  %s\n' "${back}" >&2 || :
  return 1
}
exit_hook_add take_back
# set before the write: a signal during it must still take it back
written=1
run "${KC[@]}" annotate "${target[@]}" --overwrite "${prefix}/delete-approved=${uid}" "${prefix}/delete-approved-at=$(date -u +%Y-%m-%dT%H:%M:%SZ)" >/dev/null ||
  die "the approval was not confirmed (above)" # it may be stored: the end of the script takes it back
ok "approved: it holds until $(date -u -d "@$(($(date -u +%s) + hold))" +%H:%M:%S) UTC at the latest"
printf 'Now delete it, in another terminal (or confirm the prune in Argo CD):\n  %s delete %s\nThis waits. When you are done, or to take the approval back now, press Enter.\n' \
  "${cluster}" "${target[*]}" >&2

end=$((SECONDS + hold))
while ((SECONDS < end)); do
  rc=0
  IFS= read -r -t "${poll}" || rc=$?
  # 0: Enter. Above 128: the time of this round is over. Else the terminal is closed.
  ((rc > 128)) || break
  if now="$(run_read "${KC[@]}" get "${target[@]}" --ignore-not-found -o 'jsonpath={.metadata.uid} {.metadata.deletionTimestamp}' 2>/dev/null)"; then
    now_uid='' deleting=''
    read -r now_uid deleting <<<"${now}" || true
    if [[ "${now_uid}" != "${uid}" ]]; then
      written=0
      pass "${resource} ${object} is gone"
      summary
      exit 0
    fi
    if [[ -n "${deleting}" ]]; then
      written=0
      pass "${resource} ${object} is being deleted"
      summary
      exit 0
    fi
  fi
done
take_back || exit 1
summary "nothing was deleted by this script"
