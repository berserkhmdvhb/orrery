#!/usr/bin/env bash
# What the nodes can hold: allocatable, the summed requests and the real use per node; whether every request still fits with any one node
# down; and whether each big container's request is close to what it uses. Read-only. Why: records/0003-upgrades.md, "Requests match reality".
# Usage: scripts/capacity.sh [-q]
# Environment: ORRERY_CAPACITY_UNREQUESTED_FILE
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS'
capacity.sh: what the nodes can hold, from the live cluster. Read-only (three kubectl gets, one kubelet metrics read per node and four Prometheus queries through the API server).

Usage: scripts/capacity.sh [-q]
       scripts/capacity.sh -h

Prints, per node, the allocatable memory and CPU, the summed requests of its Pods (static and DaemonSet Pods included) and the working
set its containers use now. Then two checks:

  1. "all requests fit with NODE down", for each node in turn: the requests of every Pod on the other nodes, plus the Pods of NODE that can
     move (not DaemonSet or static Pods: those stay with their node), must not exceed the other nodes' allocatable. Memory and CPU, summed
     (it does not pack Pods: a Pod larger than any one node's room would still fail to schedule).
  2. "requests cover the p95 of use", for every container, at any size, over its life (at most 24 h, read from Prometheus through the
     API server's proxy). Memory FAILS, per container, when the p95 of its memory in use (RSS, the anonymous memory the kernel cannot
     reclaim without swap) is above its request (an under-request is what let the scheduler overcommit a node). The working set also
     counts page cache, which the kernel reclaims and charges to the first Pod that read the file, so a working set above the request
     with an RSS below it only WARNS (under node pressure the kubelet evicts that Pod first). A container with a working set but no RSS
     series is judged on its working set, the safe fallback. Memory WARNS, once per workload (namespace, owner and container; static
     Pods group across nodes), when the request is above 1.5 x the highest p95 among the workload's replicas and at least 64 MiB above
     it (an over-request keeps the one-node-down sums on the safe side, and a history of hours cannot justify lowering one: that needs
     at least a day, including an upgrade or rebuild, and a deliberate change). CPU only WARNS, per container, when the p95 of its CPU
     use is above its CPU request (not for an allowance-file container with no CPU request: it cannot carry one). A container with under
     1 h of history is not judged (–): a restart, a young cache or TSDB says nothing about steady use. Without Prometheus the check is
     skipped. A request equal to the limit is not warned about (it is the out-of-memory line, not an estimate of use).

A component whose Pods cannot carry a memory request (Longhorn's instance manager) is listed in capacity/unrequested.tsv (namespace,
container, MiB per node, measured, reason; ORRERY_CAPACITY_UNREQUESTED_FILE names another file): its allowance counts for each node that
keeps its Pod in check 1, and in check 2 it is a known ✓ with the reason, unless it uses more than the allowance. The allowance is compared
with the RSS p95, like a request, or with the working set when there is no RSS series.

Pods that are not Running or Pending hold no room and are left out. An init container counts only when it is larger than all the
containers together (the Kubernetes rule for a Pod's effective request).
Environment:
  ORRERY_CAPACITY_UNREQUESTED_FILE  the allowance file (default capacity/unrequested.tsv)
Examples:
  make capacity-check
  scripts/capacity.sh -q
EOS
  help_common
}
parse_args "$@"
[ ${#args[@]} -eq 0 ] || usage_error "no arguments expected, got: ${args[*]}"
need_lab cluster
need_cmd jq
need_cluster

state_dir=$(orrery_state_dir)
use_kubeconfig "${state_dir}/kubeconfig"
work="$(make_private_dir)"
cleanup_add "${work}"

run_banner "capacity"
banner "capacity" "allocatable, requests and use per node, and the room with one node down"

# Kubernetes quantities in MiB (memory) and millicores (CPU).
read -r -d '' JQLIB <<'EOJ' || true
def q($s): ($s | tostring) as $t | ($t | capture("^(?<n>[0-9.]+(e[+-]?[0-9]+)?)(?<u>[A-Za-z]*)$")) as $c
  | ($c.n | tonumber) * ({"": 1, "Ki": 1024, "Mi": 1048576, "Gi": 1073741824, "Ti": 1099511775232, "k": 1000, "K": 1000, "M": 1000000, "G": 1000000000, "m": 0.001}[$c.u]);
def mib($s): if $s == null then 0 else q($s) / 1048576 end;
def mcpu($s): if $s == null then 0 else q($s) * 1000 end;
EOJ

run_read "${KC[@]}" get nodes -o json >"${work}/nodes.json" || die "cannot read the nodes"
run_read "${KC[@]}" get pods -A -o json >"${work}/pods.json" || die "cannot read the Pods"
jq -r "${JQLIB}"' .items[] | [.metadata.name, mib(.status.allocatable.memory), mcpu(.status.allocatable.cpu)] | @tsv' "${work}/nodes.json" >"${work}/nodes.tsv"
# node, class (static: held by the kubelet; daemon: one per node; moves: the rest), request memory MiB, request CPU m: a Pod's
# effective request is the larger of the sum of its containers and its largest init container.
jq -r "${JQLIB}"'
  .items[] | select(.spec.nodeName != null and (.status.phase == "Running" or .status.phase == "Pending"))
  | (.spec.containers | map(mib(.resources.requests.memory)) | add // 0) as $cm
  | (.spec.containers | map(mcpu(.resources.requests.cpu)) | add // 0) as $cc
  | ((.spec.initContainers // []) | map(mib(.resources.requests.memory)) | max // 0) as $im
  | ((.spec.initContainers // []) | map(mcpu(.resources.requests.cpu)) | max // 0) as $ic
  | [.spec.nodeName,
     (if (.metadata.annotations["kubernetes.io/config.mirror"] != null) or any(.metadata.ownerReferences[]?; .kind == "Node") then "static"
      elif any(.metadata.ownerReferences[]?; .kind == "DaemonSet") then "daemon" else "moves" end),
     ([$cm, $im] | max), ([$cc, $ic] | max)] | @tsv' "${work}/pods.json" >"${work}/pods.tsv"
# namespace, pod, container, request MiB, limit MiB (0: none), node, workload (the owner without a ReplicaSet's hash; "static" for a Pod of
# the kubelet), CPU request m
jq -r "${JQLIB}"'
  .items[] | select(.spec.nodeName != null and (.status.phase == "Running" or .status.phase == "Pending"))
  | .metadata as $m | .spec.nodeName as $node
  | (if ($m.annotations["kubernetes.io/config.mirror"] != null) or any($m.ownerReferences[]?; .kind == "Node") then "static"
     else ($m.ownerReferences[0]? // {kind: "", name: $m.name}) | if .kind == "ReplicaSet" then (.name | sub("-[a-z0-9]+$"; "")) else .name end end) as $w
  | .spec.containers[]
  | [$m.namespace, $m.name, .name, mib(.resources.requests.memory), mib(.resources.limits.memory), $node, $w, mcpu(.resources.requests.cpu)] | @tsv' "${work}/pods.json" >"${work}/containers.tsv"
# The allowance file: components whose Pods cannot carry a memory request. namespace, container, MiB per node, reason (no header, no comments).
allow_file="${ORRERY_CAPACITY_UNREQUESTED_FILE:-${REPO_ROOT}/capacity/unrequested.tsv}"
tail -n +2 "${allow_file}" | awk -F'\t' 'NF >= 5 {print $1 "\t" $2 "\t" $3 "\t" $5}' >"${work}/allow.tsv"
# namespace, pod, container, working set MiB, the node: what each node uses now (the table).
: >"${work}/use.tsv"
while IFS=$'\t' read -r n _ _; do
  run_read "${KC[@]}" get --raw "/api/v1/nodes/${n}/proxy/metrics/resource" >"${work}/metrics-${n}.txt" || die "cannot read the kubelet metrics of ${n}"
  awk -v node="${n}" '/^container_memory_working_set_bytes\{/ {
      c = $0; sub(/.*container="/, "", c); sub(/".*/, "", c)
      ns = $0; sub(/.*namespace="/, "", ns); sub(/".*/, "", ns)
      p = $0; sub(/.*pod="/, "", p); sub(/".*/, "", p)
      v = $0; sub(/^[^ ]* /, "", v); sub(/ .*/, "", v)
      printf "%s\t%s\t%s\t%.1f\t%s\n", ns, p, c, v / 1048576, node }' "${work}/metrics-${n}.txt" >>"${work}/use.tsv"
done <"${work}/nodes.tsv"
# namespace, pod, container, p95 of the working set over the container's life (at most 24 h) in MiB, its age in seconds (p95.tsv); the same
# with the p95 of the CPU use in millicores (cpu.tsv): the use check judges a request against these, not against one sample.
# Through the API server's proxy to the Prometheus Service (no port-forward).
prom() { # PROMQL: the query's result as TSV: namespace, pod, container, value
  local q
  q="$(jq -rn --arg q "$1" '$q | @uri')"
  run_read "${KC[@]}" get --raw "/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy/api/v1/query?query=${q}" |
    jq -r '.data.result[] | [.metric.namespace, .metric.pod, .metric.container, .value[1]] | @tsv'
}
prom_ok=1
{
  prom 'quantile_over_time(0.95, container_memory_working_set_bytes{container!="",container!="POD"}[24h])' >"${work}/p95.raw" &&
    prom 'quantile_over_time(0.95, container_memory_rss{container!="",container!="POD"}[24h])' >"${work}/rss.raw" &&
    prom 'time() - container_start_time_seconds{container!="",container!="POD"}' >"${work}/age.raw" &&
    prom 'quantile_over_time(0.95, rate(container_cpu_usage_seconds_total{container!="",container!="POD"}[5m])[24h:1m])' >"${work}/cpu.raw"
} 2>/dev/null || prom_ok=0
if [[ "${prom_ok}" == 1 ]]; then
  # One verdict per container (namespace, pod, container), by its highest series. A restarted container, or a static or StatefulSet Pod
  # re-created under the same name, leaves its old series in the 24 h window; the old container's use is real use of the same workload.
  reduce_max() { # SCALE FILE: namespace, pod, container, highest value x SCALE, age (from age.raw)
    awk -F'\t' -v scale="$1" 'FNR == NR { age[$1 "\t" $2 "\t" $3] = $4; next }
      { k = $1 "\t" $2 "\t" $3; if (!(k in mx)) ord[++n] = k; if (!(k in mx) || $4 + 0 > mx[k]) mx[k] = $4 + 0 }
      END { for (i = 1; i <= n; i++) { k = ord[i]; printf "%s\t%.1f\t%d\n", k, mx[k] * scale, (k in age) ? age[k] : 0 } }' "${work}/age.raw" "$2"
  }
  reduce_max 0.00000095367431640625 "${work}/p95.raw" >"${work}/p95.tsv"
  reduce_max 1000 "${work}/cpu.raw" >"${work}/cpu.tsv"
  reduce_max 0.00000095367431640625 "${work}/rss.raw" >"${work}/rss.tsv"
else
  : >"${work}/rss.tsv"
  : >"${work}/p95.tsv"
  : >"${work}/cpu.tsv"
  warn "Prometheus cannot be read through the API server: the use check is skipped (is the monitoring Application up?)"
fi

# One awk pass: the table, then a line per check (OK/BAD) for the shell to turn into ✓ and ✗.
awk -F'\t' '
  FILENAME ~ /allow.tsv$/ { allow[$1 "/" $2] = $3; next }
  FILENAME ~ /containers.tsv$/ { if (($1 "/" $3) in allow && $4 == 0) { am_[$6] += allow[$1 "/" $3]; at_ += allow[$1 "/" $3] } next }
  FILENAME ~ /nodes.tsv$/ { order[++nn] = $1; am[$1] = $2; ac[$1] = $3; at += $2; atc += $3; next }
  FILENAME ~ /pods.tsv$/ { rm[$1] += $3; rc[$1] += $4; tm += $3; tc += $4; if ($2 != "moves") { sm[$1] += $3; sc[$1] += $4 } next }
  FILENAME ~ /use.tsv$/ { um[$5] += $4; next }
  END {
    printf "TABLE\tnode\tallocatable MiB\trequests MiB\tuse MiB\tCPU requests m / allocatable m\n"
    for (i = 1; i <= nn; i++) { n = order[i]
      printf "TABLE\t%s\t%.0f\t%.0f (%.0f %%)\t%.0f\t%.0f / %.0f\n", n, am[n], rm[n], 100 * rm[n] / am[n], um[n], rc[n], ac[n] }
    for (i = 1; i <= nn; i++) { n = order[i]
      need = tm + at_ - sm[n] - am_[n]; avail = at - am[n]; needc = tc - sc[n]; availc = atc - ac[n]
      printf "%s\t%s\t%.0f\t%.0f\t%.0f\t%.0f\n", (need <= avail && needc <= availc) ? "FITS" : "NOFIT", n, need, avail, needc, availc }
  }' "${work}/allow.tsv" "${work}/nodes.tsv" "${work}/pods.tsv" "${work}/containers.tsv" "${work}/use.tsv" >"${work}/out.tsv"

while IFS=$'\t' read -r kind a b c d e; do
  case "${kind}" in
    TABLE) [[ "${quiet}" == 1 ]] || printf '%-12s %16s %20s %10s %30s\n' "${a}" "${b}" "${c}" "${d}" "${e}" >&2 ;;
    FITS) pass "all requests fit with ${a} down: ${b} MiB of requests, ${c} MiB allocatable on the other nodes (CPU ${d} m of ${e} m)" ;;
    NOFIT) fail "all requests fit with ${a} down: ${b} MiB of requests, ${c} MiB allocatable on the other nodes (CPU ${d} m of ${e} m)" ;;
  esac
done <"${work}/out.tsv"

# Every container with a p95: memory FAIL when the p95 is above the request; memory WARN per workload (highest p95 of its replicas) when the
# request is above 1.5 x it and 64 MiB or more above it; CPU WARN per container when the p95 is above the request. FILENAME cpu.tsv is read
# last: it has the same key columns as p95.tsv, with millicores.
awk -F'\t' '
  FILENAME ~ /allow.tsv$/ { allow[$1 "/" $2] = $3; why[$1 "/" $2] = $4; next }
  FILENAME ~ /containers.tsv$/ { req[$1 "/" $2 "/" $3] = $4; lim[$1 "/" $2 "/" $3] = $5; wl[$1 "/" $2 "/" $3] = $1 "/" $7 " " $3; creq[$1 "/" $2 "/" $3] = $8; next }
  FILENAME ~ /rss.tsv$/ { rss[$1 "/" $2 "/" $3] = $4; next }
  FILENAME ~ /cpu.tsv$/ { k = $1 "/" $2 "/" $3
    if (k in req && $5 >= 3600 && $4 > creq[k] && !(creq[k] == 0 && ($1 "/" $3) in allow)) printf "CPU\t%s/%s %s uses a CPU p95 of %.0f m, above its request of %.0f m\n", $1, $2, $3, $4, creq[k]
    next }
  { k = $1 "/" $2 "/" $3; if (!(k in req)) next
    if ($5 < 3600) { young++; next }
    seen++
    if (req[k] == 0 && ($1 "/" $3) in allow) {
      a = allow[$1 "/" $3]; u = (k in rss) ? rss[k] : $4; r = (k in rss) ? " (RSS p95)" : ""
      if (u > a) printf "OVER\t%s %s uses %.0f MiB%s, over its allowance of %s MiB per node\n", $2, $3, u, (k in rss) ? " of memory in use (RSS p95)" : "", a
      else printf "OKA\t%s %s has no request and uses %.0f MiB%s: allowed %s MiB per node (%s)%s\n", $2, $3, u, r, a, why[$1 "/" $3], ((k in rss) && $4 > a) ? sprintf("; working set p95 %.0f MiB, the rest page cache", $4) : ""
      next }
    if ($5 < amin || amin == 0) amin = $5; if ($5 > amax) amax = $5
    if (k in rss) {
      if (rss[k] > req[k]) { printf "BAD\t%s/%s %s asks %.0f MiB and its memory in use (RSS p95) is %.0f MiB\n", $1, $2, $3, req[k], rss[k]; next }
      if ($4 > req[k]) printf "WARN2\t%s/%s %s: working set p95 %.0f MiB is over its request %.0f MiB, but its memory in use (RSS p95 %.0f MiB) is not: the rest is page cache, which the kernel reclaims; under node pressure the kubelet evicts this Pod first\n", $1, $2, $3, $4, req[k], rss[k]
    } else if ($4 > req[k]) { printf "BAD\t%s/%s %s asks %.0f MiB and its p95 is %.0f MiB\n", $1, $2, $3, req[k], $4; next }
    if (lim[k] > 0 && lim[k] == req[k]) next
    w = wl[k]; if (!(w in wreq)) order[++nw] = w
    if ($4 > wp[w] || !(w in wreq)) wp[w] = $4
    wreq[w] = req[k]; wn[w]++ }
  END {
    for (i = 1; i <= nw; i++) { w = order[i]
      if (wreq[w] > 1.5 * wp[w] && wreq[w] - wp[w] >= 64) printf "WARN\t%s asks %.0f MiB, %.1f x the highest p95 of its %d replica(s), %.0f MiB\n", w, wreq[w], wreq[w] / wp[w], wn[w], wp[w] }
    printf "SEEN\t%d containers checked over a history of %.1f to %.1f h (at most 24 h), %d with under 1 h of history not judged (–); memory fails when the RSS p95 is above the request (the working-set p95 when there is no RSS series); it warns when only the working set is over the request, and per workload above 1.5 x the highest working-set p95 and 64 MiB; CPU warns when the p95 is above the request\n", seen, amin / 3600, amax / 3600, young }' "${work}/allow.tsv" "${work}/containers.tsv" "${work}/rss.tsv" "${work}/p95.tsv" "${work}/cpu.tsv" >"${work}/off.tsv"
bad=0
while IFS=$'\t' read -r kind text; do
  case "${kind}" in
    BAD) fail "requests cover the p95 of use: ${text}" && bad=1 ;;
    WARN | WARN2 | CPU) warn "${text}" ;;
    OKA) pass "${text}" ;;
    OVER) fail "${text}" && bad=1 ;;
    SEEN) [[ "${bad}" == 1 ]] || pass "requests cover the p95 of use (${text})" ;;
  esac
done <"${work}/off.tsv"
summary
