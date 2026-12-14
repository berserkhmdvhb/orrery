#!/usr/bin/env bash
# shellcheck shell=bash disable=SC2154 # KC (use_kubeconfig) and the caller's own variables
# Needs lib/common.sh: sourced here when the caller has not.
# shellcheck source=common.sh
[[ -n "$(type -t ok)" ]] || source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
# The post-checks: what a target reads back after its own work, and what `make status` shows as the lab's health. Each post::<target> prints
# ✓/✗/⚠ lines (✓ through ok, or through pass when _POST_COUNT=1) and returns 1 on a failure; none calls exit, so a caller can run several. They only
# read: kubectl through KC (the caller ran use_kubeconfig), talosctl and port probes through retry, each with a time limit.
# The one function that waits and exits is post::check_talos_services, which cluster.sh up has always run.

_post::good() { if [[ "${_POST_COUNT:-0}" == 1 ]]; then pass "$@"; else ok "$@"; fi; }
# _post::node_list: the checked node list. Sets _POST_HOSTS ("name ip" per node, in the order of the nodes file). Returns 1 after a ✗ when the files
# cannot be read, the nodes file lists no node, or a node has no address: no check passes over zero nodes or over some of them.
_post::node_list() {
  local out line nf hf bad=0
  nf=$(display_path "${NODES_FILE}") hf=$(display_path "${HOSTS_FILE}")
  _POST_HOSTS=""
  if ! out=$(python3 -I -c '
import json, sys
h = {x["name"]: x["ip"] for x in json.load(open(sys.argv[2]))}
for k in json.load(open(sys.argv[1])):
    print(k, h.get(k, "-"))' "${NODES_FILE}" "${HOSTS_FILE}" 2>/dev/null); then
    fail "the node list cannot be read from ${nf} and ${hf}: make machines-up writes them"
    return 1
  fi
  if [[ -z "${out}" ]]; then
    fail "${nf} lists no node: make machines-up writes it"
    return 1
  fi
  while read -r line; do
    if [[ "${line#* }" == - ]]; then
      fail "${line% *} has no address in ${hf}: make machines-up writes it"
      bad=1
    fi
  done <<<"${out}"
  [[ "${bad}" -eq 0 ]] || return 1
  _POST_HOSTS=${out}
}
# _post::cp_ip: sets _POST_CP to the address of the first control plane of the nodes file (after _post::node_list); a ✗ and 1 when there is none.
_post::cp_ip() {
  _POST_CP=$(python3 -I -c '
import json, sys
h = {x["name"]: x["ip"] for x in json.load(open(sys.argv[2]))}
print(next((h[k] for k, n in json.load(open(sys.argv[1])).items() if n.get("role") == "controlplane" and k in h), ""))' "${NODES_FILE}" "${HOSTS_FILE}" 2>/dev/null) || _POST_CP=""
  [[ -n "${_POST_CP}" ]] || {
    fail "$(display_path "${NODES_FILE}") has no control plane: make machines-up writes it"
    return 1
  }
}

# post::talos_versions: every node of the nodes file shows the pinned Talos version (the Server tag of `talosctl version`). A node added after
# an upgrade boots the old base image (machines/main.tf ignores changes to it), so an older one is a ✗ with the command that brings it to the pin.
post::talos_versions() {
  local pin n ip tag out ep bad=0 state_dir
  state_dir=$(orrery_state_dir)
  _post::node_list && _post::cp_ip || return 1
  pin=$(tr -d '[:space:]' <"${ORRERY_PINS_DIR:-${REPO_ROOT}/image}/talos-version")
  ep=$(talos_endpoint "${_POST_CP}")
  while read -r n ip; do
    out=$(retry --attempts 1 --timeout 30 --discard-stderr -- talosctl --talosconfig "${state_dir}/talosconfig" --nodes "${ip}" --endpoints "${ep}" version) || out=""
    tag=$(awk '/^Server:/ {s = 1} s && $1 == "Tag:" {print $2}' <<<"${out}")
    if [[ -z "${tag}" ]]; then
      fail "${n}: its Talos version cannot be read (talosctl version)"
      bad=1
    elif [[ "${tag}" != "${pin}" && "$(printf '%s\n%s\n' "${tag}" "${pin}" | sort -V | tail -n 1)" == "${pin}" ]]; then
      fail "${n} runs Talos ${tag}, older than the pin ${pin} (it was added after an upgrade and booted the old base image): make talos-upgrade TO_VERSION=${pin}"
      bad=1
    fi
  done <<<"${_POST_HOSTS}"
  [[ "${bad}" -eq 0 ]] || return 1
  _post::good "every node runs Talos ${pin}"
}

# _post::services_read: one pass over every node. Sets _POST_BAD (one line per bad service: "<node> <ip> <service> <state>", "-" for a service
# name when the node's services cannot be read), _POST_EP (the endpoint) and _POST_COUNT_NODES. A service is bad when it is not running, or running
# but neither healthy nor without a health check (ServiceStatus: running, healthy, unknown).
_post::services_read() {
  local n ip out ep state_dir
  state_dir=$(orrery_state_dir)
  _POST_BAD="" _POST_COUNT_NODES=0
  _post::node_list && _post::cp_ip || return 1
  ep=$(talos_endpoint "${_POST_CP}")
  _POST_EP=${ep}
  while read -r n ip; do
    _POST_COUNT_NODES=$((_POST_COUNT_NODES + 1))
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
    [[ -z "${out}" ]] || _POST_BAD+="${n} ${ip} ${out//$'\n'/$'\n'"${n} ${ip} "}"$'\n'
  done <<<"${_POST_HOSTS}"
}
# _post::services_report: a ✗ per bad service of _POST_BAD.
_post::services_report() {
  local n ip id state
  while read -r n ip id state; do
    if [[ "${id}" == - ]]; then
      fail "${n}: ${state}; run $(_redact_api "talosctl --nodes ${ip} -e ${_POST_EP} services")"
    else
      fail "${n}: ${id} is ${state}; the last event: $(_redact_api "talosctl --nodes ${ip} -e ${_POST_EP} services")"
    fi
  done <<<"${_POST_BAD%$'\n'}"
}
# post::talos_services: every Talos service of every node runs and is healthy or has no health check; one read, no waiting.
post::talos_services() {
  _post::services_read || return 1
  [[ -z "${_POST_BAD}" ]] || {
    _post::services_report
    return 1
  }
  _post::good "every Talos service runs on ${_POST_COUNT_NODES} nodes"
}
# post::check_talos_services: the same, polled until all pass or ORRERY_SERVICES_TIMEOUT_SECONDS, then each bad service is named and the run ends
# with 124 (a wait that ran out of time). Kubernetes can report Ready while a service (say ext-qemu-guest-agent, waiting for its virtio channel)
# never starts and the boot sequence times out.
post::check_talos_services() {
  local timeout="${ORRERY_SERVICES_TIMEOUT_SECONDS:-300}" poll="${ORRERY_SERVICES_POLL_SECONDS:-5}"
  local deadline=$((SECONDS + timeout))
  _post::node_list || summary
  step "waiting for every Talos service to run on $(wc -l <<<"${_POST_HOSTS}") nodes (up to ${timeout}s)"
  while :; do
    _post::services_read || summary
    [[ -n "${_POST_BAD}" ]] || break
    if [[ "${SECONDS}" -ge "${deadline}" ]]; then
      _post::services_report
      (summary) || : # the result line; the status is 124, a wait that ran out of time
      _SUMMARIZED=1
      exit 124
    fi
    sleep "${poll}"
  done
  ok "every Talos service runs on ${_POST_COUNT_NODES} nodes"
}

# post::nodes_ready: every node of the nodes file is registered and Ready.
post::nodes_ready() {
  local rows n st bad=0 count=0
  _post::node_list || return 1
  if ! rows=$(retry --attempts 1 --timeout 30 -- "${KC[@]}" get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{range .status.conditions[?(@.type=="Ready")]}{.status}{end}{"\n"}{end}' 2>/dev/null); then
    fail "the nodes cannot be listed (kubectl get nodes): is the cluster up? make cluster-up"
    return 1
  fi
  while read -r n _; do
    count=$((count + 1))
    st=$(awk -v n="${n}" '$1 == n {print $2}' <<<"${rows}")
    if [[ "${st}" != True ]]; then
      fail "${n} is not Ready (${st:-not registered}): wait a minute and run make status again; if it stays, talosctl dmesg on it"
      bad=1
    fi
  done <<<"${_POST_HOSTS}"
  [[ "${bad}" -eq 0 ]] || return 1
  _post::good "every node is Ready (${count})"
}

# post::apps_synced: every Argo CD Application is Synced and Healthy; a ✗ names each one that is not. No Application, or no way to read them (Argo CD
# not installed yet), is a ⚠: the lab is not broken, gitops-up has not run.
post::apps_synced() {
  local rows n s h bad=0 count=0
  if ! rows=$(retry --attempts 1 --timeout 30 -- "${KC[@]}" -n argocd get applications -o jsonpath='{range .items[*]}{.metadata.name} {.status.sync.status} {.status.health.status}{"\n"}{end}' 2>/dev/null) || [[ -z "${rows//[$' \t\n']/}" ]]; then
    alert "no Argo CD Application can be read: make gitops-up installs Argo CD"
    return 0
  fi
  while read -r n s h; do
    [[ -n "${n}" ]] || continue
    count=$((count + 1))
    if [[ "${s}" != Synced || "${h}" != Healthy ]]; then
      fail "the Application ${n} is ${s:-unknown}/${h:-unknown}, not Synced/Healthy: make gitops-status, then the Argo CD UI for ${n}"
      bad=1
    fi
  done <<<"${rows}"
  [[ "${bad}" -eq 0 ]] || return 1
  _post::good "every Argo CD Application is Synced and Healthy (${count})"
}

# post::machines_up (laptop): every VM of the nodes file runs, and its Talos port (50000) answers. A fresh VM needs a minute to answer, so the
# probe retries (ORRERY_TALOS_PORT_TRIES, default 8; ORRERY_PORT_PROBE replaces the probe command, for the tests).
post::machines_up() {
  local list n ip st bad=0 count=0
  # shellcheck disable=SC2016 # the probe's script text: bash expands $1 and $2
  local -a probe=(bash -c 'exec 3<>/dev/tcp/$1/$2' _)
  [[ -z "${ORRERY_PORT_PROBE:-}" ]] || probe=("${ORRERY_PORT_PROBE}")
  _post::node_list || return 1
  if ! list=$("${REPO_ROOT}/scripts/virt.sh" list --all 2>/dev/null); then
    fail "libvirt cannot be listed (virsh list --all): make status"
    return 1
  fi
  while read -r n ip; do
    count=$((count + 1))
    st=$(awk -v n="${n}" '$2 == n {s = $3; for (i = 4; i <= NF; i++) s = s " " $i; print s}' <<<"${list}")
    if [[ "${st}" != running ]]; then
      fail "${n} is ${st:-not defined}, not running: make start boots it, or run make machines-up again"
      bad=1
    elif ! retry --attempts "${ORRERY_TALOS_PORT_TRIES:-8}" --delay 5 --timeout 5 --discard-stderr --label "the Talos port probe of ${n}" -- "${probe[@]}" "${ip}" 50000; then
      fail "${n} (${ip}) does not answer on the Talos port 50000: wait and run make status; if it stays, make down and make up"
      bad=1
    fi
  done <<<"${_POST_HOSTS}"
  [[ "${bad}" -eq 0 ]] || return 1
  _post::good "every VM runs and answers on the Talos port (${count})"
}

# post::cluster_up: every node Ready, every node on the pinned Talos version, every Talos service running. All three are read, so one ✗ does not hide another.
post::cluster_up() {
  local rc=0
  post::nodes_ready || rc=1
  post::talos_versions || rc=1
  post::talos_services || rc=1
  return "${rc}"
}

# post::gitops_up URL REVISION [KEYFILE]: the root Application's synced revision is the one `git ls-remote URL REVISION` shows. The wait in gitops.sh is the
# outcome check; this proves Argo CD synced what is on the remote. An unreadable remote is a ⚠, never a ✗, and names the repository only.
# The deploy key, when KEYFILE is a file, is used by path (never read or printed).
post::gitops_up() {
  local url=$1 rev=$2 key=${3:-} synced remote raw
  local -a ssh_cmd=(ssh -o BatchMode=yes)
  if ! synced=$(retry --attempts 1 --timeout 30 -- "${KC[@]}" -n argocd get application root -o jsonpath='{.status.sync.revision}' 2>/dev/null) || [[ -z "${synced}" ]]; then
    fail "the root Application's synced revision cannot be read: make status"
    return 1
  fi
  [[ ! -f "${key}" ]] || ssh_cmd+=(-i "${key}" -o IdentitiesOnly=yes)
  remote=""
  if raw=$(retry --attempts 1 --timeout 30 --discard-stderr -- git -c "core.sshCommand=${ssh_cmd[*]}" ls-remote "${url}" "${rev}"); then
    remote=$(awk 'NR == 1 {print $1}' <<<"${raw}")
  fi
  if [[ -z "${remote}" ]]; then
    if [[ "${rev}" =~ ^[0-9a-f]{40}$ ]]; then
      remote=${rev}
    else
      alert "cannot read ${rev} of ${url} (git ls-remote), so the synced revision ${synced:0:12} is not compared: check the network and the deploy key"
      return 0
    fi
  fi
  if [[ "${synced}" != "${remote}" ]]; then
    fail "the root Application synced ${synced:0:12}, but ${rev} of ${url} is ${remote:0:12}: wait for Argo CD to sync (make gitops-status), then run make status"
    return 1
  fi
  _post::good "the root Application is synced to ${rev} of ${url} (${synced:0:12})"
}

# post::talos_bundle: certs.sh check-bundle on the bundle just written (the same code as make talos-secrets-check).
post::talos_bundle() {
  if ! "${REPO_ROOT}/scripts/certs.sh" check-bundle; then
    fail "the bundle was written but does not match the talosconfig's CA: make talos-secrets-check shows why; make talos-secrets-export writes it again"
    return 1
  fi
}

# post::machines_down (laptop): no orrery domain, volume, pool or network is left: scripts/status.sh --check, the read-back `make down` has always relied on.
post::machines_down() {
  if ! "${REPO_ROOT}/scripts/status.sh" --check; then
    fail "the lab is not fully gone (see the lines above): make status lists what is left"
    return 1
  fi
}

# Run directly, this file is only a library.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  post::usage() {
    cat <<'EOS'
Usage: source scripts/lib/post.sh

The post-checks of the local targets and the health section of `make status`: post::machines_up, post::cluster_up, post::gitops_up, post::talos_bundle,
post::machines_down, and the parts post::nodes_ready, post::talos_services, post::talos_versions and post::apps_synced. Source it after common.sh; it does nothing when run.
EOS
    help_common
  }
  library_direct_run post::usage "$@"
fi
