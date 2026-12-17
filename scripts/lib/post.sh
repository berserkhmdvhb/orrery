# shellcheck shell=bash disable=SC2154 # KC (use_kubeconfig) and the caller's own variables
# Needs lib/common.sh: sourced here when the caller has not.
# shellcheck source=common.sh
[[ -n "$(type -t ok)" ]] || source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
# shellcheck source=ovh-env.sh
[[ -n "$(type -t ovh_env::load)" ]] || source "$(dirname "${BASH_SOURCE[0]}")/ovh-env.sh"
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
    out=$(retry --attempts 1 --timeout 30 --discard-stderr -- run_read talosctl --talosconfig "${state_dir}/talosconfig" --nodes "${ip}" --endpoints "${ep}" version) || out=""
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
    if out=$(retry --attempts 1 --timeout 30 -- run_read talosctl --talosconfig "${state_dir}/talosconfig" --nodes "${ip}" --endpoints "${ep}" get services -o json 2>/dev/null); then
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
  local n ip id state shown
  while read -r n ip id state; do
    shown=${ip}
    [[ "${ORRERY_ENV}" != ovh ]] || shown="<ip of ${n}>" # no fixed address in an ovh line
    if [[ "${id}" == - ]]; then
      fail "${n}: ${state}; run $(_redact_api "talosctl --nodes ${shown} -e ${_POST_EP} services")"
    else
      fail "${n}: ${id} is ${state}; the last event: $(_redact_api "talosctl --nodes ${shown} -e ${_POST_EP} services")"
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
  if ! rows=$(retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{range .status.conditions[?(@.type=="Ready")]}{.status}{end}{"\n"}{end}' 2>/dev/null); then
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
  if ! rows=$(retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" -n argocd get applications -o jsonpath='{range .items[*]}{.metadata.name} {.status.sync.status} {.status.health.status}{"\n"}{end}' 2>/dev/null) || [[ -z "${rows//[$' \t\n']/}" ]]; then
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

# post::api_answers: the API server answers /readyz (a read, 10 s at most). When it does not (the VMs run, Kubernetes is still starting) it is a ✗ saying
# so, not "is the cluster up?"; the VMs' start time is not in what libvirt or OpenStack was asked, so the line has no age. Returns 1 then.
post::api_answers() {
  run_read "${KC[@]}" --request-timeout=10s get --raw /readyz >/dev/null 2>&1 && return 0
  fail "the Kubernetes API server is not answering yet, though the machines are running: it needs a few minutes after make start; wait a minute and run make status again"
  return 1
}
# _post::pods_read: one read of every pod. Sets _POST_PODS_N (how many), _POST_PODS_BAD (ns/name per line: not Running and Ready, not Succeeded, not Failed)
# and _POST_PODS_FAILED (the Failed ones: a controller made a new pod; they never become ready, so they are never waited for).
# Returns 1 when the pods cannot be listed or none is listed: a cluster with no pod at all is not a healthy one.
_post::pods_read() {
  local rows
  _POST_PODS_N=0 _POST_PODS_OK=0 _POST_PODS_BAD='' _POST_PODS_FAILED=''
  rows=$(retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name} {.status.phase} {range .status.conditions[?(@.type=="Ready")]}{.status}{end}{"\n"}{end}' 2>/dev/null) || return 1
  _POST_PODS_N=$(awk 'NF {n++} END {print n + 0}' <<<"${rows}")
  [[ "${_POST_PODS_N}" -gt 0 ]] || return 1
  _POST_PODS_BAD=$(awk 'NF && $2 != "Succeeded" && $2 != "Failed" && !($2 == "Running" && $3 == "True") {print $1}' <<<"${rows}")
  _POST_PODS_FAILED=$(awk 'NF && $2 == "Failed" {print $1}' <<<"${rows}")
  _POST_PODS_OK=$((_POST_PODS_N - $(awk 'NF' <<<"${_POST_PODS_FAILED}" | wc -l))) # the pods that are not Failed: what the ✓ counts
}
# _post::start_age: sets _POST_AGE to the seconds since the newest node became Ready (its Ready condition's lastTransitionTime, which a stop and start
# renews and creationTimestamp does not); empty when it cannot be read.
_post::start_age() {
  local t epoch
  _POST_AGE=''
  t=$(retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" get nodes -o jsonpath='{range .items[*]}{range .status.conditions[?(@.type=="Ready")]}{.lastTransitionTime}{"\n"}{end}{end}' 2>/dev/null | sort | tail -n 1) || return 0
  [[ -n "${t}" ]] || return 0 # date -d "" is midnight, not an error
  epoch=$(date -u -d "${t}" +%s 2>/dev/null) || return 0
  _POST_AGE=$(($(date -u +%s) - epoch))
  [[ "${_POST_AGE}" -ge 0 ]] || _POST_AGE='' # a node clock ahead of this one: not an age
}
# post::pods_ready: every pod is Running and Ready, or Succeeded. A pod that is not is a ⚠ while the newest node boot is under 15 minutes old (the add-ons
# take up to about 10 minutes after a start: their volumes attach first), and a ✗ after that or when the age cannot be read.
post::pods_ready() {
  local shown when list
  local -a notready failed_pods
  if ! _post::pods_read && [[ "${_POST_PODS_N}" -eq 0 ]]; then
    fail "the pods cannot be listed (kubectl get pods -A): wait a minute and run make status again"
    return 1
  fi
  # Failed pods never become ready and are kept for their logs (a CronJob's failedJobsHistoryLimit): a ⚠ of their own, never a ✗, never waited for
  if [[ -n "${_POST_PODS_FAILED}" ]]; then
    mapfile -t failed_pods <<<"${_POST_PODS_FAILED}"
    list=$(_post::pods_shown "${failed_pods[@]}")
    alert "failed pods (kept for their logs; their controllers made new ones): ${list}; see docs/operations/troubleshooting.md for how to read and remove them"
  else
    failed_pods=()
  fi
  [[ -n "${_POST_PODS_BAD}" ]] || {
    [[ "${_POST_PODS_OK}" -eq 0 ]] || _post::good "every pod is Running and Ready, or Succeeded (${_POST_PODS_OK})"
    return 0
  }
  mapfile -t notready <<<"${_POST_PODS_BAD}"
  shown=$(_post::pods_shown "${notready[@]}")
  _post::start_age
  if [[ -n "${_POST_AGE}" && "${_POST_AGE}" -lt 900 ]]; then
    alert "${#notready[@]} pod(s) not ready yet: ${shown}; still starting: the add-ons take up to about 10 minutes after a start; wait a minute and run make status again"
    return 0
  fi
  when=", the node boot time cannot be read"
  [[ -z "${_POST_AGE}" ]] || when=", $((_POST_AGE / 60)) min after the newest node booted"
  fail "${#notready[@]} pod(s) neither Running and Ready nor Succeeded${when}: ${shown} (kubectl get pods -A shows why; docs/operations/troubleshooting.md)"
  return 1
}
# _post::pods_shown NAME...: the first 10 names, space separated, then "and N more".
_post::pods_shown() {
  local out
  out=$(printf '%s ' "${@:1:10}")
  [[ $# -le 10 ]] || out+="and $(($# - 10)) more "
  printf '%s' "${out% }"
}

# post::machines_up: the laptop's or ovh's read-back, by ORRERY_ENV.
post::machines_up() {
  if [[ "${ORRERY_ENV}" == ovh ]]; then _post::servers_up; else _post::vms_running; fi
}
# _post::vms_running (laptop): every VM of the nodes file runs, and its Talos port (50000) answers. A fresh VM needs a minute to answer, so the
# probe retries (ORRERY_TALOS_PORT_TRIES, default 8; ORRERY_PORT_PROBE replaces the probe command, for the tests).
_post::vms_running() {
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
    elif ! retry --attempts "${ORRERY_TALOS_PORT_TRIES:-8}" --delay 5 --timeout 5 --discard-stderr --label "the Talos port probe of ${n}" -- run_read "${probe[@]}" "${ip}" 50000; then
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
  if ! synced=$(retry --attempts 1 --timeout 30 -- run_read "${KC[@]}" -n argocd get application root -o jsonpath='{.status.sync.revision}' 2>/dev/null) || [[ -z "${synced}" ]]; then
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

# post::machines_down: by ORRERY_ENV. Laptop: no orrery domain, volume, pool or network is left: scripts/status.sh --check, the read-back `make down` has always
# relied on. ovh: post::resources_gone.
post::machines_down() {
  if [[ "${ORRERY_ENV}" == ovh ]]; then
    post::resources_gone
    return
  fi
  if ! "${REPO_ROOT}/scripts/status.sh" --check; then
    fail "the lab is not fully gone (see the lines above): make status lists what is left"
    return 1
  fi
}

# --- ovh: what the OpenStack project shows ----------------------------------------------------------------------------------------
# A line names a resource by its name: never an ID, an address, a CIDR or an endpoint. Every read is `_post::os`: after ovh_env::load (never source),
# one try, 60 s, the client's stderr dropped (it can carry a token or an address); a read that fails is a ✗ of its check and the next check still runs.
_post::os_load() {
  [[ -z "${_POST_OS_LOADED:-}" ]] || return 0
  ovh_env::load "$(orrery_ovh_openstack_env_file)"
  _POST_OS_LOADED=1
}
# _post::os LABEL ARGS...: one read; call _post::os_load first, in the caller's shell (a load inside $(...) would not stay).
_post::os() {
  local label=$1
  shift
  retry --attempts 1 --timeout 60 --discard-stderr --label "${label}" -- run_read openstack "$@"
}
# _post::servers_read: the region's servers as JSON in _POST_SERVERS, and _POST_SERVERS_N, _POST_SERVERS_ACTIVE (those named orrery-). A ✗ and 1 when unreadable.
_post::servers_read() {
  _post::os_load
  if _POST_SERVERS=$(_post::os "the server list" server list -f json) && jq -e 'type == "array"' <<<"${_POST_SERVERS}" >/dev/null 2>&1; then
    _POST_SERVERS_N=$(jq '[.[] | select(.Name | startswith("orrery-"))] | length' <<<"${_POST_SERVERS}")
    _POST_SERVERS_ACTIVE=$(jq '[.[] | select((.Name | startswith("orrery-")) and .Status == "ACTIVE")] | length' <<<"${_POST_SERVERS}")
    return 0
  fi
  _POST_SERVERS="" _POST_SERVERS_N=0 _POST_SERVERS_ACTIVE=0
  fail "the servers cannot be listed (openstack server list): make status"
  return 1
}
# post::servers_active: every server of the nodes file exists and is ACTIVE.
post::servers_active() {
  local n st bad=0 count=0
  _post::node_list || return 1
  _post::servers_read || return 1
  while read -r n _; do
    count=$((count + 1))
    st=$(jq -r --arg n "${n}" '[.[] | select(.Name == $n) | .Status] | first // empty' <<<"${_POST_SERVERS}")
    if [[ "${st}" != ACTIVE ]]; then
      fail "${n} is ${st:-not found}, not ACTIVE: openstack server show ${n} says why; make machines-up again brings a missing one back"
      bad=1
    fi
  done <<<"${_POST_HOSTS}"
  [[ "${bad}" -eq 0 ]] || return 1
  _post::good "every server is ACTIVE (${count})"
}

# _post::pool_ports: _POST_PORTS, the Talos listener ports (one per line), from the talos_port of each node in the endpoints file, which is the root's
# `nodes` output (ovh/outputs.tf); the pools are orrery-api-<port> (ovh/main.tf, openstack_lb_pool_v2).
_post::pool_ports() {
  local f
  f=$(orrery_endpoints_file)
  _POST_PORTS=$(jq -r '[.nodes[].talos_port] | sort | .[]' "${f}" 2>/dev/null) || _POST_PORTS=""
  [[ -n "${_POST_PORTS}" ]] || {
    fail "the Talos listener ports cannot be read from $(display_path "${f}"): make machines-up writes it"
    return 1
  }
}
# _post::pools_read: one read of every Talos pool. _POST_POOL_LINES holds "<pool> <member> <port> <status>" per member, or "<pool> - - empty|unreadable"; _POST_POOL_BAD is 1 unless every member is ONLINE.
_post::pools_read() {
  local p pool out rows
  _POST_POOL_LINES="" _POST_POOL_BAD=0
  while read -r p; do
    pool="orrery-api-${p}"
    if out=$(_post::os "the members of ${pool}" loadbalancer member list "${pool}" -f json) &&
      rows=$(jq -r --arg p "${pool}" 'if type == "array" then .[] | [$p, .name, (.protocol_port | tostring), .operating_status] | join(" ") else error end' <<<"${out}" 2>/dev/null); then
      [[ -n "${rows}" ]] || rows="${pool} - - empty"
    else
      rows="${pool} - - unreadable"
    fi
    _POST_POOL_LINES+="${rows}"$'\n'
    [[ "$(awk '{ if ($2 == "-" || $4 != "ONLINE") b = 1 } END { print b + 0 }' <<<"${rows}")" == 0 ]] || _POST_POOL_BAD=1
  done <<<"${_POST_PORTS}"
}
# post::pools_online [TRIES]: every member of the Talos listener pools (50001 to 50003) is ONLINE. Up to TRIES reads (default 1) ORRERY_POOL_DELAY_SECONDS seconds
# apart (default 10): right after an apply the members stay OFFLINE until Talos answers. Only the last read is printed.
post::pools_online() {
  local tries=${1:-1} n=1 pool m port st
  _post::node_list || return 1
  _post::pool_ports || return 1
  _post::os_load
  while :; do
    _post::pools_read
    [[ "${_POST_POOL_BAD}" -eq 0 || "${n}" -ge "${tries}" ]] && break
    sleep "${ORRERY_POOL_DELAY_SECONDS:-10}"
    n=$((n + 1))
  done
  while read -r pool m port st; do
    [[ -n "${pool}" ]] || continue
    case "${st}" in
      unreadable) fail "the members of pool ${pool} cannot be listed (openstack loadbalancer member list)" ;;
      empty) fail "pool ${pool} has no member: make machines-up creates them" ;;
      ONLINE) _post::good "pool ${pool}: member ${m} (port ${port}) is ONLINE" ;;
      *) fail "pool ${pool}: member ${m} (port ${port}) is ${st:-unknown}, not ONLINE: wait and run make status; if it stays, the node's Talos API does not answer (talosctl dmesg on it)" ;;
    esac
  done <<<"${_POST_POOL_LINES}"
  return "${_POST_POOL_BAD}"
}

# _post::ext_net: _POST_EXTNET, the external network's name, from the root's data source (ovh/main.tf), the one place that names it.
_post::ext_net() {
  _POST_EXTNET=$(awk '/data "openstack_networking_network_v2"/ {b = 1} b && /name *=/ {gsub(/.*= *"|".*/, ""); print; exit}' "${REPO_ROOT}/ovh/main.tf" 2>/dev/null) || _POST_EXTNET=""
  [[ -n "${_POST_EXTNET}" ]] || {
    fail "the external network's name cannot be read from ovh/main.tf"
    return 1
  }
}
# post::no_ext_net_port: no server of the nodes file has a port on the external network (the nodes are private; the load balancer is the way in).
post::no_ext_net_port() {
  local n out k bad=0 count=0
  _post::node_list || return 1
  _post::ext_net || return 1
  _post::os_load
  while read -r n _; do
    count=$((count + 1))
    if ! out=$(_post::os "the ports of ${n} on ${_POST_EXTNET}" port list --server "${n}" --network "${_POST_EXTNET}" -f json) ||
      ! k=$(jq 'if type == "array" then length else error end' <<<"${out}" 2>/dev/null); then
      fail "the ports of ${n} cannot be listed (openstack port list)"
      bad=1
    elif [[ "${k}" -gt 0 ]]; then
      fail "${n} has a port on ${_POST_EXTNET}: the nodes have only their private port (ovh/main.tf); make down and make up recreate the server"
      bad=1
    fi
  done <<<"${_POST_HOSTS}"
  [[ "${bad}" -eq 0 ]] || return 1
  _post::good "no server has a port on ${_POST_EXTNET} (${count})"
}

# _post::servers_up (ovh): servers ACTIVE, the Talos pools ONLINE (waiting ORRERY_POOL_TRIES reads, default 30, when the servers are up), no Ext-Net port.
_post::servers_up() {
  local rc=0 tries=${ORRERY_POOL_TRIES:-30}
  post::servers_active || {
    rc=1
    tries=1
  }
  post::pools_online "${tries}" || rc=1
  post::no_ext_net_port || rc=1
  return "${rc}"
}

# post::resources_gone (ovh): no orrery- server, volume, port, load balancer, router or network is left in the region, and no floating IP carries the
# project's tag (orrery=lab, ovh/main.tf: tags on the floating IP). Images are not counted. A floating IP has no name, so the tag is the only way to tell it.
post::resources_gone() {
  local bad=0 spec kind plural cmd out names n k
  local -a words
  _post::os_load
  for spec in "server|servers|server list" "volume|volumes|volume list" "port|ports|port list" "load balancer|load balancers|loadbalancer list" "router|routers|router list" "network|networks|network list"; do
    IFS='|' read -r kind plural cmd <<<"${spec}"
    read -ra words <<<"${cmd}"
    if ! out=$(_post::os "the ${plural}" "${words[@]}" -f json) ||
      ! names=$(jq -r 'if type == "array" then .[] | (.Name // .name // empty) | select(startswith("orrery-")) else error end' <<<"${out}" 2>/dev/null); then
      fail "the ${plural} in ${OS_REGION_NAME} cannot be listed (openstack ${cmd}), so they are not known to be gone"
      bad=1
      continue
    fi
    while read -r n; do
      [[ -n "${n}" ]] || continue
      fail "${kind} ${n} is left in ${OS_REGION_NAME}: make down destroys it, or delete it in the OVHcloud manager"
      bad=1
    done <<<"${names}"
  done
  if ! out=$(_post::os "the floating IPs" floating ip list --tags orrery=lab -f json) || ! k=$(jq 'if type == "array" then length else error end' <<<"${out}" 2>/dev/null); then
    fail "the floating IPs in ${OS_REGION_NAME} cannot be listed (openstack floating ip list), so they are not known to be gone"
    bad=1
  elif [[ "${k}" -gt 0 ]]; then
    fail "${k} floating IP tagged orrery=lab is left in ${OS_REGION_NAME}: it costs money until released (make ovh-check counts it; release it in the OVHcloud manager)"
    bad=1
  fi
  [[ "${bad}" -eq 0 ]] || return 1
  _post::good "nothing of orrery is left in ${OS_REGION_NAME} (servers, volumes, ports, load balancers, routers, networks, floating IPs)"
}

# post::image_agent: the Talos image has hw_qemu_guest_agent=yes. Nova adds the guest-agent channel only for it; without it the boot sequence times out
# after about 70 minutes and Talos reboots (troubleshooting.md). The image is the one scripts/ovh-image.sh names: orrery-talos-<version>-<first 12 of the schematic>.
post::image_agent() {
  local pins=${ORRERY_PINS_DIR:-${REPO_ROOT}/image} name out val
  name="orrery-talos-$(tr -d '[:space:]' <"${pins}/talos-version")-$(tr -d '[:space:]' <"${pins}/schematic.id" | cut -c1-12)"
  _post::os_load
  if ! out=$(_post::os "the image ${name}" image show "${name}" -f json -c properties); then
    fail "the image ${name} cannot be read (openstack image show): ORRERY_ENV=ovh make ovh-image makes it"
    return 1
  fi
  # properties is an object (new clients) or one string "a='b', hw_qemu_guest_agent='yes'" (old ones): only the exact key=value counts
  val=$(jq -r '.properties as $p | if ($p | type) == "object" then ($p.hw_qemu_guest_agent // "" | tostring) elif ($p | type) == "string" then (if ($p | test("(^|[, ])hw_qemu_guest_agent='?yes'?(,|$)")) then "yes" else "" end) else "" end' <<<"${out}" 2>/dev/null) || val=""
  if [[ "${val}" != yes ]]; then
    fail "the image ${name} does not have hw_qemu_guest_agent=yes: the nodes get no guest-agent channel and reboot about every 70 minutes; ORRERY_ENV=ovh make ovh-image sets it, then make down and make up recreate the servers"
    return 1
  fi
  _post::good "the image ${name} has hw_qemu_guest_agent=yes"
}

# Run directly, this file is only a library.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  post::usage() {
    cat <<'EOS'
Usage: source scripts/lib/post.sh

The post-checks of the local targets and the health section of `make status`: post::machines_up, post::cluster_up, post::gitops_up, post::talos_bundle,
post::machines_down (both choose by ORRERY_ENV), and the parts post::nodes_ready, post::talos_services, post::talos_versions, post::apps_synced, post::api_answers and post::pods_ready; for ovh
post::servers_active, post::pools_online, post::no_ext_net_port, post::resources_gone and post::image_agent. Source it after common.sh; it does nothing when run.
EOS
    help_common
  }
  library_direct_run post::usage "$@"
fi
