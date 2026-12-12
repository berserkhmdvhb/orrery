#!/usr/bin/env bash
# ovh-allowlist-check.sh: does the OVHcloud load balancer enforce its allow-list? Proved before any server exists.
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck source=lib/ovh-env.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/ovh-env.sh"
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOS'
ovh-allowlist-check.sh: does the load balancer's allow-list really keep everyone else out? Run it once, before the first servers.

Usage: ORRERY_ENV=ovh scripts/ovh-allowlist-check.sh [-q]      (make ovh-allowlist-check ORRERY_ENV=ovh)
       scripts/ovh-allowlist-check.sh -h

The nodes have no public address: the load balancer's listeners, each limited to your OWNER_CIDRS, are the only way in. This
proves OVHcloud enforces that limit, with no server behind it. In order:
  1. the preflight, then one confirmation, then `tofu apply` with with_servers=false (the network, the router, the load balancer, its
     floating IP, the listeners, pools and monitors; no server, port, volume or member). A plan that deletes anything is refused: with
     servers up, with_servers=false would remove them.
  2. from this computer, every listener port (6443, 80, 443, 50001, 50002, 50003) on the floating IP must answer: connect, or be
     refused. Both mean the packet reached the load balancer. A port that is silent or not testable is retried until
     the ORRERY_ALLOWLIST_SETTLE deadline (a just-attached floating IP takes a few seconds to route); still silent then, it fails. A port this computer cannot test
     (no route, network unreachable) is a separate ✗ naming only a reason word; it never counts as an answer, and it never blames OVHcloud.
  3. it applies owner_cidrs = 192.0.2.1/32 (an address that is not yours) through the same listeners-only guard as `make ovh-firewall`.
     Every port must now stay silent for 5 s. A port that answers exits 1 with "OVHcloud does not enforce the load balancer's allow-list:
     do not create servers."
  4. it applies your real OWNER_CIDRS again, on every way out after step 3 began (a trap), and every port must answer again.
One ✓ or ✗ line per port and phase. The floating IP and your addresses are never printed. It never runs the image script: the image ID
is a placeholder.

Environment:
  ORRERY_ALLOWLIST_SETTLE   seconds phases 2 and 4 keep retrying a port that does not answer, one deadline per phase (default 120)
  ORRERY_ALLOWLIST_PAUSE    seconds between two tries of a port (default 5)
  ORRERY_ENV                must be ovh
  ORRERY_YES=1              answer the confirmation
  ORRERY_PREFLIGHT          the preflight script (tests; default scripts/preflight-ovh.sh)
  ORRERY_ALLOWLIST_CONNECT  the connect command (tests): it is run as COMMAND HOST PORT; exit 0 means connected and exit 124 silent
                            (timed out). Another exit is answered when its stderr says "Connection refused", else an error: "No route
                            to host" (no-route), "Network is unreachable" (unreachable) or anything else (other). Default: timeout 5 bash -c 'exec 3<>/dev/tcp/HOST/PORT'
Examples:
  ORRERY_ENV=ovh make ovh-allowlist-check
EOS
  help_common
}
parse_args "$@"
[[ $# -eq 0 ]] || usage_error "no argument expected, got: $*"
[[ "${ORRERY_ENV}" == ovh ]] || {
  fail "ovh-allowlist-check needs ORRERY_ENV=ovh (it checks the OVHcloud load balancer, not the laptop)"
  summary
}
settle="${ORRERY_ALLOWLIST_SETTLE:-120}" pause="${ORRERY_ALLOWLIST_PAUSE:-5}"
[[ "${settle}" =~ ^[0-9]+$ ]] || usage_error "ORRERY_ALLOWLIST_SETTLE must be a non-negative integer (seconds), got: ${settle}"
[[ "${pause}" =~ ^[0-9]+$ ]] || usage_error "ORRERY_ALLOWLIST_PAUSE must be a non-negative integer (seconds), got: ${pause}"
settle=$((10#${settle})) pause=$((10#${pause}))
require_lab
need_cmd jq

ports=(6443 80 443 50001 50002 50003) # the listeners of ovh/main.tf: 3 shared pools, then 1 Talos pool per node
testnet='owner_cidrs=["192.0.2.1/32"]'
api=""
restore_needed=0

# connect_port PORT: 0 when the load balancer answered (connected, or "Connection refused"), 1 when it stayed silent (timeout, exit 124),
# 2 when this computer could not test it (no route, network unreachable, anything else; CONNECT_REASON holds a fixed word).
# The address is never printed: the command's stderr carries it, so it is matched here and never shown.
connect_port() {
  local rc=0 err
  CONNECT_REASON=""
  if [[ -n "${ORRERY_ALLOWLIST_CONNECT:-}" ]]; then
    err=$("${ORRERY_ALLOWLIST_CONNECT}" "${api}" "$1" 2>&1 >/dev/null) || rc=$?
  else
    # shellcheck disable=SC2016 # $1 and $2 are for the inner bash
    err=$(timeout 5 bash -c 'exec 3<>/dev/tcp/$1/$2' _ "${api}" "$1" 2>&1 >/dev/null) || rc=$?
  fi
  [[ "${rc}" -ne 124 ]] || return 1
  [[ "${rc}" -ne 0 ]] || return 0
  case "${err}" in
    *"Connection refused"*) return 0 ;;
    *"No route to host"*) CONNECT_REASON=no-route ;;
    *"Network is unreachable"*) CONNECT_REASON=unreachable ;;
    *) CONNECT_REASON=other ;;
  esac
  return 2
}

# check_ports LABEL answer|silent: one ✓ or ✗ line per port; returns 1 when a port did not behave as expected or could not be tested.
# PORT_ERRORS counts the ports that could not be tested (not an answer of OVHcloud's); PORT_WRONG the ports that behaved otherwise.
# A floating IP that was just attached is not routed for a few seconds: its first port can stay silent (or have no route) while the rest
# already answer. So with `answer`, a port that did not answer is retried every ORRERY_ALLOWLIST_PAUSE s until one deadline shared by the
# call (ORRERY_ALLOWLIST_SETTLE s after it starts); past it every port still gets one try. The last try decides the line.
# `silent` is single-shot: phase 2 proved the address reachable, so an answer under TEST-NET is definitive.
check_ports() {
  local label="$1" want="$2" p got bad=0 tries start="${SECONDS}" deadline=$((SECONDS + settle))
  PORT_ERRORS=0 PORT_WRONG=0
  for p in "${ports[@]}"; do
    tries=0
    while :; do
      tries=$((tries + 1))
      got=answer
      connect_port "${p}" || { [[ $? -eq 1 ]] && got=silent || got=error; }
      [[ "${want}" == answer && "${got}" != answer && "${SECONDS}" -lt "${deadline}" ]] || break
      sleep "${pause}"
    done
    if [[ "${got}" == error ]]; then
      fail "${label}: could not test port ${p} from this computer (${CONNECT_REASON})"
      PORT_ERRORS=$((PORT_ERRORS + 1))
      bad=1
    elif [[ "${got}" == "${want}" ]]; then
      if [[ "${want}" == silent ]]; then
        pass "${label}: port ${p} stays silent for 5 s"
      elif [[ "${tries}" -gt 1 ]]; then
        pass "${label}: port ${p} answers (after $((SECONDS - start)) s)"
      else
        pass "${label}: port ${p} answers"
      fi
    else
      if [[ "${want}" == answer ]]; then
        fail "${label}: port ${p} stayed silent until the ${settle} s deadline (${tries} $([[ "${tries}" -eq 1 ]] && echo try || echo tries))"
      else
        fail "${label}: port ${p} answered"
      fi
      PORT_WRONG=$((PORT_WRONG + 1))
      bad=1
    fi
  done
  [[ "${bad}" == 0 ]]
}

# apply_listeners [TOFU-ARGS...]: plan with with_servers=false through the listeners-only guard, then apply that plan.
apply_listeners() {
  ovh_plan_listeners_only "${plan_dir}" -var with_servers=false "$@" || return 1
  [[ "${OVH_PLAN_CHANGES}" == 0 ]] || run "${here}/tofu.sh" ovh apply "${plan_dir}/plan" || return 1
}

# restore: the real OWNER_CIDRS again (the listeners-only plan without the TEST-NET variable); only when phase 3 has begun.
restore() {
  [[ "${restore_needed}" == 1 ]] || return 0
  step "restore your real addresses"
  if apply_listeners; then
    restore_needed=0
    ok "your real addresses are back on the listeners"
  else
    err "could not restore your addresses on the listeners: run make ovh-firewall now"
    return 1
  fi
}
# The EXIT trap: restore on every way out, then common.sh's own cleanup, with the original exit code.
on_exit() {
  local rc=$?
  trap - ERR
  set +e
  (restore) || true
  (exit "${rc}")
  _on_exit
  exit "${rc}"
}
trap on_exit EXIT

banner "ovh-allowlist-check" "preflight, apply without servers, ports answer, TEST-NET silences them, restore"
export TF_VAR_image_id=unchanged-placeholder
plan_dir=$(mktemp -d)
cleanup_add "${plan_dir}"

step "preflight"
run "${ORRERY_PREFLIGHT:-${here}/preflight-ovh.sh}"
confirm "apply the OVHcloud network and load balancer without servers, then limit the listeners to a TEST-NET address and back?"

step "phase 1: apply with_servers=false"
ovh_plan "${plan_dir}" -var with_servers=false
deletes=$(jq -r '.resource_changes[]? | select(.change.actions | index("delete")) | "\(.address) (\(.change.actions | join(",")))"' "${plan_dir}/plan.json") ||
  die "could not read the plan (tofu show -json)"
if [[ -n "${deletes}" ]]; then
  while IFS= read -r line; do fail "the plan would delete ${line}: with servers up this check would remove them; nothing was applied"; done <<<"${deletes}"
  summary
fi
run "${here}/tofu.sh" ovh apply "${plan_dir}/plan"
api=$("${here}/tofu.sh" ovh output -json api_address | jq -r '. // empty')
[[ -n "${api}" ]] || die "the floating IP is not in the state (tofu output api_address)"

step "phase 2: every listener answers from this computer"
check_ports "phase 2" answer || {
  fail "a listener is silent for your own address: nothing was changed; see troubleshooting (allow-list check)"
  summary
}

step "phase 3: the listeners allow only 192.0.2.1/32; every port must stay silent"
restore_needed=1
apply_listeners -var "${testnet}" || summary
if ! check_ports "phase 3" silent; then
  # One port that answered is proof enough, even when others could not be tested.
  if [[ "${PORT_WRONG}" -gt 0 ]]; then
    fail "OVHcloud does not enforce the load balancer's allow-list: do not create servers."
  else
    fail "phase 3 is not proven: some ports could not be tested from this computer (a fault of this computer's network, not OVHcloud's)"
  fi
  summary
fi

step "phase 4: restore, every port answers again"
restore
check_ports "phase 4" answer || summary
summary "the load balancer enforces the allow-list"
