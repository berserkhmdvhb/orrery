#!/usr/bin/env bash
# Start the nodes in nodes.json that are not running. The preflight runs only if one needs starting, and sizes memory for those nodes.
# Usage: scripts/start.sh [-q]
# Environment: ORRERY_PREFLIGHT_FILE, ORRERY_START_TIMEOUT_SECONDS (tests only)
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
use_lib post
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOS'
start.sh: start the node VMs that are not running (a lab script: it needs libvirt and refuses to run in CI).

Usage: scripts/start.sh [-q]
       scripts/start.sh -h

Reads the nodes from nodes.json. A node already running is left alone. If any node needs starting, the preflight runs first,
sized for those nodes, and a failing preflight stops the start with its exit code. Then each node is started.
After a start it waits (up to 15 minutes, one progress line) until the API server answers, every node is Ready and every Pod is
Running and Ready, or Succeeded; then it prints a ✓. On the timeout it prints a ⚠ naming what is not ready and still exits 0: the lab
runs, the add-ons are late (make status shows them). With no kubeconfig it does not wait.

Environment:
  ORRERY_PREFLIGHT_FILE  the preflight script (default: scripts/preflight.sh; the tests set a stub)
  ORRERY_START_TIMEOUT_SECONDS  the wait's limit (default 900); honoured only under bats, refused (exit 2) anywhere else
Examples:
  make start
  DRY_RUN=1 scripts/start.sh
EOS
  help_common
}
parse_args "$@"
[ ${#args[@]} -eq 0 ] || usage_error "no arguments expected, got: ${args[*]}"
# ORRERY_START_TIMEOUT_SECONDS is a test seam: refused before anything is started when bats is not running the script
[[ -z "${ORRERY_START_TIMEOUT_SECONDS:-}" || -n "${BATS_TEST_FILENAME:-}" ]] || die "${G_FAIL} ORRERY_START_TIMEOUT_SECONDS is a test seam and is refused outside the tests" 2
need_local
need_lab
need_cmd python3

run_banner "start"
banner "start" "node VMs"
nodes=$(python3 -I -c 'import json,sys; print(*json.load(open(sys.argv[1])))' "${NODES_FILE}")

todo=()
errf=$(mktemp)
cleanup_add "${errf}"
for n in ${nodes}; do
  state=0
  out=$("${here}/virt.sh" domstate "${n}" 2>"${errf}") || state=$?
  # An undefined domain ("failed to get domain") is not running; any other domstate error is fatal.
  if [ "${state}" -ne 0 ]; then
    case $(<"${errf}") in
      *"failed to get domain"*) out=off ;;
      *)
        fail "${n}: virsh domstate failed: $(<"${errf}")"
        exit 1
        ;;
    esac
  fi
  if [ "${out}" = running ]; then
    ok "${n} is already running"
  else
    todo+=("${n}")
  fi
done
[ "${#todo[@]}" -gt 0 ] || {
  summary "every node is running"
  exit 0
}

# wait_ready_pods: after the start, poll (15 s apart, 15 min at most) until the API answers, every node is Ready and every Pod is Running and Ready, or
# Succeeded. A timeout is a ⚠ that names what is not ready, never a failure: the lab runs, the add-ons are late.
wait_ready_pods() {
  local kc limit=900 deadline waiting_on='' rows n st
  ! dry || return 0
  kc="$(orrery_state_dir)/kubeconfig"
  if [[ ! -f "${kc}" ]]; then
    info "no kubeconfig yet ($(display_path "${kc}") is missing; make cluster-up writes it): not waiting for the add-ons"
    return 0
  fi
  [[ -z "${ORRERY_START_TIMEOUT_SECONDS:-}" ]] || limit=${ORRERY_START_TIMEOUT_SECONDS}
  use_kubeconfig "${kc}"
  deadline=$((SECONDS + limit))
  info "waiting up to $(((limit + 59) / 60)) min for the API server, the nodes and every Pod to be Ready (make status shows them while you wait)"
  while :; do
    waiting_on=''
    if ! run_read "${KC[@]}" --request-timeout=10s get --raw /readyz >/dev/null 2>&1; then
      waiting_on="the API server does not answer yet"
    elif ! rows=$(retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{range .status.conditions[?(@.type=="Ready")]}{.status}{end}{"\n"}{end}' 2>/dev/null); then
      waiting_on="the nodes cannot be listed"
    else
      while read -r n st; do
        [[ -z "${n}" || "${st}" == True ]] || waiting_on+="node/${n} "
      done <<<"${rows}"
      [[ -z "${waiting_on}" ]] || waiting_on="nodes not Ready: ${waiting_on% }"
      [[ -n "${waiting_on}" || -n "${rows//[$' \t\n']/}" ]] || waiting_on="no node is listed"
    fi
    if [[ -z "${waiting_on}" ]]; then
      if ! _post::pods_read; then
        waiting_on="the pods cannot be listed"
      elif [[ -n "${_POST_PODS_BAD}" ]]; then
        waiting_on="pods not Ready: $(paste -sd' ' <<<"${_POST_PODS_BAD}")"
      else
        ok "the nodes are Ready and every Pod is Running and Ready, or Succeeded (${_POST_PODS_OK})"
        return 0
      fi
    fi
    [[ "${SECONDS}" -lt "${deadline}" ]] || break
    sleep 15
  done
  alert "the lab runs, but the add-ons are late: after $(((limit + 59) / 60)) min ${waiting_on}; make status shows them, and they usually come up on their own"
}

step "preflight for ${todo[*]}"
"${ORRERY_PREFLIGHT_FILE:-${here}/preflight.sh}" "${todo[@]}" || exit $?
step "starting ${todo[*]}"
for n in "${todo[@]}"; do run "${here}/virt.sh" start "${n}"; done
wait_ready_pods
summary "started ${#todo[@]} node(s)"
