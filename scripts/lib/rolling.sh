# shellcheck shell=bash disable=SC2154,SC2034,SC2329 # KC, KCW, TALOSCTL, db, wait_for... are the caller's; order and cordoned are read by it; rolling::roll_node's helpers are called by name
# Needs lib/common.sh: sourced here when the caller has not.
# shellcheck source=common.sh
[[ -n "$(type -t ok)" ]] || source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
# renamed in task 10c: the old name works until RENAMES_END, with a ⚠
env_rename ORRERY_L2_TIMEOUT ORRERY_L2_TIMEOUT_SECONDS
# The per-node sequence of a planned disruption, shared by scripts/upgrade.sh (a Talos upgrade) and scripts/nodes.sh (reboot, remove): the
# standard maintenance order, moving what users depend on off the node before it is drained (records/0003-upgrades.md, U1): the same
# pre-checks, switch the database primary over explicitly, hand the Gateway's L2 announcement to another node, drain, the disruptive
# command, wait until the node is back, uncordon, remove the maintenance label.
# The caller defines KC and KCW (use_kubeconfig), CNPG, TALOSCTL, state_dir, db, db_ns, wait_for, decline and rerun_hint (the command that resumes a stopped run).

# The Nodes: "name ip Ready-status kubelet-version" per line, in the order of the address plan; the control planes by name.
rolling::nodes_table() { retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.addresses[?(@.type=="InternalIP")].address}{" "}{range .status.conditions[?(@.type=="Ready")]}{.status}{end}{" "}{.status.nodeInfo.kubeletVersion}{"\n"}{end}'; }
rolling::load_cluster() {
  table=$(rolling::nodes_table)
  cps=$(run_read "${KC[@]}" get nodes -l node-role.kubernetes.io/control-plane -o name | sed 's#^node/##')
  order=$(yq -r '.[].name' "${HOSTS_FILE}" | grep -Fx -f <(awk '{print $1}' <<<"${table}"))
}
rolling::ip_of() { awk -v n="$1" '$1 == n {print $2}' <<<"${table}"; }
# rolling::via NODE: a control plane other than NODE (NODE itself when it is the only one): the endpoint that stays up while NODE reboots.
rolling::via() { grep -vx "$1" <<<"${cps}" | head -n 1 || true; }

# _rolling::etcd_check: succeeds when every control plane is an etcd member that answers; else prints the first that is not and fails.
_rolling::etcd_check() {
  local first members m ip ep
  first=$(head -n 1 <<<"${cps}")
  ip=$(rolling::ip_of "${first}")
  ep=$(talos_endpoint "${ip}")
  members=$(retry --attempts 1 --timeout 30 -- run_read "${TALOSCTL[@]}" --nodes "${ip}" --endpoints "${ep}" etcd members | grep -oE 'orrery-[A-Za-z0-9]+' | sort -u)
  for m in ${cps}; do
    ip=$(rolling::ip_of "${m}")
    ep=$(talos_endpoint "${ip}")
    if ! grep -qx "${m}" <<<"${members}" || ! retry --attempts 1 --timeout 30 -- run_read "${TALOSCTL[@]}" --nodes "${ip}" --endpoints "${ep}" etcd status >/dev/null 2>&1; then
      printf '%s' "${m}"
      return 1
    fi
  done
}
# rolling::precheck_cluster: nothing changes unless the cluster is whole.
rolling::precheck_cluster() {
  local n st app health bad
  while read -r n _ st _; do
    [[ "${st}" == True ]] || decline "the node ${n} is NotReady (is ${st:-unknown}); bring it back first"
  done <<<"${table}"
  bad=$(_rolling::etcd_check) || decline "the etcd member ${bad} is unhealthy"
  while read -r app health; do
    [[ "${health}" == Healthy ]] || decline "the Application ${app} is ${health:-unknown}, not Healthy"
  done < <(run_read "${KC[@]}" -n argocd get applications.argoproj.io -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.health.status}{"\n"}{end}')
  ok "every node is Ready, every etcd member answers and every Application is Healthy"
}
# _rolling::db_pods: "pod node ready" per instance of the database (nothing when there is no Cluster).
_rolling::db_pods() { retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" -n "${db_ns}" get pods -l "cnpg.io/cluster=${db}" -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.nodeName}{" "}{range .status.conditions[?(@.type=="Ready")]}{.status}{end}{"\n"}{end}' 2>/dev/null; }
# _rolling::db_settled: the database Cluster reports a healthy state and no Longhorn volume is degraded or faulted (a detached volume reports
# unknown and does not count). A read that fails is not settled, so the wait goes on instead of passing. Nothing to wait for without a database.
_rolling::db_settled() {
  local phase vols
  [[ -n "$(_rolling::db_pods)" ]] || return 0
  phase=$(retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" -n "${db_ns}" get cluster.postgresql.cnpg.io "${db}" -o jsonpath='{.status.phase}') || return 1
  [[ "${phase}" == "Cluster in healthy state" ]] || return 1
  vols=$(retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" -n longhorn-system get volumes.longhorn.io -o jsonpath='{range .items[*]}{.status.robustness}{"\n"}{end}') || return 1
  ! grep -qxE 'degraded|faulted' <<<"${vols}"
}
_rolling::db_primary() { retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" -n "${db_ns}" get cluster.postgresql.cnpg.io "${db}" -o jsonpath='{.status.currentPrimary}' 2>/dev/null; }
# _rolling::primary_node: the node holding the primary of the database (nothing when there is no Cluster).
_rolling::primary_node() {
  local p
  p=$(_rolling::db_primary) || return 0
  _rolling::db_pods | awk -v p="${p}" '$1 == p {print $2}'
}
# rolling::switch_primary NODE: when the primary is on NODE, promote a ready instance on another node and wait until it is the primary, the
# Service ${db}-rw has its address as the ready endpoint and the Cluster reports healthy. Shared by rolling::roll_node and nodes.sh remove.
rolling::switch_primary() {
  local node="$1" p other
  [[ "$(_rolling::primary_node)" == "${node}" ]] || return 0
  p=$(_rolling::db_primary)
  other=$(_rolling::db_pods | awk -v n="${node}" '$2 != n && $3 == "True" {print $1}' | head -n 1)
  [[ -n "${other}" ]] || die "${node} holds the primary ${p} and no ready ${db} instance on another node can take over"
  step "${node}: switch the primary of ${db} from ${p} to ${other}"
  run "${CNPG[@]}" -n "${db_ns}" promote "${db}" "${other}"
  _rolling::new_primary_ready() {
    local ip
    [[ "$(_rolling::db_primary)" == "${other}" ]] || return 1
    ip=$(retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" -n "${db_ns}" get pod "${other}" -o jsonpath='{.status.podIP}')
    [[ -n "${ip}" && "$(retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" -n "${db_ns}" get endpointslices -l "kubernetes.io/service-name=${db}-rw" -o jsonpath='{range .items[*].endpoints[*]}{.addresses[0]}{" "}{.conditions.ready}{"\n"}{end}')" == "${ip} true" ]] || return 1
    [[ "$(retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" -n "${db_ns}" get cluster.postgresql.cnpg.io "${db}" -o jsonpath='{.status.phase}')" == "Cluster in healthy state" ]]
  }
  wait_for "${other} is the primary of ${db}, ${db}-rw points at it and ${db} is healthy" _rolling::new_primary_ready
}

# The Gateway's address is announced by one node (a Cilium L2 announcement lease). The policy (gitops/cilium-config/l2-policy.yaml)
# excludes the nodes that carry this label, so labelling a node moves the announcement before the node is drained.
maint_label="orrery.lab/maintenance"
labeled=""
# _rolling::l2_leases: "lease holder" per L2 announcement lease (the holder is empty while the lease is free).
_rolling::l2_leases() { retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" -n kube-system get leases -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.holderIdentity}{"\n"}{end}' | awk '$1 ~ /^cilium-l2announce-/'; }
# rolling::l2_handoff NODE: label NODE and wait (at most ORRERY_L2_TIMEOUT_SECONDS seconds, default 30) until every L2 lease it held has another holder.
rolling::l2_handoff() {
  local node="$1" held deadline=$((SECONDS + ${ORRERY_L2_TIMEOUT_SECONDS:-30}))
  # The leases NODE holds are read before the label: Cilium frees a lease the moment its holder stops matching the policy (2026-12-09 live
  # run: within 0.1 s), and another node takes it about 3 s later. Read after the label, a freed lease would look as if NODE held none.
  held=$(_rolling::l2_leases | awk -v n="${node}" '$2 == n {print $1}')
  step "${node}: label it ${maint_label} so another node announces the Gateway's address"
  labeled="${node}"
  run "${KC[@]}" label node "${node}" "${maint_label}=true" --overwrite
  dry && return 0
  # moved: every lease NODE held has a holder, and it is not NODE (a lease it did not hold, such as another Service's, is not waited on)
  _rolling::l2_moved() { ! _rolling::l2_leases | awk -v n="${node}" -v held="${held}" 'BEGIN {split(held, h, "\n"); for (i in h) mine[h[i]] = 1} ($1 in mine) && (NF < 2 || $2 == n) {f = 1} END {exit !f}'; }
  [[ -n "${held}" ]] || {
    ok "${node} holds no L2 announcement lease"
    return 0
  }
  until _rolling::l2_moved; do
    [[ "${SECONDS}" -lt "${deadline}" ]] || die "the L2 lease ${held} is still held by ${node} ${ORRERY_L2_TIMEOUT_SECONDS:-30}s after labelling it ${maint_label}: the policy gitops/cilium-config/l2-policy.yaml must exclude that label, and Cilium must give the lease up" 124
    sleep "$((poll > 1 ? 1 : poll))"
  done
  ok "another node holds ${held}"
}

# The node left cordoned by a run that stopped after its drain: say how to go on.
cordoned=""
rolling::left_cordoned() {
  local rc=$?
  [[ "${rc}" -eq 0 || -z "${cordoned}" ]] ||
    err "${cordoned} is left cordoned (the run stopped after its drain). Re-run ${rerun_hint} to resume, or uncordon it: kubectl --kubeconfig $(display_path "${state_dir}")/kubeconfig uncordon ${cordoned}"
  [[ "${rc}" -eq 0 || -z "${labeled}" ]] ||
    err "${labeled} carries the label ${maint_label} (the L2 policy excludes it from announcing). Re-run ${rerun_hint}, which clears it at the end, or clear it: kubectl --kubeconfig $(display_path "${state_dir}")/kubeconfig label node ${labeled} ${maint_label}-"
  return "${rc}"
}

# rolling::roll_node NODE STEP WAITING EXTRA ACTION: switch the database primary off NODE, hand its L2 announcement to another node, drain it,
# `ACTION IP ENDPOINT` (the command that takes the node down, named STEP), wait until the node is Ready, etcd is healthy and
# `EXTRA IP ENDPOINT` succeeds (WAITING describes it), uncordon, remove the label. ENDPOINT is another control plane, the one that stays up.
rolling::roll_node() {
  local node="$1" label="$2" waiting="$3" extra="$4" action="$5" ip v ep
  ip=$(rolling::ip_of "${node}")
  v=$(rolling::via "${node}")
  ep=$(rolling::ip_of "${v:-${node}}")
  rolling::switch_primary "${node}"
  rolling::l2_handoff "${node}"
  step "${node}: drain"
  cordoned="${node}"
  run "${KCW[@]}" drain "${node}" --ignore-daemonsets --delete-emptydir-data --timeout=10m
  _rolling::no_primary() { [[ "$(_rolling::primary_node)" != "${node}" ]]; }
  wait_for "no ${db} primary is on ${node}" _rolling::no_primary
  step "${node}: ${label}"
  "${action}" "${ip}" "${ep}"
  _rolling::node_back() {
    local st
    st=$(rolling::nodes_table | awk -v n="${node}" '$1 == n {print $3}') || return 1
    [[ "${st}" == True ]] && _rolling::etcd_check >/dev/null && "${extra}" "${ip}" "${ep}"
  }
  wait_for "${node} is Ready, etcd is healthy${waiting}" _rolling::node_back
  step "${node}: uncordon"
  run "${KC[@]}" uncordon "${node}"
  cordoned=""
  step "${node}: remove the label ${maint_label}"
  run "${KC[@]}" label node "${node}" "${maint_label}-"
  labeled=""
  # The next node may hold the primary and needs a ready replica to take over: a replica still rejoining (and its Longhorn volume
  # rebuilding) after this node's reboot stopped the 2026-12-09 U5 run at its third node.
  wait_for "${db} is healthy and no Longhorn volume is degraded or faulted" _rolling::db_settled
}

# Run directly, this file is only a library.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  rolling::usage() {
    cat <<'EOS'
Usage: source scripts/lib/rolling.sh

The per-node sequence shared by scripts/upgrade.sh and scripts/nodes.sh: rolling::precheck_cluster, rolling::roll_node (primary switched over, L2
announcement handed off, drain, the disruptive command, wait, uncordon, label removed), rolling::switch_primary and rolling::l2_handoff. Source it after common.sh; it does nothing when run.
EOS
    help_common
  }
  library_direct_run rolling::usage "$@"
fi
