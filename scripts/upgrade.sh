#!/usr/bin/env bash
# Rolling upgrades with the app serving: Talos node by node, then Kubernetes.
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS'
upgrade.sh: upgrade Talos node by node, or Kubernetes, with the app serving (a lab script: it needs the cluster and declines to run in CI).

Usage: scripts/upgrade.sh [-q] talos VERSION
       scripts/upgrade.sh [-q] kubernetes VERSION
       scripts/upgrade.sh -h

VERSION must be vX.Y.Z (anything else is refused with ✗, exit 1, before the cluster is read). Both subcommands first refuse (✗,
exit 1, nothing changed) when a Node is NotReady, when an etcd member is unhealthy, when an Argo CD Application is not Healthy, or
when VERSION is a downgrade or more than one minor ahead of a node (its Talos version; its kubelet version for kubernetes). A node
already at VERSION is skipped, so a re-run after a failure resumes. If a run stops after a drain, the error names the node left
cordoned: re-run, or `kubectl uncordon NODE`.

talos VERSION       for each node, in the order of the address plan (network/hosts.json), one at a time:
                      1. kubectl drain (daemonsets ignored, emptyDir deleted, 10 minutes: the options of nodes.sh), then wait until no
                         app-db primary is on the node (CloudNativePG switches over on the drain);
                      2. talosctl upgrade --image factory.talos.dev/installer/<image/schematic.id>:VERSION --wait;
                      3. wait for the Node to be Ready, every etcd member healthy and `talosctl version` of the node to show VERSION;
                      4. kubectl uncordon.
                    It ends with ✓ only when all the nodes show VERSION. (--preserve is deprecated in Talos v1.14 and not needed.)
kubernetes VERSION  talosctl upgrade-k8s --to VERSION --dry-run (the plan), then the same command for real. It ends with ✓ when every
                    Node reports VERSION.

It asks you to type yes first (ORRERY_YES=1 answers). DRY_RUN=1 prints the commands that change something (the ▶ lines), runs none and
does not wait. Reads still run. It uses ~/.local/state/orrery/kubeconfig and talosconfig.

Environment:
  ORRERY_YES=1           answer the confirmation
  ORRERY_UPGRADE_TIMEOUT seconds each wait may take before it fails (default 900)
  ORRERY_UPGRADE_POLL    seconds between polls (default 5)
  ORRERY_IMAGE_DIR       the image/ directory with schematic.id (default: <repo>/image)
Examples:
  scripts/upgrade.sh talos v1.14.7
  ORRERY_YES=1 scripts/upgrade.sh kubernetes v1.36.7
EOS
  help_common
}
parse_args "$@"
set -- "${ARGS[@]}"
sub="${1:-}"
case "${sub}" in
  talos | kubernetes) [[ $# -eq 2 ]] || usage_error "${sub} takes one VERSION (vX.Y.Z)" ;;
  '') usage_error "a subcommand is required" ;;
  *) usage_error "unknown subcommand: ${sub}" ;;
esac
version="$2"
require_lab cluster

state_dir="${HOME}/.local/state/orrery"
KC=(kubectl --kubeconfig "${state_dir}/kubeconfig")
TC=(talosctl --talosconfig "${state_dir}/talosconfig")
timeout="${ORRERY_UPGRADE_TIMEOUT:-900}"
poll="${ORRERY_UPGRADE_POLL:-5}"
db="app-db"
db_ns=app

# decline TEXT: one ✗ line, the result line, exit 1: nothing has changed yet.
decline() {
  fail "$1"
  summary
}
# wait_for DESCRIPTION CMD...: poll CMD until it succeeds, for at most ORRERY_UPGRADE_TIMEOUT seconds.
wait_for() {
  local what="$1" deadline=$((SECONDS + timeout))
  shift
  dry && return 0
  until "$@"; do
    [[ "${SECONDS}" -lt "${deadline}" ]] || die "timed out after ${timeout}s waiting until ${what}"
    sleep "${poll}"
  done
  ok "${what}"
}

banner "upgrade ${sub}" "${version}"
[[ "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || decline "${version} is not a version of the form vX.Y.Z"

# The Nodes: "name ip Ready-status kubelet-version" per line, in the order of the address plan; the control planes by name.
nodes_table() { "${KC[@]}" get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.addresses[?(@.type=="InternalIP")].address}{" "}{range .status.conditions[?(@.type=="Ready")]}{.status}{end}{" "}{.status.nodeInfo.kubeletVersion}{"\n"}{end}'; }
table=$(nodes_table)
cps=$("${KC[@]}" get nodes -l node-role.kubernetes.io/control-plane -o name | sed 's#^node/##')
ip_of() { awk -v n="$1" '$1 == n {print $2}' <<<"${table}"; }
order=$(yq -r '.[].name' "${ORRERY_ROOT}/network/hosts.json" | grep -Fx -f <(awk '{print $1}' <<<"${table}"))
# via NODE: a control plane other than NODE (NODE itself when it is the only one): the endpoint that stays up while NODE reboots.
via() { grep -vx "$1" <<<"${cps}" | head -n 1 || true; }

# shows_version IP ENDPOINT: the node's `talosctl version` (the Server section) shows the version.
node_version() { "${TC[@]}" --nodes "$1" --endpoints "$2" version | awk '/^Server:/ {s = 1} s && $1 == "Tag:" {print $2}'; }
shows_version() { [[ "$(node_version "$1" "$2")" == "${version}" ]]; }
# minor_of vX.Y.Z: Y.
minor_of() {
  local v="${1#v}"
  v="${v#*.}"
  printf '%s' "${v%%.*}"
}
# step_ok NODE WHAT CURRENT: decline when VERSION is a downgrade of CURRENT or more than one minor ahead (WHAT: "" or "Kubernetes ").
step_ok() {
  [[ "$3" != "${version}" ]] || return 0
  [[ "$(printf '%s\n%s\n' "$3" "${version}" | sort -V | tail -n 1)" == "${version}" ]] ||
    decline "$1 runs $2$3: ${version} would be a downgrade"
  [[ $(($(minor_of "${version}") - $(minor_of "$3"))) -le 1 ]] ||
    decline "$1 runs $2$3: ${version} $([[ -n "$2" ]] && echo 'skips a minor' || echo 'is more than one minor ahead')"
}
# The node left cordoned by a run that stopped after its drain: say how to go on.
cordoned=""
left_cordoned() {
  local rc=$?
  [[ "${rc}" -eq 0 || -z "${cordoned}" ]] ||
    err "${cordoned} is left cordoned (the run stopped after its drain). Re-run scripts/upgrade.sh ${sub} ${version} to resume, or uncordon it: kubectl --kubeconfig ${state_dir}/kubeconfig uncordon ${cordoned}"
  return "${rc}"
}
trap 'left_cordoned; _on_exit' EXIT

# Pre-checks: nothing changes unless the cluster is whole.
while read -r n _ st _; do
  [[ "${st}" == True ]] || decline "the node ${n} is NotReady (is ${st:-unknown}); bring it back first"
done <<<"${table}"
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
bad=$(etcd_check) || decline "the etcd member ${bad} is unhealthy"
while read -r app health; do
  [[ "${health}" == Healthy ]] || decline "the Application ${app} is ${health:-unknown}, not Healthy"
done < <("${KC[@]}" -n argocd get applications.argoproj.io -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.health.status}{"\n"}{end}')
ok "every node is Ready, every etcd member answers and every Application is Healthy"

if [[ "${sub}" == talos ]]; then
  schematic=$(tr -d '[:space:]' <"${ORRERY_IMAGE_DIR:-${ORRERY_ROOT}/image}/schematic.id")
  image="factory.talos.dev/installer/${schematic}:${version}"
  todo=""
  for node in ${order}; do
    cur=$(node_version "$(ip_of "${node}")" "$(ip_of "$(via "${node}")")")
    step_ok "${node}" "" "${cur}"
    if [[ "${cur}" == "${version}" ]]; then ok "${node} is already at ${version}"; else todo+=" ${node}"; fi
  done
  [[ -n "${todo}" ]] || summary "every node is already at Talos ${version}"
  [[ -n "${todo}" ]] || exit 0
  confirm "This upgrades Talos to ${version} on every node, one at a time: each is drained, upgraded (it reboots) and uncordoned."

  primary_node() {
    local p
    p=$("${KC[@]}" -n "${db_ns}" get cluster.postgresql.cnpg.io "${db}" -o jsonpath='{.status.currentPrimary}' 2>/dev/null) || return 0
    "${KC[@]}" -n "${db_ns}" get pods -l "cnpg.io/cluster=${db}" -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.nodeName}{"\n"}{end}' | awk -v p="${p}" '$1 == p {print $2}'
  }
  for node in ${todo}; do
    ip=$(ip_of "${node}")
    v=$(via "${node}")
    ep=$(ip_of "${v:-${node}}")
    step "${node}: drain"
    cordoned="${node}"
    run "${KC[@]}" drain "${node}" --ignore-daemonsets --delete-emptydir-data --timeout=10m
    no_primary() { [[ "$(primary_node)" != "${node}" ]]; }
    wait_for "no ${db} primary is on ${node}" no_primary
    step "${node}: upgrade to ${version}"
    run "${TC[@]}" --nodes "${ip}" --endpoints "${ep}" upgrade --image "${image}" --wait
    node_back() {
      local st
      st=$(nodes_table | awk -v n="${node}" '$1 == n {print $3}') || return 1
      [[ "${st}" == True ]] && etcd_check >/dev/null && shows_version "${ip}" "${ep}"
    }
    wait_for "${node} is Ready, etcd is healthy and the node shows Talos ${version}" node_back
    step "${node}: uncordon"
    run "${KC[@]}" uncordon "${node}"
    cordoned=""
  done
  for node in ${order}; do
    ip=$(ip_of "${node}")
    ep=$(ip_of "$(via "${node}")")
    dry || shows_version "${ip}" "${ep:-${ip}}" || decline "${node} does not show Talos ${version}"
  done
  summary "Talos ${version} runs on every node"
else
  same=1
  while read -r n _ _ kv; do
    step_ok "${n}" "Kubernetes " "${kv}"
    [[ "${kv}" == "${version}" ]] || same=0
  done <<<"${table}"
  [[ "${same}" -eq 0 ]] || {
    summary "every node is already at Kubernetes ${version}"
    exit 0
  }
  confirm "This upgrades Kubernetes to ${version} on the whole cluster (talosctl upgrade-k8s)."
  ip=$(ip_of "$(head -n 1 <<<"${cps}")")
  step "plan (dry run)"
  run "${TC[@]}" --nodes "${ip}" --endpoints "${ip}" upgrade-k8s --to "${version#v}" --dry-run
  step "upgrade"
  run "${TC[@]}" --nodes "${ip}" --endpoints "${ip}" upgrade-k8s --to "${version#v}"
  all_new() { ! nodes_table | awk '{print $4}' | grep -qvx "${version}"; }
  wait_for "every Node reports ${version}" all_new
  summary "Kubernetes ${version} runs on every node"
fi
