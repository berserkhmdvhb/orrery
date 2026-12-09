#!/usr/bin/env bash
# What the nodes can hold: allocatable, the summed requests and the real use per node; whether every request still fits with any one node
# down; and whether each big container's request is close to what it uses. Read-only. Why: records/03-upgrades.md, "Requests match reality".
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS'
capacity.sh: what the nodes can hold, from the live cluster. Read-only (three kubectl gets, one kubelet metrics read per node and two Prometheus queries through the API server).

Usage: scripts/capacity.sh [-q]
       scripts/capacity.sh -h

Prints, per node, the allocatable memory and CPU, the summed requests of its Pods (static and DaemonSet Pods included) and the working
set its containers use now. Then two checks:

  1. "all requests fit with NODE down", for each node in turn: the requests of every Pod on the other nodes, plus the Pods of NODE that can
     move (not DaemonSet or static Pods: those stay with their node), must not exceed the other nodes' allocatable. Memory and CPU, summed
     (it does not pack Pods: a Pod larger than any one node's room would still fail to schedule).
  2. "requests cover the p95 of use", for each container whose working set has a p95 of at least 100 MiB over its life (at most 24 h,
     read from Prometheus through the API server's proxy): it FAILS when the p95 is above the request (an under-request is what let the
     scheduler overcommit a node) and only WARNS when the request is above 1.5 x the p95 (an over-request keeps the one-node-down sums on the
     safe side, and a history of hours cannot justify lowering one: that needs at least a day, including an upgrade or rebuild, and a
     deliberate change). A container with under 1 h of
     history is not judged (–): a restart, a young cache or TSDB says nothing about steady use. Without Prometheus the check is skipped. A request equal to the limit is skipped (it is the out-of-memory line, not an estimate of use).

A component whose Pods cannot carry a memory request (Longhorn's instance manager) is listed in capacity/unrequested.tsv (namespace,
container, MiB per node, measured, reason; ORRERY_CAPACITY_UNREQUESTED names another file): its allowance counts for each node that
keeps its Pod in check 1, and in check 2 it is a known ✓ with the reason, unless it uses more than the allowance.

Pods that are not Running or Pending hold no room and are left out. An init container counts only when it is larger than all the
containers together (the Kubernetes rule for a Pod's effective request).
Examples:
  make capacity
  scripts/capacity.sh -q
EOS
  help_common
}
parse_args "$@"
[ ${#ARGS[@]} -eq 0 ] || usage_error "no arguments expected, got: ${ARGS[*]}"
require_lab cluster
need_cmd jq

state_dir="${HOME}/.local/state/orrery"
KC=(kubectl --kubeconfig "${state_dir}/kubeconfig")
work="$(mktemp -d)"
cleanup_add "${work}"

banner "capacity" "allocatable, requests and use per node, and the room with one node down"

# Kubernetes quantities in MiB (memory) and millicores (CPU).
read -r -d '' JQLIB <<'EOJ' || true
def q($s): ($s | tostring) as $t | ($t | capture("^(?<n>[0-9.]+(e[+-]?[0-9]+)?)(?<u>[A-Za-z]*)$")) as $c
  | ($c.n | tonumber) * ({"": 1, "Ki": 1024, "Mi": 1048576, "Gi": 1073741824, "Ti": 1099511775232, "k": 1000, "K": 1000, "M": 1000000, "G": 1000000000, "m": 0.001}[$c.u]);
def mib($s): if $s == null then 0 else q($s) / 1048576 end;
def mcpu($s): if $s == null then 0 else q($s) * 1000 end;
EOJ

"${KC[@]}" get nodes -o json >"${work}/nodes.json" || die "cannot read the nodes (is the cluster up? make cluster-up)"
"${KC[@]}" get pods -A -o json >"${work}/pods.json" || die "cannot read the Pods"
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
# namespace, pod, container, request MiB, limit MiB (0: none), node
jq -r "${JQLIB}"'
  .items[] | select(.spec.nodeName != null and (.status.phase == "Running" or .status.phase == "Pending"))
  | .metadata as $m | .spec.nodeName as $node | .spec.containers[]
  | [$m.namespace, $m.name, .name, mib(.resources.requests.memory), mib(.resources.limits.memory), $node] | @tsv' "${work}/pods.json" >"${work}/containers.tsv"
# The allowance file: components whose Pods cannot carry a memory request. namespace, container, MiB per node, reason (no header, no comments).
allow_file="${ORRERY_CAPACITY_UNREQUESTED:-${ORRERY_ROOT}/capacity/unrequested.tsv}"
tail -n +2 "${allow_file}" | awk -F'\t' 'NF >= 5 {print $1 "\t" $2 "\t" $3 "\t" $5}' >"${work}/allow.tsv"
# namespace, pod, container, working set MiB, the node: what each node uses now (the table).
: >"${work}/use.tsv"
while IFS=$'\t' read -r n _ _; do
  "${KC[@]}" get --raw "/api/v1/nodes/${n}/proxy/metrics/resource" >"${work}/metrics-${n}.txt" || die "cannot read the kubelet metrics of ${n}"
  awk -v node="${n}" '/^container_memory_working_set_bytes\{/ {
      c = $0; sub(/.*container="/, "", c); sub(/".*/, "", c)
      ns = $0; sub(/.*namespace="/, "", ns); sub(/".*/, "", ns)
      p = $0; sub(/.*pod="/, "", p); sub(/".*/, "", p)
      v = $0; sub(/^[^ ]* /, "", v); sub(/ .*/, "", v)
      printf "%s\t%s\t%s\t%.1f\t%s\n", ns, p, c, v / 1048576, node }' "${work}/metrics-${n}.txt" >>"${work}/use.tsv"
done <"${work}/nodes.tsv"
# namespace, pod, container, p95 of the working set over the container's life (at most 24 h) in MiB, its age in seconds: the use check
# judges a request against this, not against one sample. Through the API server's proxy to the Prometheus Service (no port-forward).
prom() { # PROMQL: the query's result as TSV: namespace, pod, container, value
  local q
  q="$(jq -rn --arg q "$1" '$q | @uri')"
  "${KC[@]}" get --raw "/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy/api/v1/query?query=${q}" |
    jq -r '.data.result[] | [.metric.namespace, .metric.pod, .metric.container, .value[1]] | @tsv'
}
prom_ok=1
{
  prom 'quantile_over_time(0.95, container_memory_working_set_bytes{container!="",container!="POD"}[24h])' >"${work}/p95.raw" &&
    prom 'time() - container_start_time_seconds{container!="",container!="POD"}' >"${work}/age.raw"
} 2>/dev/null || prom_ok=0
if [[ "${prom_ok}" == 1 ]]; then
  awk -F'\t' 'FNR == NR { age[$1 "\t" $2 "\t" $3] = $4; next }
    { k = $1 "\t" $2 "\t" $3; printf "%s\t%.1f\t%d\n", k, $4 / 1048576, (k in age) ? age[k] : 0 }' "${work}/age.raw" "${work}/p95.raw" >"${work}/p95.tsv"
else
  : >"${work}/p95.tsv"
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
    TABLE) [[ "${QUIET}" == 1 ]] || printf '%-12s %16s %20s %10s %30s\n' "${a}" "${b}" "${c}" "${d}" "${e}" >&2 ;;
    FITS) pass "all requests fit with ${a} down: ${b} MiB of requests, ${c} MiB allocatable on the other nodes (CPU ${d} m of ${e} m)" ;;
    NOFIT) fail "all requests fit with ${a} down: ${b} MiB of requests, ${c} MiB allocatable on the other nodes (CPU ${d} m of ${e} m)" ;;
  esac
done <"${work}/out.tsv"

# Each container that uses 100 MiB or more: request within 25 % of use, unless the request is the limit.
awk -F'\t' '
  FILENAME ~ /allow.tsv$/ { allow[$1 "/" $2] = $3; why[$1 "/" $2] = $4; next }
  FILENAME ~ /containers.tsv$/ { req[$1 "/" $2 "/" $3] = $4; lim[$1 "/" $2 "/" $3] = $5; next }
  { k = $1 "/" $2 "/" $3; if (!(k in req) || $4 < 100) next
    if ($5 < 3600) { young++; next }
    seen++
    if (req[k] == 0 && ($1 "/" $3) in allow) {
      if ($4 <= allow[$1 "/" $3]) printf "OKA\t%s %s has no request and uses %.0f MiB: allowed %s MiB per node (%s)\n", $2, $3, $4, allow[$1 "/" $3], why[$1 "/" $3]
      else printf "OVER\t%s %s uses %.0f MiB, over its allowance of %s MiB per node\n", $2, $3, $4, allow[$1 "/" $3]
      next }
    if (lim[k] > 0 && lim[k] == req[k]) next
    if ($5 < amin || amin == 0) amin = $5; if ($5 > amax) amax = $5
    if ($4 > req[k]) printf "BAD\t%s/%s %s asks %.0f MiB and its p95 is %.0f MiB\n", $1, $2, $3, req[k], $4
    else if (req[k] > 1.5 * $4) printf "WARN\t%s/%s %s asks %.0f MiB, %.1f x its p95 of %.0f MiB\n", $1, $2, $3, req[k], req[k] / $4, $4 }
  END { printf "SEEN\t%d containers with a p95 of 100 MiB or more checked over a history of %.1f to %.1f h (at most 24 h), %d with under 1 h of history not judged (–); it fails when the p95 is above the request, warns above 1.5 x\n", seen, amin / 3600, amax / 3600, young }' "${work}/allow.tsv" "${work}/containers.tsv" "${work}/p95.tsv" >"${work}/off.tsv"
bad=0
while IFS=$'\t' read -r kind text; do
  case "${kind}" in
    BAD) fail "requests cover the p95 of use: ${text}" && bad=1 ;;
    WARN) warn "${text}" ;;
    OKA) pass "${text}" ;;
    OVER) fail "${text}" && bad=1 ;;
    SEEN) [[ "${bad}" == 1 ]] || pass "requests cover the p95 of use (${text})" ;;
  esac
done <"${work}/off.tsv"
summary
