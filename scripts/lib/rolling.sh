# shellcheck shell=bash disable=SC2154,SC2034,SC2329 # KC, TC, db, wait_for... are the caller's; order and cordoned are read by it; roll_node's helpers are called by name
# Needs lib/common.sh: sourced here when the caller has not.
# shellcheck source=common.sh
[[ -n "$(type -t ok)" ]] || source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
# The per-node sequence of a planned disruption, shared by scripts/upgrade.sh (a Talos upgrade) and scripts/nodes.sh reboot: the same
# pre-checks, then drain, wait until no database primary is on the node, the disruptive command, wait until the node is back, uncordon.
# The caller defines KC, TC, state_dir, db, db_ns, wait_for, decline and rerun_hint (the command that resumes a stopped run).

# The Nodes: "name ip Ready-status kubelet-version" per line, in the order of the address plan; the control planes by name.
nodes_table() { "${KC[@]}" get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.addresses[?(@.type=="InternalIP")].address}{" "}{range .status.conditions[?(@.type=="Ready")]}{.status}{end}{" "}{.status.nodeInfo.kubeletVersion}{"\n"}{end}'; }
load_cluster() {
  table=$(nodes_table)
  cps=$("${KC[@]}" get nodes -l node-role.kubernetes.io/control-plane -o name | sed 's#^node/##')
  order=$(yq -r '.[].name' "${ORRERY_ROOT}/network/hosts.json" | grep -Fx -f <(awk '{print $1}' <<<"${table}"))
}
ip_of() { awk -v n="$1" '$1 == n {print $2}' <<<"${table}"; }
# via NODE: a control plane other than NODE (NODE itself when it is the only one): the endpoint that stays up while NODE reboots.
via() { grep -vx "$1" <<<"${cps}" | head -n 1 || true; }

# etcd_check: succeeds when every control plane is an etcd member that answers; else prints the first that is not and fails.
etcd_check() {
  local first members m ip
  first=$(head -n 1 <<<"${cps}")
  ip=$(ip_of "${first}")
  members=$("${TC[@]}" --nodes "${ip}" --endpoints "${ip}" etcd members | grep -oE 'orrery-[A-Za-z0-9]+' | sort -u)
  for m in ${cps}; do
    ip=$(ip_of "${m}")
    if ! grep -qx "${m}" <<<"${members}" || ! "${TC[@]}" --nodes "${ip}" --endpoints "${ip}" etcd status >/dev/null 2>&1; then
      printf '%s' "${m}"
      return 1
    fi
  done
}
# precheck_cluster: nothing changes unless the cluster is whole.
precheck_cluster() {
  local n st app health bad
  while read -r n _ st _; do
    [[ "${st}" == True ]] || decline "the node ${n} is NotReady (is ${st:-unknown}); bring it back first"
  done <<<"${table}"
  bad=$(etcd_check) || decline "the etcd member ${bad} is unhealthy"
  while read -r app health; do
    [[ "${health}" == Healthy ]] || decline "the Application ${app} is ${health:-unknown}, not Healthy"
  done < <("${KC[@]}" -n argocd get applications.argoproj.io -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.health.status}{"\n"}{end}')
  ok "every node is Ready, every etcd member answers and every Application is Healthy"
}
# primary_node: the node holding the primary of the database (nothing when there is no Cluster).
primary_node() {
  local p
  p=$("${KC[@]}" -n "${db_ns}" get cluster.postgresql.cnpg.io "${db}" -o jsonpath='{.status.currentPrimary}' 2>/dev/null) || return 0
  "${KC[@]}" -n "${db_ns}" get pods -l "cnpg.io/cluster=${db}" -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.nodeName}{"\n"}{end}' | awk -v p="${p}" '$1 == p {print $2}'
}

# The node left cordoned by a run that stopped after its drain: say how to go on.
cordoned=""
left_cordoned() {
  local rc=$?
  [[ "${rc}" -eq 0 || -z "${cordoned}" ]] ||
    err "${cordoned} is left cordoned (the run stopped after its drain). Re-run ${rerun_hint} to resume, or uncordon it: kubectl --kubeconfig ${state_dir}/kubeconfig uncordon ${cordoned}"
  return "${rc}"
}

# roll_node NODE STEP WAITING EXTRA ACTION: drain NODE, wait until the database primary has left it, `ACTION IP ENDPOINT` (the command
# that takes the node down, named STEP), wait until the node is Ready, etcd is healthy and `EXTRA IP ENDPOINT` succeeds (WAITING
# describes it), uncordon. ENDPOINT is another control plane, the one that stays up.
roll_node() {
  local node="$1" label="$2" waiting="$3" extra="$4" action="$5" ip v ep
  ip=$(ip_of "${node}")
  v=$(via "${node}")
  ep=$(ip_of "${v:-${node}}")
  step "${node}: drain"
  cordoned="${node}"
  run "${KC[@]}" drain "${node}" --ignore-daemonsets --delete-emptydir-data --timeout=10m
  no_primary() { [[ "$(primary_node)" != "${node}" ]]; }
  wait_for "no ${db} primary is on ${node}" no_primary
  step "${node}: ${label}"
  "${action}" "${ip}" "${ep}"
  node_back() {
    local st
    st=$(nodes_table | awk -v n="${node}" '$1 == n {print $3}') || return 1
    [[ "${st}" == True ]] && etcd_check >/dev/null && "${extra}" "${ip}" "${ep}"
  }
  wait_for "${node} is Ready, etcd is healthy${waiting}" node_back
  step "${node}: uncordon"
  run "${KC[@]}" uncordon "${node}"
  cordoned=""
}

# Run directly, this file is only a library.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  usage() {
    cat <<'EOS'
Usage: source scripts/lib/rolling.sh

The per-node sequence shared by scripts/upgrade.sh and scripts/nodes.sh reboot: precheck_cluster, roll_node (drain, primary off,
the disruptive command, wait, uncordon). Source it after common.sh; it does nothing when run.
EOS
    help_common
  }
  parse_args "$@"
  usage_error "this is a library: source it from a script"
fi
