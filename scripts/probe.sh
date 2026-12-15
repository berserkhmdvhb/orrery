#!/usr/bin/env bash
# A request probe through the Gateway: five requests a second, alternating /api/v1/health and /, a line per second, a result line.
# It only reads: it changes nothing in the cluster. Stdout is the data (the per-second lines and the result line).
# Usage: scripts/probe.sh run --duration-seconds N [--host NAME] [--ca-cert-file FILE] [--address IP]
# Environment: none of its own (DRY_RUN and NO_COLOR are shared)
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS'
probe.sh: send requests through the Gateway and show which fail (a lab script: it needs the cluster's Gateway).

Usage: scripts/probe.sh run --duration-seconds N [--host NAME] [--ca-cert-file FILE] [--address IP]
       scripts/probe.sh -h

  run          one request every 200 ms for N seconds (--duration-seconds, a positive integer; the old positional SECONDS works until 2027-01-15, with a ⚠), alternating /api/v1/health and /.
               Any answer that is not 2xx, a 000 or a curl error is a failure. One line per second:
                 ✓ 12:00:01 5/5
                 ✗ 12:00:02 3/5 (000 ×1, 503 ×1: curl 28 ×1)
               The curl exit codes of the 000s follow the colon (7 connect failed, 28 timeout, 52 empty reply, 56 receive failure).
               then the result line: total, failed, the count per code, and the longest run of consecutive failed
               seconds (the window). Exit 1 on any failure.

Options:
  --host NAME            the host name (default app.orrery.test)
  --address IP           the address to connect to (default: spec.addresses[0].value of the Gateway in gitops/gateway/gateway.yaml; ORRERY_ENV=ovh:
                api_address in endpoints.json of the state dir, the load balancer's floating IP, port 443; it is never printed)
  --ca-cert-file FILE    the CA certificate (default ~/.local/state/orrery/<env>/orrery-ca.crt; make ca-export writes it)
The old environment names PROBE_HOST, PROBE_ADDR and PROBE_CACERT work until 2027-01-15, with a ⚠.
Examples:
  make probe-run DURATION_SECONDS=300
  scripts/probe.sh run --duration-seconds 30
EOS
  help_common
}
parse_args "$@"
set -- "${args[@]}"
[[ "${1:-}" == run ]] || usage_error "a subcommand is required: run --duration-seconds N"
shift
secs='' host='' cacert='' addr=''
if [[ $# -eq 1 && "$1" != -* ]]; then
  renamed_warn "run SECONDS" "run --duration-seconds SECONDS"
  secs=$1
  shift
fi
while [[ $# -gt 0 ]]; do
  [[ $# -ge 2 ]] || usage_error "$1 needs a value"
  case $1 in
    --duration-seconds) secs=$2 ;;
    --host) host=$2 ;;
    --ca-cert-file) cacert=$2 ;;
    --address) addr=$2 ;;
    *) usage_error "unknown option: $1" ;;
  esac
  shift 2
done
[[ -n "${secs}" ]] || usage_error "run needs --duration-seconds N (with make: DURATION_SECONDS=N)"
[[ "${secs}" =~ ^[1-9][0-9]*$ ]] || usage_error "--duration-seconds must be a positive integer"
# PROBE_HOST, PROBE_CACERT and PROBE_ADDR were these options' values until 2027-01-15.
env_rename PROBE_HOST host --host
env_rename PROBE_CACERT cacert --ca-cert-file
env_rename PROBE_ADDR addr --address
export -n host cacert addr
need_cmd curl

host="${host:-app.orrery.test}"
cacert="$(expand_home "${cacert:-$(orrery_state_dir)/orrery-ca.crt}")"
[[ -f "${cacert}" ]] || die "${cacert} is missing: run make ca-export"
if [[ -z "${addr}" && "${ORRERY_ENV}" == ovh ]]; then
  # The Gateway runs on the host network behind the load balancer: the address is the floating IP, which only the state dir knows.
  need_cmd yq
  ep="$(orrery_endpoints_file)"
  [[ -f "${ep}" ]] || die "${ep} is missing: run make up ORRERY_ENV=ovh, or give --address"
  addr="$(yq -o=yaml '.api_address' "${ep}")"
  [[ "${addr}" =~ ^[0-9A-Fa-f:.]+$ ]] || die "no usable api_address in ${ep}: give --address"
elif [[ -z "${addr}" ]]; then
  need_cmd yq
  addr="$(yq 'select(.kind == "Gateway") | .spec.addresses[0].value' "${REPO_ROOT}/gitops/gateway/gateway.yaml")"
  [[ -n "${addr}" && "${addr}" != null ]] || die "no spec.addresses[0].value in gitops/gateway/gateway.yaml: give --address"
fi
run_banner "probe"

paths=(/api/v1/health /)
dir="$(make_private_dir)"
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
    printf '%s %s %s/%s\n' "${G_OK}" "${stamp}" "${good}" "${n}"
    run=0
  else
    for c in $(printf '%s\n' "${!codes[@]}" | sort); do detail+="${detail:+, }${c} ×${codes[${c}]}"; done
    if ((${#rccodes[@]} > 0)); then
      rcs=''
      for c in $(printf '%s\n' "${!rccodes[@]}" | sort -n); do rcs+="${rcs:+, }curl ${c} ×${rccodes[${c}]}"; done
      detail+=": ${rcs}"
    fi
    printf '%s %s %s/%s (%s)\n' "${G_FAIL}" "${stamp}" "${good}" "${n}" "${detail}"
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
      code="$(run_read curl --silent --cacert "${cacert}" --resolve "${host}:443:${addr}" --max-time 1 -o /dev/null -w '%{http_code}' \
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
  printf '%s %s requests, %s failed; %s; longest failed run %s s; first failed %s, last failed %s%s\n' \
    "${G_FAIL}" "${total}" "${failed}" "${detail}" "${longest}" "${first_fail}" "${last_fail}" "${skip}"
  if grep -qsE ' 60$' "${dir}"/*.*; then
    printf 'the CA file does not match the cluster'"'"'s CA (curl 60): run make ca-export\n' >&2
  fi
  exit 1
fi
printf '%s %s requests, 0 failed; %s; longest failed run 0 s%s\n' "${G_OK}" "${total}" "${detail}" "${skip}"
