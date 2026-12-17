#!/usr/bin/env bash
# What orrery has in libvirt. With domains: the lab (its nodes, network, pool, volumes) and any stray orrery- object as a leftover.
# Without domains: every orrery- network, pool and volume is a leftover (the -data volumes included).
# Volumes are listed only when orrery-pool exists (a missing pool is the clean case). A virsh error is a failure.
# Usage: scripts/status.sh [--check] [-q]
# Environment: none of its own (DRY_RUN and NO_COLOR are shared)
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
use_lib post
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

CHECK=0
script_opt() {
  case $1 in
    --check) CHECK=1 ;;
    *) return 1 ;;
  esac
}
usage() {
  cat <<'EOS'
status.sh: what orrery has in libvirt. While orrery- domains exist (running or shut off) they and their network, pool and volumes
are the lab (✓ lines); an orrery- object that is not the lab's is a leftover. With no domain, every orrery- network, pool and
volume is a leftover, one ⚠ line each.

Usage: scripts/status.sh [--check] [-q]
       scripts/status.sh -h

Volumes are listed when orrery-pool exists; a missing pool is the clean case. If libvirt cannot be listed (unreachable,
or list, net-list or pool-list fails) it prints a failure and exits 1, with or without --check.
Without --check the exit is otherwise 0 (it only reports). With --check it exits 1 when anything is left: the test that
`make down` really cleaned up.

With ORRERY_ENV=ovh it reads the OVHcloud project instead (openstack, read only): the servers and their state, the load balancer members of the Talos
pools, then, once the client files exist, each node's Talos services, the nodes and the Applications, and the image's hw_qemu_guest_agent property. No server
of the lab is one info line, and so is a lab with no ACTIVE server; a failed check makes the exit 1. --check lists what the region still holds (servers,
volumes, ports, load balancers, routers, networks, tagged floating IPs; images are not counted) and exits 1 when anything is left.

Without --check, when at least one node runs and the client files exist, a health section follows: the Talos services, the nodes (every node
Ready), the Argo CD Applications (each Synced and Healthy) and the pods (each Running and Ready, or Succeeded), each a ✓ or a ✗ naming what is wrong; a failed check makes the exit 1. While the API server does not answer, one ✗ says so and the Kubernetes checks are skipped. A pod
that is not ready is a ⚠ while the newest node booted under 15 minutes ago (the add-ons need up to about 10 minutes), a ✗ after. A lab
that is not defined, a stopped lab or missing client files get one info line instead, and no talosctl or kubectl call.

Options:
  --check   exit 1 when a domain or a leftover exists
Examples:
  make status
  scripts/status.sh --check
EOS
  help_common
}
parse_args "$@"
[ ${#args[@]} -eq 0 ] || usage_error "no arguments expected, got: ${args[*]}"

# ovh_status: the OpenStack project's side (ORRERY_ENV=ovh); it ends the script. --check is the teardown read-back, as on the laptop.
ovh_status() {
  local state_dir f maker
  need_lab
  need_cmd openstack jq
  run_banner "status"
  banner "status" "what orrery has in the OVHcloud region"
  _POST_COUNT=1
  if [ "${CHECK}" -eq 1 ]; then
    post::machines_down || :
    summary 'no orrery- leftovers' # the laptop's wording for the same outcome
    exit 0
  fi
  state_dir=$(orrery_state_dir)
  if ! _post::servers_read; then
    :
  elif [ "${_POST_SERVERS_N}" -eq 0 ]; then
    info "no lab in the region (make up builds one)"
  elif [ "${_POST_SERVERS_ACTIVE}" -eq 0 ]; then
    info "the lab is not running: no server is ACTIVE (make machines-up brings it back)"
  else
    post::servers_active || :
    post::pools_online || :
    for f in "${state_dir}/talosconfig:make cluster-up" "${state_dir}/kubeconfig:make cluster-up" "$(orrery_endpoints_file):make machines-up"; do
      maker=${f#*:} f=${f%%:*}
      if [ ! -f "${f}" ]; then
        info "no health section: $(display_path "${f}") is missing (${maker} writes it)"
        f=''
        break
      fi
    done
    if [ -n "${f}" ]; then
      use_kubeconfig "${state_dir}/kubeconfig"
      post::talos_services || :
      if post::api_answers; then
        post::nodes_ready || :
        post::apps_synced || :
        post::pods_ready || :
      fi
    fi
    post::image_agent || :
  fi
  summary 'reported (use --check to fail when anything is left)'
  exit 0
}
[ "${ORRERY_ENV}" != ovh ] || ovh_status
need_local "on ovh, use make ovh-check"
need_lab

run_banner "status"
banner "status" "what orrery has in libvirt"
broken=0 dom='' net='' pool='' vol=''
# find_orrery VAR VIRSH-ARGS...: VAR gets the orrery- lines; a virsh error is a ✗ (once), never a clean answer.
find_orrery() {
  local var=$1 out
  shift
  printf -v "${var}" ''
  [ "${broken}" -eq 0 ] || return 0
  if out=$(run_read "${here}/virt.sh" "$@" 2>/dev/null); then
    printf -v "${var}" '%s' "$(printf '%s\n' "${out}" | grep orrery- || true)"
  else
    broken=1
    fail "libvirt could not be listed (virsh $*)"
  fi
}

find_orrery dom list --all
find_orrery net net-list --all
find_orrery pool pool-list --all
if awk '$1=="orrery-pool"{f=1} END{exit !f}' <<<"${pool}"; then find_orrery vol vol-list --pool=orrery-pool; fi

lab_net=orrery-net lab_pool=orrery-pool
# names_of TEXT: the first column of each line (a network, pool or volume name).
names_of() { awk 'NF{print $1}' <<<"$1"; }
left=0
leftover() {
  alert "leftover $1: $2"
  left=1
} # KIND TEXT
if [ -n "${dom}" ]; then
  left=1
  mapfile -t states < <(awk '$2 ~ /^orrery-/ {s=$3; for(i=4;i<=NF;i++) s=s " " $i; print s}' <<<"${dom}")
  nodes=$(awk '$2 ~ /^orrery-/ {print $2}' <<<"${dom}")
  count=$(wc -l <<<"${nodes}")
  summary_states=''
  while IFS= read -r st; do
    n=0
    for x in "${states[@]}"; do [ "${x}" != "${st}" ] || n=$((n + 1)); done
    summary_states+="${summary_states:+, }${n} ${st}"
  done < <(printf '%s\n' "${states[@]}" | sort -u)
  pass "the lab is defined: ${count} node$([ "${count}" -eq 1 ] || printf s) (${summary_states})"
  info "nodes: $(paste -sd' ' <<<"${nodes}")"
  net_ok=0 pool_ok=0 labvols=0
  while IFS= read -r n; do
    [ -n "${n}" ] || continue
    if [ "${n}" = "${lab_net}" ]; then net_ok=1; else leftover network "${n} ($(awk -v n="${n}" '$1==n{print $2}' <<<"${net}"))"; fi
  done < <(names_of "${net}")
  while IFS= read -r n; do
    [ -n "${n}" ] || continue
    if [ "${n}" = "${lab_pool}" ]; then pool_ok=1; else leftover pool "${n} ($(awk -v n="${n}" '$1==n{print $2}' <<<"${pool}"))"; fi
  done < <(names_of "${pool}")
  while IFS= read -r v; do
    [ -n "${v}" ] || continue
    mine=0
    case "${v}" in orrery-talos-*) mine=1 ;; esac
    while IFS= read -r d; do case "${v}" in "${d}"-*) mine=1 ;; esac done <<<"${nodes}"
    if [ "${mine}" -eq 1 ]; then labvols=$((labvols + 1)); else leftover volume "${v}"; fi
  done < <(names_of "${vol}")
  [ "${net_ok}" -eq 1 ] || alert "the lab's network ${lab_net} is missing"
  [ "${pool_ok}" -eq 1 ] || alert "the lab's pool ${lab_pool} is missing"
  if [ "${net_ok}" -eq 1 ] && [ "${pool_ok}" -eq 1 ]; then
    pass "its network, pool and ${labvols} volume$([ "${labvols}" -eq 1 ] || printf s) are present"
  fi
else
  [ "${broken}" -ne 0 ] || pass 'no orrery- domains'
  while IFS= read -r n; do
    [ -n "${n}" ] && leftover network "${n} ($(awk -v n="${n}" '$1==n{print $2}' <<<"${net}"))"
  done < <(names_of "${net}")
  while IFS= read -r n; do
    [ -n "${n}" ] && leftover pool "${n} ($(awk -v n="${n}" '$1==n{print $2}' <<<"${pool}"))"
  done < <(names_of "${pool}")
  while IFS= read -r v; do
    [ -n "${v}" ] && leftover volume "${v}"
  done < <(names_of "${vol}")
fi
if [ "${broken}" -eq 1 ]; then
  :
elif [ "${left}" -eq 0 ]; then
  pass 'no orrery- leftovers'
elif [ "${CHECK}" -eq 1 ]; then
  fail 'orrery- domains or leftovers remain (see above)'
fi
# The health section: the post-check parts `make cluster-up` and `make gitops-up` use. Not under --check (the teardown read-back).
if [ "${broken}" -eq 0 ] && [ "${CHECK}" -eq 0 ]; then
  running=0
  for x in "${states[@]:-}"; do [ "${x}" != running ] || running=$((running + 1)); done
  state_dir=$(orrery_state_dir)
  if [ -z "${dom}" ]; then
    info "no health section: no lab is defined (make up builds one)"
  elif [ "${running}" -eq 0 ]; then
    info "the lab is stopped: start it with make start to check its health"
  elif [ ! -f "${state_dir}/talosconfig" ] || [ ! -f "${state_dir}/kubeconfig" ]; then
    f=talosconfig
    [ -f "${state_dir}/talosconfig" ] && f=kubeconfig
    info "no health section: $(display_path "${state_dir}/${f}") is missing (make cluster-up writes it)"
  else
    _POST_COUNT=1
    use_kubeconfig "${state_dir}/kubeconfig"
    post::talos_services || :
    if post::api_answers; then
      post::nodes_ready || :
      post::apps_synced || :
      post::pods_ready || :
    fi
  fi
fi
summary 'reported (use --check to fail when anything is left)'
