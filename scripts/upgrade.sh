#!/usr/bin/env bash
# Rolling upgrades with the app serving: Talos node by node, then Kubernetes.
# Usage: scripts/upgrade.sh [-q] talos --to-version VERSION
# Environment: ORRERY_UPGRADE_TIMEOUT_SECONDS, ORRERY_UPGRADE_POLL_SECONDS, ORRERY_IMAGE_DIR
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
use_lib rolling

usage() {
  cat <<'EOS'
upgrade.sh: upgrade Talos node by node, or Kubernetes, with the app serving (a lab script: it needs the cluster and declines to run in CI).

Usage: scripts/upgrade.sh [-q] talos --to-version VERSION
       scripts/upgrade.sh [-q] kubernetes --to-version VERSION
       scripts/upgrade.sh -h

VERSION must be vX.Y.Z (the old positional VERSION works until 2027-01-15, with a ⚠; anything else is refused with ✗, exit 1, before the cluster is read). Both subcommands first refuse (✗,
exit 1, nothing changed) when a Node is NotReady, when an etcd member is unhealthy, when an Argo CD Application is not Healthy, or
when VERSION is a downgrade or more than one minor ahead of a node (its Talos version; its kubelet version for kubernetes). A node
already at VERSION is skipped, so a re-run after a failure resumes. If a run stops after a drain, the error names the node left
cordoned: re-run, or `kubectl uncordon NODE`.

talos                for each node, in the order of the address plan (network/hosts.json), one at a time:
                      1. if the node holds the primary of app-db, kubectl cnpg promote a ready instance on another node and wait until it
                         is the primary, app-db-rw has its address and the Cluster is healthy;
                      2. label the node orrery.lab/maintenance (the L2 policy excludes it) and wait, at most 30 s, until another node holds
                         the Gateway's L2 announcement lease (✗ naming the cause when it does not move);
                      3. kubectl drain (daemonsets ignored, emptyDir deleted, 10 minutes: the options of nodes.sh);
                      4. talosctl upgrade --image factory.talos.dev/installer/<image/schematic.id>:VERSION --wait;
                      5. wait for the Node to be Ready, every etcd member healthy and `talosctl version` of the node to show VERSION;
                      6. kubectl uncordon, then remove the label.
                    It ends with ✓ only when all the nodes show VERSION. (--preserve is deprecated in Talos v1.14 and not needed.)
kubernetes          talosctl upgrade-k8s --to VERSION --dry-run (the plan), then the same command for real. It ends with ✓ when every
                    Node reports VERSION.

It asks you to type yes first (ORRERY_YES=1 answers). Every output line, stdout and stderr, starts with the UTC time (HH:MM:SSZ). DRY_RUN=1 prints the commands that change something (the ▶ lines), runs none and
does not wait. Reads still run. It uses ~/.local/state/orrery/<env>/kubeconfig and talosconfig.

Environment:
  ORRERY_YES=1           answer the confirmation
  ORRERY_UPGRADE_TIMEOUT_SECONDS seconds each wait may take before it fails (default 900)
  ORRERY_UPGRADE_POLL_SECONDS    seconds between polls (default 5)
  ORRERY_IMAGE_DIR       the image/ directory with schematic.id (default: <repo>/image)
Examples:
  scripts/upgrade.sh talos --to-version v1.14.7
  ORRERY_YES=1 scripts/upgrade.sh kubernetes --to-version v1.36.7
EOS
  help_common
}
parse_args "$@"
set -- "${args[@]}"
sub="${1:-}"
case "${sub}" in
  talos | kubernetes)
    if [[ $# -eq 3 && "$2" == --to-version ]]; then
      set -- "${sub}" "$3"
    else
      [[ $# -ge 2 ]] || usage_error "${sub} needs --to-version VERSION (with make: TO_VERSION=VERSION)"
      [[ $# -eq 2 && "$2" != -* ]] || usage_error "${sub} takes --to-version VERSION (vX.Y.Z)"
      renamed_warn "${sub} VERSION" "${sub} --to-version VERSION"
    fi
    ;;
  '') usage_error "a subcommand is required" ;;
  *) usage_error "unknown subcommand: ${sub}" ;;
esac
version="$2"
need_lab cluster
run_log_start "upgrade-${sub}"

state_dir=$(orrery_state_dir)
# kubectl plugins (kubectl-cnpg) shell out to a plain kubectl, which ignores --kubeconfig: no tool may fall back to the default cluster.
export KUBECONFIG="${state_dir}/kubeconfig" TALOSCONFIG="${state_dir}/talosconfig"
use_kubeconfig "${state_dir}/kubeconfig"
CNPG=(kubectl-cnpg --kubeconfig "${state_dir}/kubeconfig")
readonly -a TALOSCTL=(talosctl --talosconfig "${state_dir}/talosconfig")
timeout="${ORRERY_UPGRADE_TIMEOUT_SECONDS:-900}"
poll="${ORRERY_UPGRADE_POLL_SECONDS:-5}"
db="app-db"
db_ns=app

# decline TEXT: one ✗ line, the result line, exit 1: nothing has changed yet.
decline() {
  fail "$1"
  summary
}
# wait_for DESCRIPTION CMD...: poll CMD until it succeeds, for at most ORRERY_UPGRADE_TIMEOUT_SECONDS seconds.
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

# Every output line gets a UTC time; with a prompt to come (a terminal and no ORRERY_YES) it starts after the confirmation instead.
{ [[ -t 0 ]] && ! is_on ORRERY_YES; } || stamp_output
run_banner "upgrade ${sub}"
env_lock "upgrade-${sub}"
banner "upgrade ${sub}" "${version}"
[[ "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || decline "${version} is not a version of the form vX.Y.Z"
need_cluster

rolling::load_cluster

# shows_version IP ENDPOINT: the node's `talosctl version` (the Server section) shows the version.
node_version() {
  local ep
  ep=$(talos_endpoint "$2")
  retry --attempts 1 --timeout 30 -- run_read "${TALOSCTL[@]}" --nodes "$1" --endpoints "${ep}" version | awk '/^Server:/ {s = 1} s && $1 == "Tag:" {print $2}'
}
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
rerun_hint="scripts/upgrade.sh ${sub} --to-version ${version}"
exit_hook_add rolling::left_cordoned # sees the run's status in $?; a signal runs it too

rolling::precheck_cluster

if [[ "${sub}" == talos ]]; then
  schematic=$(tr -d '[:space:]' <"${ORRERY_IMAGE_DIR:-${REPO_ROOT}/image}/schematic.id")
  image="factory.talos.dev/installer/${schematic}:${version}"
  todo=""
  for node in ${order}; do
    cur=$(node_version "$(rolling::ip_of "${node}")" "$(rolling::ip_of "$(rolling::via "${node}")")")
    step_ok "${node}" "" "${cur}"
    if [[ "${cur}" == "${version}" ]]; then ok "${node} is already at ${version}"; else todo+=" ${node}"; fi
  done
  [[ -n "${todo}" ]] || summary "every node is already at Talos ${version}"
  [[ -n "${todo}" ]] || exit 0
  confirm "This upgrades Talos to ${version} on every node, one at a time: each is drained, upgraded (it reboots) and uncordoned."
  stamp_output

  upgrade_node() {
    local ep
    ep=$(talos_endpoint "$2")
    run "${TALOSCTL[@]}" --nodes "$1" --endpoints "${ep}" upgrade --image "${image}" --wait
  }
  for node in ${todo}; do
    rolling::roll_node "${node}" "upgrade to ${version}" " and the node shows Talos ${version}" shows_version upgrade_node
  done
  for node in ${order}; do
    ip=$(rolling::ip_of "${node}")
    ep=$(rolling::ip_of "$(rolling::via "${node}")")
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
  stamp_output
  ip=$(rolling::ip_of "$(head -n 1 <<<"${cps}")")
  ep=$(talos_endpoint "${ip}")
  step "plan (dry run)"
  run "${TALOSCTL[@]}" --nodes "${ip}" --endpoints "${ep}" upgrade-k8s --to "${version#v}" --dry-run
  step "upgrade"
  run "${TALOSCTL[@]}" --nodes "${ip}" --endpoints "${ep}" upgrade-k8s --to "${version#v}"
  all_new() { ! rolling::nodes_table | awk '{print $4}' | grep -qvx "${version}"; }
  wait_for "every Node reports ${version}" all_new
  summary "Kubernetes ${version} runs on every node"
fi
