#!/usr/bin/env bash
# The Talos cluster: tofu apply and the two client files (up); tofu destroy and removing them (down).
# Usage: scripts/cluster.sh [-q] up | down
# Environment: ORRERY_NODES_FILE, ORRERY_READY_TIMEOUT_SECONDS, ORRERY_READY_POLL_SECONDS, ORRERY_SERVICES_TIMEOUT_SECONDS
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 124 a wait ran out, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
use_lib post
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOS'
cluster.sh: the Talos cluster on the machines (a lab script: it needs libvirt and refuses to run in CI).

Usage: scripts/cluster.sh [-q] up | down
       scripts/cluster.sh -h

Subcommands:
  up     the plan of talos/ (a line per change, a count), orrery asks (ORRERY_YES=1 answers), `tofu apply` of that plan, then write talosconfig and kubeconfig to ~/.local/state/orrery/<env>
         through a file, mode 600, never to the terminal; then wait until /readyz answers and every node of the nodes file is Ready; then compare each node's
         Talos version with the pin: an older node (one added after an upgrade) ends the run with ✗, naming it and the exact
         `make talos-upgrade TO_VERSION=<pin>`;
         then wait until every Talos service of every node runs and is healthy (or has no health check), or end with ✗ naming
         each node and service (ORRERY_SERVICES_TIMEOUT_SECONDS)
  down   ask to confirm, then `tofu destroy` of talos/ and remove those two files

DRY_RUN=1 prints the commands (the ▶ lines) and runs none of them; no file is written. `down` asks you to type yes
(ORRERY_YES=1 answers for an unattended run).

Environment:
  ORRERY_YES=1  answer the confirmation of `down`
  ORRERY_NODES_FILE  the nodes file (make up NODES_FILE=<file>; default nodes.json): tofu gets -var nodes_file=<file>
  ORRERY_READY_TIMEOUT_SECONDS  seconds `up` waits for the API and the nodes (default 300)
  ORRERY_READY_POLL_SECONDS  seconds between its polls (default 5)
  ORRERY_SERVICES_TIMEOUT_SECONDS  seconds `up` waits for every Talos service to run (default 300)
Examples:
  make cluster-up
  ORRERY_YES=1 make cluster-down
EOS
  help_common
}
parse_args "$@"
# renamed in task 10c: the old name works until RENAMES_END, with a ⚠
env_rename ORRERY_READY_TIMEOUT ORRERY_READY_TIMEOUT_SECONDS
env_rename ORRERY_SERVICES_TIMEOUT ORRERY_SERVICES_TIMEOUT_SECONDS
set -- "${args[@]}"
sub="${1:-}"
[[ $# -le 1 ]] || usage_error "one subcommand expected, got: $*"
case "${sub}" in
  up | down) ;;
  '') usage_error "a subcommand is required" ;;
  *) usage_error "unknown subcommand: ${sub}" ;;
esac
need_lab
run_log_start "cluster-${sub}"

state_dir=$(orrery_state_dir)

# wait_ready: the API answers /readyz and every node in nodes.json is registered and Ready, all within ORRERY_READY_TIMEOUT_SECONDS.
# On a timeout: the node list and a short talosctl health summary, then die.
wait_ready() {
  local timeout="${ORRERY_READY_TIMEOUT_SECONDS:-300}" poll="${ORRERY_READY_POLL_SECONDS:-5}" want cp have=0 left
  local deadline=$((SECONDS + timeout))
  use_kubeconfig "${state_dir}/kubeconfig"
  want=$(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "${NODES_FILE}")
  cp=$(python3 -I -c 'import json,sys; h = {x["name"]: x["ip"] for x in json.load(open(sys.argv[2]))}; print(next(h[k] for k, n in json.load(open(sys.argv[1])).items() if n["role"] == "controlplane"))' "${NODES_FILE}" "${HOSTS_FILE}")
  step "waiting for the API and ${want} Ready nodes (up to ${timeout}s)"
  not_ready() {
    err "$1"
    run_read "${KC[@]}" get nodes >&2 || true
    err "talosctl health, last lines:"
    local ep
    ep=$(talos_endpoint "${cp}")
    run_read talosctl --talosconfig "${state_dir}/talosconfig" --nodes "${cp}" --endpoints "${ep}" health --wait-timeout 10s 2>&1 | tail -n 5 >&2 || true
    exit 124
  }
  until retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" get --raw /readyz >/dev/null 2>&1; do
    [[ "${SECONDS}" -lt "${deadline}" ]] || not_ready "the API server did not answer /readyz within ${timeout}s"
    sleep "${poll}"
  done
  until have=$(retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" get nodes -o name 2>/dev/null | wc -l) && [[ "${have}" -ge "${want}" ]]; do
    [[ "${SECONDS}" -lt "${deadline}" ]] || not_ready "only ${have} of ${want} nodes registered within ${timeout}s"
    sleep "${poll}"
  done
  left=$((deadline - SECONDS))
  [[ "${left}" -ge 1 ]] || left=1
  run_read "${KCW[@]}" wait --for=condition=Ready node --all --timeout="${left}s" >&2 || not_ready "nodes not Ready within ${timeout}s"
}
if [[ "${sub}" == up ]]; then
  run_banner "cluster up"
  env_lock cluster-up
  banner "cluster up" "tofu apply of the Talos cluster, then the client files"
  step "tofu apply (talos)"
  run "${here}/tofu.sh" talos apply "${NODES_VAR[@]}"
  step "writing the client files (mode 600)"
  for f in talosconfig kubeconfig; do
    if dry; then
      run "${here}/tofu.sh" talos output -raw "${f}"
    else
      write_private "${state_dir}/${f}" run "${here}/tofu.sh" talos output -raw "${f}" || die "tofu output ${f} failed; $(display_path "${state_dir}/${f}") is unchanged"
    fi
  done
  run chmod 600 "${state_dir}/talosconfig" "${state_dir}/kubeconfig"
  ok "wrote $(display_path "${state_dir}")/talosconfig and $(display_path "${state_dir}")/kubeconfig (mode 600)"
  if ! dry; then
    wait_ready
    # The cluster's CAs, encrypted, outside the repository: a lost talosconfig is made again from it (make talosconfig-regain). It needs the
    # Talos API of the first control plane (`get machineconfig`), so it runs once the API answers, before the health checks that may end the run.
    "${here}/certs.sh" bundle
    post::talos_versions || summary
    post::check_talos_services
    step "post-check: the nodes, the Talos versions and the Talos services, read back"
    post::cluster_up || summary
  fi
  summary "the cluster is up"
else
  run_banner "cluster down"
  env_lock cluster-down
  banner "cluster down" "tofu destroy of the Talos cluster state"
  confirm "This destroys the Talos cluster state and removes talosconfig and kubeconfig; the machines stay."
  ORRERY_YES=1 run "${here}/tofu.sh" talos destroy "${NODES_VAR[@]}" # confirmed just above: asked once
  run rm -f "${state_dir}/talosconfig" "${state_dir}/kubeconfig"
  summary "the cluster state is destroyed"
fi
