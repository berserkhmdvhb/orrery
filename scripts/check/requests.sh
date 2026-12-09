#!/usr/bin/env bash
# Every container (init containers included) of every Deployment, StatefulSet, DaemonSet, Job, CronJob and Pod in the given manifests
# carries a memory request, apart from the documented allowlist: a container with none is BestEffort for memory, and the kernel kills it
# first (records/03-upgrades.md, "The Gateway's CPU"). Run by make gitops-lint on the render of every chart and by tests/requests.bats.
set -Eeuo pipefail
# shellcheck source=../lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

usage() {
  cat <<'EOS'
requests.sh: every container of every workload in FILE... has a memory request, or is on the allowlist. A check script.

Usage: scripts/check/requests.sh [-q] [--strict] FILE...
       scripts/check/requests.sh -h

  --strict  also fail on an allowlist line that matches no container of FILE... (use it with the full render)

The allowlist is capacity/no-memory-request.tsv (kind, namespace/name, container, reason; a header line); ORRERY_REQUESTS_ALLOW names
another. A component whose Pods a chart creates itself and cannot carry a request is in capacity/unrequested.tsv (make capacity).
One ✗ line per container with no request, then the result line. Exit 1 on any.

Examples:
  scripts/check/requests.sh talos/manifests/cilium.yaml
EOS
  help_common
}
STRICT=0
script_opt() { [[ "$1" == --strict ]] && STRICT=1; }
parse_args "$@"
set -- "${ARGS[@]}"
need_cmd yq jq
[[ "$#" -gt 0 ]] || die "no manifest given (usage: scripts/check/requests.sh FILE...)"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
allow="${ORRERY_REQUESTS_ALLOW:-${root}/capacity/no-memory-request.tsv}"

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
    [$o.kind, ($o.metadata.namespace // "-") + "/" + $o.metadata.name, $c.name, ($c.resources.requests.memory // "")] | @tsv' >>"${rows}"
done
[[ -s "${rows}" ]] || die "no workload found in $*"

awk -F'\t' -v strict="${STRICT}" '
  FILENAME == ARGV[1] { if (FNR > 1 && $1 != "") ok[$1 " " $2 " " $3] = 1; next }
  { seen[$1 " " $2 " " $3] = 1; n++
    if ($4 == "" && !(($1 " " $2 " " $3) in ok)) printf "BAD\t%s %s: container %s has no memory request\n", $1, $2, $3; else good++ }
  END { if (strict) for (k in ok) if (!(k in seen)) printf "BAD\tallowlist: %s matches no container\n", k
        printf "SUM\t%d containers, %d with a request or allowed\n", n, good }' "${allow}" "${rows}" >"${rows}.out"
cleanup_add "${rows}.out"
bad=0
while IFS=$'\t' read -r kind text; do
  case "${kind}" in
    BAD) fail "${text}" && bad=1 ;;
    SUM) [[ "${bad}" == 1 ]] || pass "every container has a memory request or is allowed (${text})" ;;
  esac
done <"${rows}.out"
summary
