#!/usr/bin/env bash
# Every container (init containers included) of every Deployment, StatefulSet, DaemonSet, Job, CronJob and Pod in the given manifests
# carries a memory request and a CPU request, apart from the documented allowlists: a container with no memory request is BestEffort, and
# the kernel kills it first; one with no CPU request gets the minimum cpu.weight and stalls when its node is busy (records/0003-upgrades.md,
# "The Gateway's CPU"). Run by make gitops-lint on the render of every chart and by tests/requests.bats.
# Usage: scripts/check/requests.sh [-q] [--strict] FILE...
# Environment: ORRERY_REQUESTS_ALLOW_FILE, ORRERY_REQUESTS_CPU_ALLOW_FILE
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

usage() {
  cat <<'EOS'
requests.sh: every container of every workload in FILE... has a memory request and a CPU request, or is on the allowlist. A check script.

Usage: scripts/check/requests.sh [-q] [--strict] FILE...
       scripts/check/requests.sh -h

  --strict  also fail on an allowlist line that matches no container of FILE... (use it with the full render)

The allowlists are capacity/no-memory-request.tsv and capacity/no-cpu-request.tsv (kind, namespace/name, container, reason; a header
line); ORRERY_REQUESTS_ALLOW_FILE and ORRERY_REQUESTS_CPU_ALLOW_FILE name others. A component whose Pods a chart creates itself and cannot carry
a memory request is also in capacity/unrequested.tsv (make capacity-check).
One ✗ line per container with no request, then the result line per resource. Exit 1 on any.

Environment:
  ORRERY_REQUESTS_ALLOW_FILE      the memory allow-list (default capacity/no-memory-request.tsv)
  ORRERY_REQUESTS_CPU_ALLOW_FILE  the CPU allow-list (default capacity/no-cpu-request.tsv)
Examples:
  scripts/check/requests.sh talos/manifests/cilium.yaml
EOS
  help_common
}
STRICT=0
script_opt() { [[ "$1" == --strict ]] && STRICT=1; }
parse_args "$@"
set -- "${args[@]}"
need_cmd yq jq
[[ "$#" -gt 0 ]] || die "no manifest given (usage: scripts/check/requests.sh FILE...)"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
allow_memory="${ORRERY_REQUESTS_ALLOW_FILE:-${root}/capacity/no-memory-request.tsv}"
allow_cpu="${ORRERY_REQUESTS_CPU_ALLOW_FILE:-${root}/capacity/no-cpu-request.tsv}"

rows="$(mktemp)"
cleanup_add "${rows}"
for f in "$@"; do
  [[ -s "${f}" ]] || die "${f} is empty or missing"
  yq -o=json '.' "${f}" | jq -r '
    select(.kind != null) | . as $o |
    (if $o.kind == "CronJob" then $o.spec.jobTemplate.spec.template.spec
     elif ($o.kind | IN("Deployment", "StatefulSet", "DaemonSet", "Job", "ReplicaSet")) then $o.spec.template.spec
     elif $o.kind == "Pod" then $o.spec else empty end) as $s |
    (($s.containers // [])[], ($s.initContainers // [])[]) as $c |
    [$o.kind, ($o.metadata.namespace // "-") + "/" + $o.metadata.name, $c.name, ($c.resources.requests.memory // ""), ($c.resources.requests.cpu // "")] | @tsv' >>"${rows}"
done
[[ -s "${rows}" ]] || die "no workload found in $*"

for res in memory cpu; do
  col=4 allow="${allow_memory}" label=memory
  [[ "${res}" == memory ]] || { col=5 allow="${allow_cpu}" label=CPU; }
  awk -F'\t' -v strict="${STRICT}" -v col="${col}" -v label="${label}" '
    FILENAME == ARGV[1] { if (FNR > 1 && $1 != "") ok[$1 " " $2 " " $3] = 1; next }
    { seen[$1 " " $2 " " $3] = 1; n++
      if ($col == "" && !(($1 " " $2 " " $3) in ok)) printf "BAD\t%s %s: container %s has no %s request\n", $1, $2, $3, label; else good++ }
    END { if (strict) for (k in ok) if (!(k in seen)) printf "BAD\t%s allowlist: %s matches no container\n", label, k
          printf "SUM\t%d containers, %d with a request or allowed\n", n, good }' "${allow}" "${rows}" >"${rows}.out"
  cleanup_add "${rows}.out"
  res_bad=0
  while IFS=$'\t' read -r kind text; do
    case "${kind}" in
      BAD) fail "${text}" && res_bad=1 ;;
      SUM) [[ "${res_bad}" == 1 ]] || pass "every container has a ${label} request or is allowed (${text})" ;;
    esac
  done <"${rows}.out"
done
summary
