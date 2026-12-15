#!/usr/bin/env bash
# Measures the laptop's budget for the VMs: `watch` samples the host's memory, swap, pressure, scratch space and the VMs' resident
# memory while a lab runs; `report` turns the samples into the budget. Read-only: it only reads /proc and runs df.
# Usage: scripts/host.sh watch [--interval-seconds S] [--count N] [--output-file FILE]
# Environment: ORRERY_PROC_DIR, ORRERY_HOST_TMP_DIR
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS'
host.sh: what the laptop can give the VMs, measured. Read-only (it reads /proc and runs df; it touches no VM).

Usage: scripts/host.sh watch [--interval-seconds S] [--count N] [--output-file FILE]
       scripts/host.sh report --watch-file FILE [--margin-gib N] [--scratch-gib N]
       scripts/host.sh -h

  watch    one TSV line every S seconds (default 5) until SIGINT or SIGTERM (the file is complete) or N samples. The columns:
           epoch, mem_total_kib, mem_available_kib, swap_total_kib, swap_free_kib, pswpin, pswpout (cumulative pages),
           mem_some_us, mem_full_us, cpu_some_us (cumulative stall, the total= of /proc/pressure), load1, tmp_used_kib,
           vm_rss_kib_sum, vms (name=kib,name=kib), shmem_kib (meminfo Shmem), tmp_fstype. A VM is a qemu process (comm qemu*) whose command line holds guest=orrery- (libvirt's -name).
           Default file: ~/.local/state/orrery/<env>/host/watch-<YYYYmmdd-HHMMSS>.tsv (the path is printed first).
  report   duration, RAM, the lowest MemAvailable, the peak used, the VMs' peak resident memory, the host's own peak (used minus the
           VMs), the scratch reserve, swap in and out (totals, highest 60 s rate), the highest 10 s pressure, the budget line, and checks:
             no sustained swap-in      FAILS above 1 MiB/s averaged over any 60 s
             no full memory pressure   FAILS above 1 % over any 10 s
             memory some pressure      WARNS above 10 % over any 10 s
           Budget = RAM - host peak - scratch reserve - margin (default 10 % of RAM, rounded up to a whole GiB), shared by 3 nodes.
           A tmpfs scratch lives in RAM or swap, so it is inside "used": the host's own use per sample is used - VMs - min(tmp, Shmem),
           and the scratch reserve is the tmp peak (0 when the scratch is not a tmpfs). --scratch-gib N sets the reserve instead.
           A file shorter than a window is judged over its whole span. Fewer than 2 samples is an error.

The old forms work until 2027-01-15, with a ⚠: watch --interval and --out, and the positional FILE of report.
Environment: ORRERY_PROC_DIR (default /proc), ORRERY_HOST_TMP_DIR (the scratch filesystem, default /tmp).
Examples:
  scripts/host.sh watch --interval-seconds 5 &  echo $!
  scripts/host.sh report --watch-file ~/.local/state/orrery/local/host/watch-20261209-101500.tsv --margin-gib 8
EOS
  help_common
}

# renamed in task 10c: the old name works until RENAMES_END, with a ⚠
env_rename ORRERY_HOST_TMP ORRERY_HOST_TMP_DIR
PROC="${ORRERY_PROC_DIR:-/proc}"
SCRATCH="${ORRERY_HOST_TMP_DIR:-/tmp}"
HEADER=$'epoch\tmem_total_kib\tmem_available_kib\tswap_total_kib\tswap_free_kib\tpswpin\tpswpout\tmem_some_us\tmem_full_us\tcpu_some_us\tload1\ttmp_used_kib\tvm_rss_kib_sum\tvms\tshmem_kib\ttmp_fstype'

# psi FILE KIND: the total= of the some or full line, 0 when absent.
psi() { awk -v k="$2" '$1 == k { n = split($0, a, "total="); if (n > 1) t = a[2] + 0 } END { print t + 0 }' "$1" 2>/dev/null || echo 0; }

# sample: one TSV line.
sample() {
  local mt ma st sf shm fst pin pout load tmp sum=0 vms='' f pid name kib hits
  read -r mt ma st sf shm < <(awk '/^MemTotal:/{a=$2} /^MemAvailable:/{b=$2} /^SwapTotal:/{c=$2} /^SwapFree:/{d=$2} /^Shmem:/{e=$2} END{print a+0, b+0, c+0, d+0, e+0}' "${PROC}/meminfo")
  fst="$(df -k --output=fstype "${SCRATCH}" | awk 'NR==2{print $1}')"
  read -r pin pout < <(awk '$1=="pswpin"{a=$2} $1=="pswpout"{b=$2} END{print a+0, b+0}' "${PROC}/vmstat")
  read -r load _ <"${PROC}/loadavg"
  tmp="$(df -Pk "${SCRATCH}" | awk 'NR==2{print $3}')"
  hits="$(grep -l -a 'guest=orrery-' "${PROC}"/[0-9]*/cmdline 2>/dev/null || true)"
  for f in ${hits}; do
    pid="${f%/cmdline}"
    # Only a qemu process is a VM: a grep or a shell whose arguments name a guest is not.
    [[ "$(cat "${pid}/comm" 2>/dev/null || true)" == qemu* ]] || continue
    name="$(tr '\0' ' ' <"${f}" | grep -o 'guest=orrery-[^, ]*' | head -n 1 | sed 's/^guest=//' || true)"
    kib="$(awk '/^VmRSS:/{print $2}' "${pid}/status" 2>/dev/null || true)"
    [[ -n "${name}" && -n "${kib}" ]] || continue
    sum=$((sum + kib))
    vms+="${vms:+,}${name}=${kib}"
  done
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date +%s)" "${mt}" "${ma}" "${st}" "${sf}" "${pin}" "${pout}" \
    "$(psi "${PROC}/pressure/memory" some)" "$(psi "${PROC}/pressure/memory" full)" "$(psi "${PROC}/pressure/cpu" some)" \
    "${load}" "${tmp}" "${sum}" "${vms}" "${shm}" "${fst}"
}

cmd_watch() {
  local interval=5 count=0 out='' n=0 stop=0 spid=''
  while [[ $# -gt 0 ]]; do
    case $1 in
      --interval | --interval-seconds | --count | --out | --output-file)
        [[ $# -ge 2 ]] || usage_error "$1 needs a value"
        case $1 in --interval) renamed_warn --interval --interval-seconds ;; --out) renamed_warn --out --output-file ;; esac
        case $1 in --interval | --interval-seconds) interval=$2 ;; --count) count=$2 ;; *) out=$2 ;; esac
        shift
        ;;
      *) usage_error "unknown option: $1" ;;
    esac
    shift
  done
  [[ "${interval}" =~ ^[0-9]+$ ]] || usage_error "--interval-seconds takes whole seconds, got: ${interval}"
  [[ "${count}" =~ ^[0-9]+$ ]] || usage_error "--count takes a number, got: ${count}"
  out=$(expand_home "${out}")
  [[ -n "${out}" ]] || out="$(orrery_state_dir)/host/watch-$(date +%Y%m%d-%H%M%S).tsv"
  run_banner "host watch"
  mkdir -p "$(dirname "${out}")"
  printf '%s\n' "${HEADER}" >"${out}"
  banner "host watch" "every ${interval} s until SIGINT or SIGTERM$([[ "${count}" -eq 0 ]] || printf " or %s samples" "${count}")"
  printf '%s\n' "${out}"
  local saved_traps
  saved_traps=$(trap -p INT TERM) # the library's: put back below
  trap 'stop=1' INT TERM
  while :; do
    sample >>"${out}"
    n=$((n + 1))
    [[ "${count}" -eq 0 || "${n}" -lt "${count}" ]] || break
    [[ "${stop}" -eq 0 ]] || break
    sleep "${interval}" &
    spid=$!
    wait "${spid}" || true
    kill "${spid}" 2>/dev/null || true
    [[ "${stop}" -eq 0 ]] || break
  done
  eval "${saved_traps}"
  summary "${n} samples in ${out}"
}

cmd_report() {
  local file='' margin='' scratch='' line t d
  while [[ $# -gt 0 ]]; do
    case $1 in
      --margin-gib)
        [[ $# -ge 2 ]] || usage_error "$1 needs a value"
        margin=$2
        shift
        ;;
      --scratch-gib)
        [[ $# -ge 2 ]] || usage_error "$1 needs a value"
        scratch=$2
        shift
        ;;
      --watch-file)
        [[ $# -ge 2 && -z "${file}" ]] || usage_error "--watch-file needs one FILE"
        file=$2
        shift
        ;;
      -*) usage_error "unknown option: $1" ;;
      *)
        [[ -z "${file}" ]] || usage_error "one FILE only"
        renamed_warn "report FILE" "report --watch-file FILE"
        file=$1
        ;;
    esac
    shift
  done
  [[ -z "${scratch}" || "${scratch}" =~ ^[0-9]+$ ]] || usage_error "--scratch-gib takes whole GiB, got: ${scratch}"
  [[ -n "${file}" ]] || usage_error "report needs --watch-file FILE (with make: WATCH_FILE=FILE), the file of a watch"
  file=$(expand_home "${file}")
  [[ -f "${file}" ]] || die "${file} is not a file"
  [[ -z "${margin}" || "${margin}" =~ ^[0-9]+$ ]] || usage_error "--margin-gib takes whole GiB, got: ${margin}"
  [[ "$(awk 'NR > 1 && NF >= 16 { n++ } END { print n + 0 }' FS=$'\t' "${file}")" -ge 2 ]] || die "${file} has fewer than 2 samples: let the watch run longer"
  run_banner "host report"
  banner "host report" "${file}"
  while IFS= read -r line; do
    case ${line} in
      "@PASS "*) pass "${line#@PASS }" ;;
      "@FAIL "*) fail "${line#@FAIL }" ;;
      "@WARN "*) warn "${line#@WARN }" ;;
      *"{T:"*)
        t="${line#*\{T:}"
        t="${t%%\}*}"
        d="$(date -d "@${t}" '+%Y-%m-%d %H:%M:%S')"
        printf '%s\n' "${line/\{T:${t}\}/${d}}"
        ;;
      *) printf '%s\n' "${line}" ;;
    esac
  done < <(awk -F'\t' -v margin="${margin}" -v scratch="${scratch}" "${REPORT_AWK}" "${file}")
  summary
}

read -r -d '' REPORT_AWK <<'EOA' || true
function gib(k) { return k / 1048576 }
function mib(pages) { return pages * 4 / 1024 }
function dur(s,   h, m) { h = int(s / 3600); m = int((s - h * 3600) / 60); return (h ? h "h" : "") sprintf("%02dm%02ds", m, s - h * 3600 - m * 60) }
# the highest average over windows of at least W seconds of a cumulative column c (scale applied to the delta); the whole span when it is shorter
function peak(c, W, scale,   i, j, dt, r, best) {
  best = 0; i = 1
  for (j = 2; j <= n; j++) {
    while (i + 1 < j && t[j] - t[i + 1] >= W) i++
    dt = t[j] - t[i]
    if (dt >= W || (j == n && i == 1 && dt > 0)) { r = (v[c, j] - v[c, i]) * scale / dt; if (r > best) best = r }
  }
  return best
}
NR == 1 { next }
NF >= 16 {
  n++; t[n] = $1
  for (c = 2; c <= 13; c++) v[c, n] = $c + 0
  used = v[2, n] - v[3, n]
  if (n == 1 || v[3, n] < minav) { minav = v[3, n]; minat = t[n] }
  if (n == 1 || used > pused) pused = used
  if (n == 1 || v[13, n] > prss) prss = v[13, n]
  fst = $16; tm = (fst == "tmpfs")
  own = used - v[13, n] - (tm ? (v[12, n] < $15 ? v[12, n] : $15) : 0)
  if (n == 1 || own > phost) phost = own
  if (n == 1 || v[12, n] > ptmp) ptmp = v[12, n]
  k = split($14, vm, ",")
  for (q = 1; q <= k; q++) {
    split(vm[q], kv, "=")
    if (!(kv[1] in seen)) { seen[kv[1]] = 1; names[++nn] = kv[1] }
    if (kv[2] + 0 > vpeak[kv[1]]) vpeak[kv[1]] = kv[2] + 0
  }
}
END {
  ram = v[2, 1]
  printf "samples:            %d over %s (every %.0f s)\n", n, dur(t[n] - t[1]), (t[n] - t[1]) / (n - 1)
  printf "RAM:                %.1f GiB\n", gib(ram)
  printf "lowest MemAvailable: %.1f GiB at {T:%d}\n", gib(minav), minat
  printf "peak used:          %.1f GiB (total - available)\n", gib(pused)
  printf "peak VM RSS sum:    %.1f GiB\n", gib(prss)
  for (q = 1; q <= nn; q++) printf "  %-16s  %.1f GiB\n", names[q], gib(vpeak[names[q]])
  printf "host's own peak:    %.1f GiB (used minus the VMs and the scratch in RAM, per sample)\n", gib(phost)
  if (scratch != "") { res = scratch; printf "scratch reserve:    %.1f GiB (set by --scratch-gib; the tmp peak was %.1f GiB, %s)\n", res, gib(ptmp), fst }
  else if (tm) { res = gib(ptmp); printf "scratch reserve:    %.1f GiB (tmpfs: RAM or swap backed)\n", res }
  else { res = 0; printf "scratch not RAM-backed (%s): 0\n", fst }
  tin = mib(v[6, n] - v[6, 1]); tout = mib(v[7, n] - v[7, 1])
  rin = peak(6, 60, 4 / 1024); rout = peak(7, 60, 4 / 1024)
  printf "swap-in:            %.1f MiB, highest 60 s rate %.3f MiB/s\n", tin, rin
  printf "swap-out:           %.1f MiB, highest 60 s rate %.3f MiB/s\n", tout, rout
  ms = peak(8, 10, 1e-4); mf = peak(9, 10, 1e-4); cs = peak(10, 10, 1e-4)
  printf "memory pressure:    some %.2f %%, full %.2f %% (highest 10 s average)\n", ms, mf
  printf "cpu pressure:       some %.2f %% (highest 10 s average)\n", cs
  r = gib(ram)
  if (margin == "") { margin = int(r * 0.1); if (margin < r * 0.1) margin++ }
  b = r - gib(phost) - res - margin
  printf "VM budget = RAM - host peak - scratch reserve - margin = %.1f GiB, %.1f GiB per node for 3 nodes\n", b, b / 3
  printf "  (%.1f - %.1f - %.1f - %d)\n", r, gib(phost), res, margin
  if (rin > 1) printf "@FAIL no sustained swap-in: %.3f MiB/s averaged over 60 s, above 1 MiB/s\n", rin; else printf "@PASS no sustained swap-in (highest 60 s rate %.3f MiB/s)\n", rin
  if (mf > 1) printf "@FAIL no full memory pressure: %.2f %% over 10 s, above 1 %%\n", mf; else printf "@PASS no full memory pressure (highest 10 s %.2f %%)\n", mf
  if (ms > 10) printf "@WARN memory some pressure %.2f %% over 10 s, above 10 %%\n", ms
}
EOA

parse_args "$@"
[ ${#args[@]} -ge 1 ] || usage_error "a subcommand is needed: watch or report"
sub="${args[0]}"
case ${sub} in
  watch) cmd_watch "${args[@]:1}" ;;
  report) cmd_report "${args[@]:1}" ;;
  *) usage_error "unknown subcommand: ${sub}" ;;
esac
