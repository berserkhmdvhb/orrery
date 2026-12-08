#!/usr/bin/env bash
# A request probe through the Gateway: five requests a second, alternating /api/v1/health and /, a line per second, a result line.
# It only reads: it changes nothing in the cluster. Stdout is the data (the per-second lines and the result line).
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS'
probe.sh: send requests through the Gateway and show which fail (a lab script: it needs the cluster's Gateway).

Usage: scripts/probe.sh run SECONDS
       scripts/probe.sh -h

  run SECONDS  one request every 200 ms for SECONDS seconds (a positive integer), alternating /api/v1/health and /.
               Any answer that is not 2xx, a 000 or a curl error is a failure. One line per second:
                 ✓ 12:00:01 5/5
                 ✗ 12:00:02 3/5 (503 ×1, 000 ×1)
               then the result line: total, failed, the count per code, and the longest run of consecutive failed
               seconds (the window). Exit 1 on any failure.

Environment:
  PROBE_HOST    the host name (default app.orrery.test)
  PROBE_ADDR    the Gateway's address (default: spec.addresses[0].value of the Gateway in gitops/gateway/gateway.yaml)
  PROBE_CACERT  the CA certificate (default ~/.local/state/orrery/orrery-ca.crt; make ca-cert writes it)
Examples:
  make probe SECONDS=300
  scripts/probe.sh run 30
EOS
  help_common
}
parse_args "$@"
set -- "${ARGS[@]}"
[[ "${1:-}" == run ]] || usage_error "a subcommand is required: run SECONDS"
[[ $# -eq 2 && "$2" =~ ^[1-9][0-9]*$ ]] || usage_error "SECONDS must be a positive integer"
secs=$2
need_cmd curl

host="${PROBE_HOST:-app.orrery.test}"
cacert="${PROBE_CACERT:-${HOME}/.local/state/orrery/orrery-ca.crt}"
[[ -f "${cacert}" ]] || die "${cacert} is missing: run make ca-cert"
if [[ -z "${PROBE_ADDR:-}" ]]; then
  need_cmd yq
  PROBE_ADDR="$(yq 'select(.kind == "Gateway") | .spec.addresses[0].value' "${ORRERY_ROOT}/gitops/gateway/gateway.yaml")"
  [[ -n "${PROBE_ADDR}" && "${PROBE_ADDR}" != null ]] || die "no spec.addresses[0].value in gitops/gateway/gateway.yaml: set PROBE_ADDR"
fi
addr="${PROBE_ADDR}"

paths=(/api/v1/health /)
declare -A total_codes
total=0 failed=0 run=0 longest=0
slot=$((${EPOCHREALTIME/./}))
for ((s = 0; s < secs; s++)); do
  good=0
  declare -A codes=()
  for ((i = 0; i < 5; i++)); do
    code="$(curl --silent --cacert "${cacert}" --resolve "${host}:443:${addr}" --max-time 1 -o /dev/null -w '%{http_code}' \
      "https://${host}${paths[i % 2]}" 2>/dev/null || true)"
    [[ "${code}" =~ ^[0-9]{3}$ ]] || code=000
    total=$((total + 1))
    total_codes[${code}]=$((${total_codes[${code}]:-0} + 1))
    if [[ "${code}" == 2?? ]]; then
      good=$((good + 1))
    else
      failed=$((failed + 1))
      codes[${code}]=$((${codes[${code}]:-0} + 1))
    fi
    slot=$((slot + 200000))
    left=$((slot - ${EPOCHREALTIME/./}))
    if ((left > 0)); then sleep "$(printf '0.%06d' "${left}")"; fi
  done
  now="$(date +%H:%M:%S)"
  if ((good == 5)); then
    printf '✓ %s 5/5\n' "${now}"
    run=0
  else
    detail=''
    for c in $(printf '%s\n' "${!codes[@]}" | sort); do detail+="${detail:+, }${c} ×${codes[${c}]}"; done
    printf '✗ %s %s/5 (%s)\n' "${now}" "${good}" "${detail}"
    run=$((run + 1))
    ((run <= longest)) || longest=${run}
  fi
done

detail=''
for c in $(printf '%s\n' "${!total_codes[@]}" | sort); do detail+="${detail:+, }${c} ×${total_codes[${c}]}"; done
_SUMMARIZED=1
if ((failed > 0)); then
  printf '✗ %s requests, %s failed; %s; longest failed run %s s\n' "${total}" "${failed}" "${detail}" "${longest}"
  exit 1
fi
printf '✓ %s requests, 0 failed; %s; longest failed run 0 s\n' "${total}" "${detail}"
