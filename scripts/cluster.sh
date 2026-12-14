#!/usr/bin/env bash
# The Talos cluster: tofu apply and the two client files (up); tofu destroy and removing them (down).
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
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
    "${KC[@]}" get nodes >&2 || true
    err "talosctl health, last lines:"
    local ep
    ep=$(talos_endpoint "${cp}")
    talosctl --talosconfig "${state_dir}/talosconfig" --nodes "${cp}" --endpoints "${ep}" health --wait-timeout 10s 2>&1 | tail -n 5 >&2 || true
    exit 124
  }
  until retry --attempts 1 --timeout 30 -- "${KC[@]}" get --raw /readyz >/dev/null 2>&1; do
    [[ "${SECONDS}" -lt "${deadline}" ]] || not_ready "the API server did not answer /readyz within ${timeout}s"
    sleep "${poll}"
  done
  until have=$(retry --attempts 1 --timeout 30 -- "${KC[@]}" get nodes -o name 2>/dev/null | wc -l) && [[ "${have}" -ge "${want}" ]]; do
    [[ "${SECONDS}" -lt "${deadline}" ]] || not_ready "only ${have} of ${want} nodes registered within ${timeout}s"
    sleep "${poll}"
  done
  left=$((deadline - SECONDS))
  [[ "${left}" -ge 1 ]] || left=1
  "${KCW[@]}" wait --for=condition=Ready node --all --timeout="${left}s" >&2 || not_ready "nodes not Ready within ${timeout}s"
}
# check_talos_versions: every node of the nodes file shows the pinned Talos version (the Server tag of `talosctl version`). A node
# added after an upgrade boots the old base image (machines/main.tf ignores changes to it), so an older one ends the run with the
# command that brings it to the pin.
check_talos_versions() {
  local pin n ip tag cp ep bad=0
  pin=$(tr -d '[:space:]' <"${ORRERY_PINS_DIR:-${here}/../image}/talos-version")
  cp=$(python3 -I -c 'import json,sys; h = {x["name"]: x["ip"] for x in json.load(open(sys.argv[2]))}; print(next(h[k] for k, n in json.load(open(sys.argv[1])).items() if n["role"] == "controlplane"))' "${NODES_FILE}" "${HOSTS_FILE}")
  ep=$(talos_endpoint "${cp}")
  while read -r n ip; do
    tag=$(talosctl --talosconfig "${state_dir}/talosconfig" --nodes "${ip}" --endpoints "${ep}" version 2>/dev/null | awk '/^Server:/ {s = 1} s && $1 == "Tag:" {print $2}') || tag=""
    if [[ -z "${tag}" ]]; then
      fail "${n}: its Talos version cannot be read (talosctl version)"
      bad=1
    elif [[ "${tag}" != "${pin}" && "$(printf '%s\n%s\n' "${tag}" "${pin}" | sort -V | tail -n 1)" == "${pin}" ]]; then
      fail "${n} runs Talos ${tag}, older than the pin ${pin} (it was added after an upgrade and booted the old base image): make talos-upgrade TO_VERSION=${pin}"
      bad=1
    fi
  done < <(python3 -I -c 'import json,sys; h = {x["name"]: x["ip"] for x in json.load(open(sys.argv[2]))}; [print(k, h[k]) for k in json.load(open(sys.argv[1]))]' "${NODES_FILE}" "${HOSTS_FILE}")
  [[ "${bad}" -eq 0 ]] || summary
  ok "every node runs Talos ${pin}"
}
# check_talos_services: every Talos service of every node runs and is healthy or has no health check (ServiceStatus: running, healthy,
# unknown). Kubernetes can report Ready while a service (say ext-qemu-guest-agent, waiting for its virtio channel) never starts and the
# boot sequence times out, so poll until all pass or ORRERY_SERVICES_TIMEOUT_SECONDS, then name each bad service.
check_talos_services() {
  local timeout="${ORRERY_SERVICES_TIMEOUT_SECONDS:-300}" poll="${ORRERY_SERVICES_POLL_SECONDS:-5}" n ip cp ep out bad nodes=0
  local deadline=$((SECONDS + timeout))
  local -a hosts=()
  cp=$(python3 -I -c 'import json,sys; h = {x["name"]: x["ip"] for x in json.load(open(sys.argv[2]))}; print(next(h[k] for k, n in json.load(open(sys.argv[1])).items() if n["role"] == "controlplane"))' "${NODES_FILE}" "${HOSTS_FILE}")
  ep=$(talos_endpoint "${cp}")
  while read -r n ip; do hosts+=("${n}" "${ip}"); done < <(python3 -I -c 'import json,sys; h = {x["name"]: x["ip"] for x in json.load(open(sys.argv[2]))}; [print(k, h[k]) for k in json.load(open(sys.argv[1]))]' "${NODES_FILE}" "${HOSTS_FILE}")
  step "waiting for every Talos service to run on ${#hosts[@]} nodes (up to ${timeout}s)"
  while :; do
    bad="" nodes=0
    for ((i = 0; i < ${#hosts[@]}; i += 2)); do
      n=${hosts[i]} ip=${hosts[i + 1]}
      nodes=$((nodes + 1))
      if out=$(retry --attempts 1 --timeout 30 -- talosctl --talosconfig "${state_dir}/talosconfig" --nodes "${ip}" --endpoints "${ep}" get services -o json 2>/dev/null); then
        # one line per bad service: "<id> not running" or "<id> running but unhealthy"; none for a good one
        out=$(python3 -I -c '
import json, sys
d, s, i = json.JSONDecoder(), sys.stdin.read(), 0
n = 0
while True:
    while i < len(s) and s[i].isspace():
        i += 1
    if i >= len(s):
        break
    o, i = d.raw_decode(s, i)
    n += 1
    sp = o.get("spec", {})
    if not sp.get("running"):
        print(o["metadata"]["id"], "not running")
    elif not (sp.get("healthy") or sp.get("unknown")):
        print(o["metadata"]["id"], "running but unhealthy")
if n == 0:
    print("-", "services cannot be read (no output)")
' <<<"${out}") || out="- services cannot be read (talosctl get services)"
      else
        out="- services cannot be read (talosctl get services)"
      fi
      [[ -z "${out}" ]] || bad+="${n} ${ip} ${out//$'\n'/$'\n'"${n} ${ip} "}"$'\n'
    done
    [[ -n "${bad}" ]] || break
    if [[ "${SECONDS}" -ge "${deadline}" ]]; then
      while read -r n ip id state; do
        if [[ "${id}" == - ]]; then
          fail "${n}: ${state}; run $(_redact_api "talosctl --nodes ${ip} -e ${ep} services")"
        else
          fail "${n}: ${id} is ${state}; the last event: $(_redact_api "talosctl --nodes ${ip} -e ${ep} services")"
        fi
      done <<<"${bad%$'\n'}"
      (summary) || : # the result line; the status is 124, a wait that ran out of time
      _SUMMARIZED=1
      exit 124
    fi
    sleep "${poll}"
  done
  ok "every Talos service runs on ${nodes} nodes"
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
      write_private "${state_dir}/${f}" run "${here}/tofu.sh" talos output -raw "${f}" || die "tofu output ${f} failed; ${state_dir}/${f} is unchanged"
    fi
  done
  run chmod 600 "${state_dir}/talosconfig" "${state_dir}/kubeconfig"
  ok "wrote ${state_dir}/talosconfig and ${state_dir}/kubeconfig (mode 600)"
  if ! dry; then
    wait_ready
    # The cluster's CAs, encrypted, outside the repository: a lost talosconfig is made again from it (make talosconfig-regain). It needs the
    # Talos API of the first control plane (`get machineconfig`), so it runs once the API answers, before the health checks that may end the run.
    "${here}/certs.sh" bundle
    check_talos_versions
    check_talos_services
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
