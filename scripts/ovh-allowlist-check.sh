#!/usr/bin/env bash
# ovh-allowlist-check.sh: does the OVHcloud load balancer enforce its allow-list? Proved before any server exists.
# Usage: ORRERY_ENV=ovh scripts/ovh-allowlist-check.sh [-q]      (make ovh-allowlist-check ORRERY_ENV=ovh)
# Environment: ORRERY_ALLOWLIST_SETTLE_SECONDS, ORRERY_ALLOWLIST_PAUSE_SECONDS, ORRERY_ALLOWLIST_RESTORE_TRIES, ORRERY_ALLOWLIST_RESTORE_PAUSE_SECONDS, ORRERY_PREFLIGHT_FILE, ORRERY_OVH_ENV_FILE, ORRERY_ALLOWLIST_CONNECT
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
use_lib ovh-env
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOS'
ovh-allowlist-check.sh: does the load balancer's allow-list really keep everyone else out? Run it once, before the first servers.

Usage: ORRERY_ENV=ovh scripts/ovh-allowlist-check.sh [-q]      (make ovh-allowlist-check ORRERY_ENV=ovh)
       scripts/ovh-allowlist-check.sh -h

The nodes have no public address: the load balancer's listeners, each limited to your OWNER_CIDRS, are the only way in. This
proves OVHcloud enforces that limit, with no server behind it. In order:
  1. the preflight, then one confirmation, then `tofu apply` with servers_enabled=false (the network, the router, the load balancer, its
     floating IP, the listeners, pools and monitors; no server, port, volume or member). A plan that deletes anything is refused: with
     servers up, servers_enabled=false would remove them.
  2. from this computer, every listener port (6443, 80, 443, 50001, 50002, 50003) on the floating IP must answer: connect, or be
     refused. Both mean the packet reached the load balancer. A port that is silent or not testable is retried until
     the ORRERY_ALLOWLIST_SETTLE_SECONDS deadline (a just-attached floating IP takes a few seconds to route); still silent then, it fails. A port this computer cannot test
     (no route, network unreachable) is a separate ✗ naming only a reason word; it never counts as an answer, and it never blames OVHcloud.
  3. it applies owner_cidrs = 192.0.2.1/32 (an address that is not yours) through the same listeners-only guard as `make ovh-firewall`:
     the value goes through a temporary owner file (mode 600) read by both the plan and the apply. It then reads every listener's
     allow-list back from the state: only when all six hold exactly 192.0.2.1/32 are the ports judged; else "phase 3 is not proven".
     Every port must now stay silent for 5 s. A port that answers exits 1 with "OVHcloud does not enforce the load balancer's allow-list:
     do not create servers."
  4. it applies your real OWNER_CIDRS again, on every way out after step 3 began (a trap), reads the listeners back (none may still hold
     only 192.0.2.1/32), and every port must answer again.
One ✓ or ✗ line per port and phase. The floating IP and your addresses are never printed. It never runs the image script: the image ID
is a placeholder.

Environment:
  ORRERY_ALLOWLIST_SETTLE_SECONDS   seconds phases 2 and 4 keep retrying a port that does not answer, one deadline per phase (default 120)
  ORRERY_ALLOWLIST_PAUSE_SECONDS    seconds between two tries of a port (default 5)
  ORRERY_ALLOWLIST_RESTORE_TRIES  tries of the restore (a transient network or DNS error can fail one apply), a positive integer (default 3)
  ORRERY_ALLOWLIST_RESTORE_PAUSE_SECONDS  seconds between two tries of the restore (default 15)
  ORRERY_ENV                must be ovh
  ORRERY_YES=1              answer the confirmation
  ORRERY_PREFLIGHT_FILE          the preflight script (tests; default scripts/ovh-preflight.sh)
  ORRERY_OVH_ENV_FILE            the owner file with OWNER_CIDRS (default ~/.config/orrery/ovh.env); phase 3 swaps it for a temporary one and puts it back
  ORRERY_ALLOWLIST_CONNECT  the connect command (tests): it is run as COMMAND HOST PORT; exit 0 means connected and exit 124 silent
                            (timed out). Another exit is answered when its stderr says "Connection refused", else an error: "No route
                            to host" (no-route), "Network is unreachable" (unreachable) or anything else (other). Default: timeout 5 bash -c 'exec 3<>/dev/tcp/HOST/PORT'
Examples:
  ORRERY_ENV=ovh make ovh-allowlist-check
EOS
  help_common
}
parse_args "$@"
# renamed in task 10c: the old name works until RENAMES_END, with a ⚠
env_rename ORRERY_ALLOWLIST_SETTLE ORRERY_ALLOWLIST_SETTLE_SECONDS
env_rename ORRERY_ALLOWLIST_PAUSE ORRERY_ALLOWLIST_PAUSE_SECONDS
env_rename ORRERY_ALLOWLIST_RESTORE_PAUSE ORRERY_ALLOWLIST_RESTORE_PAUSE_SECONDS
[[ $# -eq 0 ]] || usage_error "no argument expected, got: $*"
[[ "${ORRERY_ENV}" == ovh ]] || {
  fail "ovh-allowlist-check needs ORRERY_ENV=ovh (it checks the OVHcloud load balancer, not the local environment)"
  (summary) || {
    _SUMMARIZED=1
    exit 2
  } # the result line as before, then the usage code
}
settle="${ORRERY_ALLOWLIST_SETTLE_SECONDS:-120}" pause="${ORRERY_ALLOWLIST_PAUSE_SECONDS:-5}"
[[ "${settle}" =~ ^[0-9]+$ ]] || usage_error "ORRERY_ALLOWLIST_SETTLE_SECONDS must be a non-negative integer (seconds), got: ${settle}"
[[ "${pause}" =~ ^[0-9]+$ ]] || usage_error "ORRERY_ALLOWLIST_PAUSE_SECONDS must be a non-negative integer (seconds), got: ${pause}"
settle=$((10#${settle})) pause=$((10#${pause}))
restore_tries="${ORRERY_ALLOWLIST_RESTORE_TRIES:-3}" restore_pause="${ORRERY_ALLOWLIST_RESTORE_PAUSE_SECONDS:-15}"
[[ "${restore_tries}" =~ ^0*[1-9][0-9]*$ ]] || usage_error "ORRERY_ALLOWLIST_RESTORE_TRIES must be a positive integer, got: ${restore_tries}"
[[ "${restore_pause}" =~ ^[0-9]+$ ]] || usage_error "ORRERY_ALLOWLIST_RESTORE_PAUSE_SECONDS must be a non-negative integer (seconds), got: ${restore_pause}"
restore_tries=$((10#${restore_tries})) restore_pause=$((10#${restore_pause}))
need_lab
need_cmd jq

ports=(6443 80 443 50001 50002 50003) # the listeners of ovh/main.tf: 3 shared pools, then 1 Talos pool per node
testnet_cidr=192.0.2.1/32
api=""
orig_env_set="${ORRERY_OVH_ENV_FILE+1}" orig_env="${ORRERY_OVH_ENV_FILE:-}" # the caller's owner file setting, put back by use_owner_file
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
# already answer. So with `answer`, a port that did not answer is retried every ORRERY_ALLOWLIST_PAUSE_SECONDS s until one deadline shared by the
# call (ORRERY_ALLOWLIST_SETTLE_SECONDS s after it starts); past it every port still gets one try. The last try decides the line.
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

# use_owner_file [FILE]: tofu.sh reads the owner's addresses from ORRERY_OVH_ENV_FILE. With FILE it reads that file; without, the caller's own setting.
use_owner_file() {
  if [[ -n "${1:-}" ]]; then
    export ORRERY_OVH_ENV_FILE="$1"
  elif [[ -n "${orig_env_set}" ]]; then
    export ORRERY_OVH_ENV_FILE="${orig_env}"
  else
    unset ORRERY_OVH_ENV_FILE
  fi
}

# The plan arguments of every apply here: the plan and its verify plan read the same ones.
plan_args=(-var servers_enabled=false)

# apply_listeners [OWNER-FILE]: plan with servers_enabled=false through the listeners-only guard, then apply that plan. Plan and apply both read the
# owner's addresses from OWNER-FILE (the caller's own setting without it): a saved plan's apply refuses an input that differs from the plan's.
apply_listeners() {
  local rc=0
  use_owner_file "${1:-}"
  ovh_env::plan_listeners_only "${plan_dir}" "${plan_args[@]}" || rc=1
  [[ "${rc}" == 1 || "${ovh_plan_changes}" == 0 ]] || { run "${here}/tofu.sh" ovh apply "${plan_dir}/plan" && run "${here}/tofu.sh" ovh verify "${plan_args[@]}"; } || rc=1
  use_owner_file
  return "${rc}"
}

# listeners_read_back: read every api listener's allowed_cidrs from the state (never printed). LISTENERS_HOLD counts the listeners holding exactly
# ["192.0.2.1/32"], LISTENERS_MISSING those not in the state, LISTENERS_FIRST_NOT the first port that does not hold it (empty when all do).
# Returns 1 when the state cannot be read.
listeners_read_back() {
  local state rows port hold
  state=$("${here}/tofu.sh" ovh show -json) || return 1
  # By type only: the root has one listener resource (N6.2), named "api" before the 2026-12-14 move and "this" after it, so this reads both.
  rows=$(jq -r --arg c "${testnet_cidr}" --argjson ports "$(printf '%s\n' "${ports[@]}" | jq -R . | jq -s .)" \
    '[.values.root_module.resources[]? | select(.type == "openstack_lb_listener_v2")] as $l
     | $ports[] as $p | ($l | map(select(.index == $p)) | first) as $x
     | "\($p) \(if $x == null then "x" elif $x.values.allowed_cidrs == [$c] then 1 else 0 end)"' <<<"${state}") || return 1
  LISTENERS_HOLD=0 LISTENERS_MISSING=0 LISTENERS_FIRST_NOT=""
  while read -r port hold; do
    case "${hold}" in
      1) LISTENERS_HOLD=$((LISTENERS_HOLD + 1)) ;;
      x) LISTENERS_MISSING=$((LISTENERS_MISSING + 1)) LISTENERS_FIRST_NOT="${LISTENERS_FIRST_NOT:-${port}}" ;;
      *) LISTENERS_FIRST_NOT="${LISTENERS_FIRST_NOT:-${port}}" ;;
    esac
  done <<<"${rows}"
}

# restore: the real OWNER_CIDRS again (the listeners-only plan without the TEST-NET variable); only when phase 3 has begun.
restore() {
  [[ "${restore_needed}" == 1 ]] || return 0
  step "restore your real addresses"
  local try
  for ((try = 1; try <= restore_tries; try++)); do
    if apply_listeners; then
      restore_needed=0
      ok "your real addresses are back on the listeners"
      return 0
    fi
    [[ "${try}" -eq "${restore_tries}" ]] || {
      warn "restore try ${try} of ${restore_tries} failed; retrying in ${restore_pause} s"
      sleep "${restore_pause}"
    }
  done
  err "could not restore your addresses on the listeners: run make ovh-firewall now"
  return 1
}
# The exit hook: restore on every way out (a signal too); common.sh's _on_exit then closes the run with the original exit code.
exit_hook_add '(restore) || true'

run_banner "ovh-allowlist-check"
banner "ovh-allowlist-check" "preflight, apply without servers, ports answer, TEST-NET silences them, restore"
export TF_VAR_image_id=unchanged-placeholder
plan_dir=$(make_private_dir)
cleanup_add "${plan_dir}"

step "preflight"
run "${ORRERY_PREFLIGHT_FILE:-${here}/ovh-preflight.sh}"
confirm "apply the OVHcloud network and load balancer without servers, then limit the listeners to a TEST-NET address and back?"

step "phase 1: apply servers_enabled=false"
ovh_env::plan "${plan_dir}" "${plan_args[@]}"
deletes=$(jq -r '.resource_changes[]? | select(.change.actions | index("delete")) | "\(.address) (\(.change.actions | join(",")))"' "${plan_dir}/plan.json") ||
  die "could not read the plan (tofu show -json)"
if [[ -n "${deletes}" ]]; then
  while IFS= read -r line; do fail "the plan would delete ${line}: with servers up this check would remove them; nothing was applied"; done <<<"${deletes}"
  summary
fi
run "${here}/tofu.sh" ovh apply "${plan_dir}/plan"
run "${here}/tofu.sh" ovh verify "${plan_args[@]}"
api=$("${here}/tofu.sh" ovh output -json api_address | jq -r '. // empty')
[[ -n "${api}" ]] || die "the floating IP is not in the state (tofu output api_address)"

step "phase 2: every listener answers from this computer"
check_ports "phase 2" answer || {
  fail "a listener is silent for your own address: nothing was changed; see troubleshooting (allow-list check)"
  summary
}

step "phase 3: the listeners allow only 192.0.2.1/32; every port must stay silent"
restore_needed=1
printf 'OWNER_CIDRS=%s\n' "${testnet_cidr}" >"${plan_dir}/testnet-owner.env"
chmod 600 "${plan_dir}/testnet-owner.env"
# No retry here, unlike the restore: the restore is the safety step (it reopens your access); phase 3 is not, and fails closed.
apply_listeners "${plan_dir}/testnet-owner.env" || {
  fail "phase 3 is not proven: the listeners could not be limited to ${testnet_cidr} (tofu apply failed); nothing about OVHcloud's enforcement is known"
  summary
}
if ! listeners_read_back || [[ "${LISTENERS_HOLD}" -ne "${#ports[@]}" ]]; then
  fail "phase 3 is not proven: listener ${LISTENERS_FIRST_NOT:-?} does not hold ${testnet_cidr} after the apply; nothing about OVHcloud's enforcement is known"
  summary
fi
pass "phase 3: all ${#ports[@]} listeners hold only ${testnet_cidr}"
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
restore || {
  fail "phase 4 is not proven: your real addresses could not be restored on the listeners (run make ovh-firewall now)"
  summary
}
if ! listeners_read_back || [[ "${LISTENERS_HOLD}" -ne 0 || "${LISTENERS_MISSING}" -ne 0 ]]; then
  fail "phase 4 is not proven: a listener still holds only ${testnet_cidr} after the restore (run make ovh-firewall now)"
  summary
fi
pass "phase 4: no listener holds only ${testnet_cidr}"
check_ports "phase 4" answer || summary
summary "the load balancer enforces the allow-list"
