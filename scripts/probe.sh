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
                 ✗ 12:00:02 3/5 (000 ×1, 503 ×1: curl 28 ×1)
               The curl exit codes of the 000s follow the colon (7 connect failed, 28 timeout, 52 empty reply, 56 receive failure).
               then the result line: total, failed, the count per code, and the longest run of consecutive failed
               seconds (the window). Exit 1 on any failure.

Environment:
  PROBE_HOST    the host name (default app.orrery.test)
  PROBE_ADDR    the address to connect to (default: spec.addresses[0].value of the Gateway in gitops/gateway/gateway.yaml; ORRERY_ENV=ovh:
                api_address in endpoints.json of the state dir, the load balancer's floating IP, port 443; it is never printed)
  PROBE_CACERT  the CA certificate (default ~/.local/state/orrery/orrery-ca.crt (ORRERY_ENV=ovh: ~/.local/state/orrery/ovh); make ca-cert writes it)
Examples:
  make probe DURATION=300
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
cacert="${PROBE_CACERT:-$(orrery_state_dir)/orrery-ca.crt}"
[[ -f "${cacert}" ]] || die "${cacert} is missing: run make ca-cert"
if [[ -z "${PROBE_ADDR:-}" && "${ORRERY_ENV}" == ovh ]]; then
  # The Gateway runs on the host network behind the load balancer: the address is the floating IP, which only the state dir knows.
  need_cmd yq
  ep="$(orrery_endpoints_file)"
  [[ -f "${ep}" ]] || die "${ep} is missing: run make up ORRERY_ENV=ovh, or set PROBE_ADDR"
  PROBE_ADDR="$(yq -o=yaml '.api_address' "${ep}")"
  [[ "${PROBE_ADDR}" =~ ^[0-9A-Fa-f:.]+$ ]] || die "no usable api_address in ${ep}: set PROBE_ADDR"
elif [[ -z "${PROBE_ADDR:-}" ]]; then
  need_cmd yq
  PROBE_ADDR="$(yq 'select(.kind == "Gateway") | .spec.addresses[0].value' "${ORRERY_ROOT}/gitops/gateway/gateway.yaml")"
  [[ -n "${PROBE_ADDR}" && "${PROBE_ADDR}" != null ]] || die "no spec.addresses[0].value in gitops/gateway/gateway.yaml: set PROBE_ADDR"
fi
addr="${PROBE_ADDR}"
run_banner "probe"

paths=(/api/v1/health /)
dir="$(mktemp -d)"
cleanup_add "${dir}"
declare -A total_codes
total=0 failed=0 skipped=0 run=0 longest=0 first_fail='' last_fail=''
pids=() cur=()

# print_second S START: wait for second S's requests, print its line stamped with its scheduled start (epoch seconds START), tally it.
print_second() {
  local s=$1 start=$2 f code rc good=0 n=0 detail='' c stamp rcs
  local -A codes=() rccodes=()
  for f in ${pids[@]+"${pids[@]}"}; do wait "${f}" || true; done
  pids=()
  for f in "${dir}/${s}".*; do
    [[ -e "${f}" ]] || continue
    read -r code rc <"${f}" || true
    [[ "${code}" =~ ^[0-9]{3}$ ]] || code=000
    n=$((n + 1))
    total=$((total + 1))
    total_codes[${code}]=$((${total_codes[${code}]:-0} + 1))
    if [[ "${code}" == 2?? ]]; then
      good=$((good + 1))
    else
      failed=$((failed + 1))
      codes[${code}]=$((${codes[${code}]:-0} + 1))
      [[ "${code}" != 000 ]] || rccodes[${rc:-?}]=$((${rccodes[${rc:-?}]:-0} + 1))
    fi
  done
  ((n > 0)) || return 0
  printf -v stamp '%(%H:%M:%S)T' "${start}"
  if ((good == n)); then
    printf '✓ %s %s/%s\n' "${stamp}" "${good}" "${n}"
    run=0
  else
    for c in $(printf '%s\n' "${!codes[@]}" | sort); do detail+="${detail:+, }${c} ×${codes[${c}]}"; done
    if ((${#rccodes[@]} > 0)); then
      rcs=''
      for c in $(printf '%s\n' "${!rccodes[@]}" | sort -n); do rcs+="${rcs:+, }curl ${c} ×${rccodes[${c}]}"; done
      detail+=": ${rcs}"
    fi
    printf '✗ %s %s/%s (%s)\n' "${stamp}" "${good}" "${n}" "${detail}"
    run=$((run + 1))
    ((run <= longest)) || longest=${run}
    [[ -n "${first_fail}" ]] || first_fail=${stamp}
    last_fail=${stamp}
  fi
}

# Each request goes out at its own 200 ms slot on the wall clock, in the background, so a slow one never delays the next. Second S's
# line is printed after S+1's requests are launched (they have had at least 1 s, and --max-time 1 bounds them). A slot already more
# than 200 ms late is skipped, not fired in a burst.
t0=$((${EPOCHREALTIME/./}))
start0=$((t0 / 1000000))
for ((s = 0; s < secs; s++)); do
  for ((i = 0; i < 5; i++)); do
    target=$((t0 + s * 1000000 + i * 200000))
    left=$((target - ${EPOCHREALTIME/./}))
    if ((left > 0)); then
      sleep "$(printf '%d.%06d' $((left / 1000000)) $((left % 1000000)))"
    elif ((left < -200000)); then
      skipped=$((skipped + 1))
      continue
    fi
    (
      rc=0
      code="$(curl --silent --cacert "${cacert}" --resolve "${host}:443:${addr}" --max-time 1 -o /dev/null -w '%{http_code}' \
        "https://${host}${paths[i % 2]}" 2>/dev/null)" || rc=$?
      printf '%s %s' "${code}" "${rc}" >"${dir}/${s}.${i}"
    ) &
    cur+=("$!")
  done
  if ((s > 0)); then print_second $((s - 1)) $((start0 + s - 1)); fi
  pids=("${cur[@]}")
  cur=()
done
print_second $((secs - 1)) $((start0 + secs - 1))

detail=''
for c in $(printf '%s\n' "${!total_codes[@]}" | sort); do detail+="${detail:+, }${c} ×${total_codes[${c}]}"; done
_SUMMARIZED=1
skip=''
((skipped == 0)) || skip="; skipped ${skipped}"
if ((failed > 0)); then
  printf '✗ %s requests, %s failed; %s; longest failed run %s s; first failed %s, last failed %s%s\n' \
    "${total}" "${failed}" "${detail}" "${longest}" "${first_fail}" "${last_fail}" "${skip}"
  if grep -qsE ' 60$' "${dir}"/*.*; then
    printf 'the CA file does not match the cluster'"'"'s CA (curl 60): run make ca-cert\n' >&2
  fi
  exit 1
fi
printf '✓ %s requests, 0 failed; %s; longest failed run 0 s%s\n' "${total}" "${detail}" "${skip}"
