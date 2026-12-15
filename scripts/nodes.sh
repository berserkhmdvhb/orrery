#!/usr/bin/env bash
# Planned node operations: take a node out of the cluster safely (cordon, move the database, empty Longhorn, drain, leave etcd, delete
# the Node), or reboot one drained.
# Usage: scripts/nodes.sh [-q] remove NODE
# Environment: ORRERY_NODE_TIMEOUT_SECONDS, ORRERY_NODE_POLL_SECONDS
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
use_lib rolling

usage() {
  cat <<'EOS'
nodes.sh: take a node out of the running cluster, or reboot one (a lab script: it needs libvirt and declines to run in CI).

Usage: scripts/nodes.sh [-q] remove NODE
       scripts/nodes.sh [-q] reboot --node NODE
       scripts/nodes.sh -h

remove NODE   NODE is an orrery- node of the cluster. In this order:
                1. cordon;
                2. if NODE holds the primary of the database app-db, kubectl cnpg promote the other instance, and wait until it is the
                   primary, app-db-rw has its address and the Cluster is healthy;
                3. if NODE holds a database instance, kubectl cnpg destroy it, so CloudNativePG rebuilds the instance on another
                   node; wait until NODE holds none and the Cluster has 2 ready instances again;
                4. Longhorn: allowScheduling false and evictionRequested true on NODE's node; wait until NODE holds no replica;
                5. label NODE orrery.lab/maintenance and wait, at most 30 s, until another node holds the Gateway's L2 lease;
                6. kubectl drain (daemonsets ignored, emptyDir deleted, 10 minutes);
                7. if NODE is a control plane, talosctl reset --graceful on it, which leaves etcd;
                8. kubectl delete node, and delete Longhorn's node.
              It refuses (✗, exit 1, nothing changed) when NODE is not an orrery- node of the cluster, when NODE is the last etcd
              member, when another etcd member is unhealthy, or when another Node is NotReady.
              The VM stays: remove it with `make up NODES_FILE=<a nodes file without NODE>`.

reboot --node NODE   the planned reboot (the old positional NODE works until 2027-01-15, with a ⚠), the same per-node sequence as a Talos upgrade (scripts/lib/rolling.sh): the same pre-checks (every
              node Ready, every etcd member healthy, every Application Healthy; ✗ and nothing changed otherwise), then
                1. if NODE holds the primary of app-db, kubectl cnpg promote a ready instance on another node, and wait until it is the
                   primary, app-db-rw has its address and the Cluster is healthy;
                2. label NODE orrery.lab/maintenance (the L2 policy excludes it) and wait, at most 30 s, until another node holds the
                   Gateway's L2 announcement lease; ✗ naming the cause when it does not move;
                3. kubectl drain;
                4. talosctl reboot --wait;
                5. wait for the Node to be Ready and every etcd member healthy;
                6. kubectl uncordon, then remove the label.
              Reboot only this way: a bare `talosctl reboot` is the drill for an unplanned reboot. If a run stops after the drain, the
              error names the node left cordoned: re-run, or `kubectl uncordon NODE`; it names the label too when it is left.

It asks you to type yes first (ORRERY_YES=1 answers). DRY_RUN=1 prints the commands that change something (the ▶ lines), runs none
and does not wait. Reads still run. It uses ~/.local/state/orrery/<env>/kubeconfig and talosconfig.

Environment:
  ORRERY_YES=1        answer the confirmation
  ORRERY_NODE_TIMEOUT_SECONDS seconds each wait (database, Longhorn) may take before it fails (default 600)
  ORRERY_NODE_POLL_SECONDS    seconds between polls (default 5)
Examples:
  scripts/nodes.sh remove orrery-cp2
  scripts/nodes.sh reboot --node orrery-cp1
  ORRERY_YES=1 scripts/nodes.sh remove orrery-cp3
EOS
  help_common
}
parse_args "$@"
set -- "${args[@]}"
sub="${1:-}"
case "${sub}" in
  remove) [[ $# -eq 2 ]] || usage_error "${sub} takes one NODE" ;;
  reboot)
    if [[ $# -eq 3 && "$2" == --node ]]; then
      set -- reboot "$3"
    else
      [[ $# -ge 2 ]] || usage_error "reboot needs --node NODE (with make: NODE=NODE)"
      [[ $# -eq 2 && "$2" != -* ]] || usage_error "reboot takes --node NODE"
      renamed_warn "reboot NODE" "reboot --node NODE"
    fi
    ;;
  '') usage_error "a subcommand is required" ;;
  *) usage_error "unknown subcommand: ${sub}" ;;
esac
node="$2"
need_lab
run_log_start "nodes-${sub}"

state_dir=$(orrery_state_dir)
# kubectl plugins (kubectl-cnpg) shell out to a plain kubectl, which ignores --kubeconfig: no tool may fall back to the default cluster.
export KUBECONFIG="${state_dir}/kubeconfig" TALOSCONFIG="${state_dir}/talosconfig"
use_kubeconfig "${state_dir}/kubeconfig"
CNPG=(kubectl-cnpg --kubeconfig "${state_dir}/kubeconfig")
readonly -a TALOSCTL=(talosctl --talosconfig "${state_dir}/talosconfig")
timeout="${ORRERY_NODE_TIMEOUT_SECONDS:-600}"
poll="${ORRERY_NODE_POLL_SECONDS:-5}"
db="app-db"
db_ns=app
lh=longhorn-system

# decline TEXT: one ✗ line, the result line, exit 1: nothing has changed yet.
decline() {
  fail "$1"
  summary
}
# wait_for DESCRIPTION CMD...: poll CMD until it succeeds, for at most ORRERY_NODE_TIMEOUT_SECONDS seconds.
wait_for() {
  local what="$1" deadline=$((SECONDS + timeout))
  shift
  dry && return 0
  until "$@"; do
    [[ "${SECONDS}" -lt "${deadline}" ]] || die "timed out after ${timeout}s waiting until ${what}" 124
    sleep "${poll}"
  done
  ok "${what}"
}

run_banner "nodes ${sub}"
env_lock "nodes-${sub}"
banner "nodes ${sub}" "${node}"
[[ "${node}" == orrery-* ]] || decline "${node} is not an orrery- node"
need_cluster

if [[ "${sub}" == reboot ]]; then
  rolling::load_cluster
  [[ -n "$(rolling::ip_of "${node}")" ]] || decline "${node} is not a node of this cluster"
  rerun_hint="scripts/nodes.sh reboot --node ${node}"
  exit_hook_add rolling::left_cordoned # sees the run's status in $?; a signal runs it too
  rolling::precheck_cluster
  confirm "This reboots ${node}: it is drained (the database primary moves off it first), rebooted, and uncordoned when it is back."
  # shellcheck disable=SC2329 # called by name from rolling::roll_node
  reboot_node() {
    local ep
    ep=$(talos_endpoint "$2")
    run "${TALOSCTL[@]}" --nodes "$1" --endpoints "${ep}" reboot --wait
  }
  rolling::roll_node "${node}" "reboot" "" true reboot_node
  summary "${node} is rebooted and back in the cluster"
  exit 0
fi

# The Nodes: "name ip Ready-status" per line, and which of them are control planes.
table=$(run_read "${KC[@]}" get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.addresses[?(@.type=="InternalIP")].address}{" "}{range .status.conditions[?(@.type=="Ready")]}{.status}{end}{"\n"}{end}')
cps=$(run_read "${KC[@]}" get nodes -l node-role.kubernetes.io/control-plane -o name | sed 's#^node/##')
[[ -n "$(rolling::ip_of "${node}")" ]] || decline "${node} is not a node of this cluster"
while read -r n _ st; do
  [[ "${n}" == "${node}" || "${st}" == True ]] || decline "the node ${n} is NotReady (is ${st:-unknown}); bring it back or remove it first"
done <<<"${table}"
is_cp=0
grep -qx "${node}" <<<"${cps}" && is_cp=1

# etcd: the members, read through a control plane other than NODE (NODE itself when it is the only one).
via=$(grep -vx "${node}" <<<"${cps}" | head -n 1 || true)
via_ip=$(rolling::ip_of "${via:-${node}}")
via_ep=$(talos_endpoint "${via_ip}")
members=$(run_read "${TALOSCTL[@]}" --nodes "${via_ip}" --endpoints "${via_ep}" etcd members | grep -oE 'orrery-[A-Za-z0-9]+' | sort -u)
others=$(grep -vx "${node}" <<<"${members}" || true)
[[ "${is_cp}" -eq 0 || -n "${others}" ]] || decline "${node} is the last etcd member"
for m in ${others}; do
  m_ip=$(rolling::ip_of "${m}")
  m_ep=""
  [[ -z "${m_ip}" ]] || m_ep=$(talos_endpoint "${m_ip}")
  if [[ -z "${m_ip}" ]] || ! run_read "${TALOSCTL[@]}" --nodes "${m_ip}" --endpoints "${m_ep}" etcd status >/dev/null 2>&1; then
    decline "the etcd member ${m} is unhealthy"
  fi
done
ok "${node} may leave: every other node is Ready and every other etcd member answers"

leaves=""
[[ "${is_cp}" -eq 0 ]] || leaves="taken out of etcd, "
confirm "This removes ${node} from the cluster: it is cordoned, its data moved off, drained, ${leaves}and deleted."

step "cordon"
run "${KC[@]}" cordon "${node}"

# The database: app-db's instances and the primary (no Cluster: skip).
pods=$(run_read "${KC[@]}" -n "${db_ns}" get pods -l "cnpg.io/cluster=${db}" -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.nodeName}{"\n"}{end}' 2>/dev/null || true)
inst=$(awk -v n="${node}" '$2 == n {print $1}' <<<"${pods}" | head -n 1)
if [[ -n "${inst}" ]]; then
  rolling::switch_primary "${node}"
  step "destroy the instance ${inst}: CloudNativePG rebuilds it on another node"
  run "${CNPG[@]}" -n "${db_ns}" destroy "${db}" "${inst}"
  db_rebuilt() {
    retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" -n "${db_ns}" get pods -l "cnpg.io/cluster=${db}" -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.nodeName}{"\n"}{end}' | awk -v n="${node}" '$2 == n {f = 1} END {exit f}' &&
      [[ "$(retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" -n "${db_ns}" get cluster.postgresql.cnpg.io "${db}" -o jsonpath='{.status.readyInstances}')" == 2 ]]
  }
  wait_for "${db} holds no instance on ${node} and has 2 ready instances" db_rebuilt
else
  ok "${node} holds no ${db} instance"
fi

# Longhorn: no new replicas on the node, and the ones it has rebuilt elsewhere.
if run_read "${KC[@]}" -n "${lh}" get nodes.longhorn.io "${node}" -o name >/dev/null 2>&1; then
  step "Longhorn: evict the replicas of ${node}"
  run "${KC[@]}" -n "${lh}" patch nodes.longhorn.io "${node}" --type merge -p '{"spec":{"allowScheduling":false,"evictionRequested":true}}'
  lh_empty() { [[ -z "$(retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" -n "${lh}" get replicas.longhorn.io -o jsonpath='{range .items[?(@.spec.nodeID=="'"${node}"'")]}{.metadata.name}{"\n"}{end}')" ]]; }
  wait_for "Longhorn holds no replica on ${node}" lh_empty
else
  ok "${node} has no Longhorn node"
fi

rolling::l2_handoff "${node}"
step "drain"
run "${KCW[@]}" drain "${node}" --ignore-daemonsets --delete-emptydir-data --timeout=10m

if [[ "${is_cp}" -eq 1 ]]; then
  step "leave etcd"
  n_ip=$(rolling::ip_of "${node}")
  n_ep=$(talos_endpoint "${n_ip}")
  run "${TALOSCTL[@]}" --nodes "${n_ip}" --endpoints "${n_ep}" reset --graceful
fi

step "delete the Node"
run "${KCW[@]}" delete node "${node}"
run "${KCW[@]}" -n "${lh}" delete nodes.longhorn.io "${node}" --ignore-not-found
summary "${node} is removed from the cluster (its VM stays: make up NODES_FILE=<a file without it>)"
