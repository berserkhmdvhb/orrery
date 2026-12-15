#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2088 # BATS_* are bats's; single quotes hold script text

# scripts/host.sh (make host-watch, make host-report): measures the laptop's budget for the VMs. Fixtures in tests/fixtures/host:
# proc/ is a fake /proc (ORRERY_PROC_DIR) with two qemu processes named guest=orrery-cp1 and -cp2, a qemu of another guest and a bash;
# report/ holds hand-made watch files (13 samples, 10 s apart, 64 GiB of RAM).

bats_require_minimum_version 1.5.0

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  HOST="${ROOT}/scripts/host.sh"
  FX="${BATS_TEST_DIRNAME}/fixtures/host"
  unset CI GITHUB_ACTIONS DRY_RUN NO_COLOR
  export TZ=UTC HOME="${BATS_TEST_TMPDIR}/home" ORRERY_PROC_DIR="${FX}/proc" ORRERY_HOST_TMP_DIR="${BATS_TEST_TMPDIR}"
  mkdir -p "${HOME}"
}

report() { run --separate-stderr "${HOST}" report --watch-file "${FX}/report/$1.tsv" "${@:2}"; }

@test "watch --count 2 --interval-seconds 0 writes the header and two lines of 16 columns, and prints the path" {
  out="${BATS_TEST_TMPDIR}/w.tsv"
  run --separate-stderr "${HOST}" watch --count 2 --interval-seconds 0 --output-file "${out}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "${out}" ]
  [ "$(wc -l <"${out}")" -eq 3 ]
  [ "$(head -n 1 "${out}" | cut -f 1)" = epoch ]
  [ "$(awk -F'\t' '{print NF}' "${out}" | sort -u)" = 16 ]
  # meminfo, vmstat, loadavg and the pressure totals of the fixture
  [ "$(sed -n 2p "${out}" | cut -f 15)" = 2097152 ]
  [ "$(sed -n 2p "${out}" | cut -f 16)" = "$(df -k --output=fstype "${BATS_TEST_TMPDIR}" | awk 'NR==2{print $1}')" ]
  [ "$(sed -n 2p "${out}" | cut -f 2-11)" = "$(printf '67108864\t33554432\t8388608\t4194304\t1000\t2000\t500\t70\t9000\t0.52')" ]
}

@test "the VMs are qemu processes (comm qemu*) with guest=orrery- in their command line: cp1 and cp2 only, not a grep that names a guest, RSS from VmRSS" {
  out="${BATS_TEST_TMPDIR}/w.tsv"
  run --separate-stderr "${HOST}" watch --count 1 --output-file "${out}"
  [ "${status}" -eq 0 ]
  [ "$(sed -n 2p "${out}" | cut -f 13)" = 12582912 ]
  [ "$(sed -n 2p "${out}" | cut -f 14)" = "orrery-cp1=8388608,orrery-cp2=4194304" ]
}

@test "the tmp column is the used KiB of the scratch filesystem" {
  # df is a stub with a fixed row: a live tmpfs moves between two reads when another process writes to it
  mkdir -p "${BATS_TEST_TMPDIR}/dfstub"
  cat >"${BATS_TEST_TMPDIR}/dfstub/df" <<'EOS'
#!/bin/bash
case "$*" in
*--output=fstype*) printf 'Type\ntmpfs\n' ;;
*) printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\nstub 4000000 123456 3876544 4%% /x\n' ;;
esac
EOS
  chmod +x "${BATS_TEST_TMPDIR}/dfstub/df"
  stub_path "${BATS_TEST_TMPDIR}/dfstub"
  out="${BATS_TEST_TMPDIR}/w.tsv"
  "${HOST}" watch --count 1 --output-file "${out}" >/dev/null 2>&1
  [ "$(sed -n 2p "${out}" | cut -f 12)" = 123456 ]
  [ "$(sed -n 2p "${out}" | cut -f 16)" = tmpfs ]
}

@test "SIGTERM ends a watch cleanly with a complete file" {
  out="${BATS_TEST_TMPDIR}/w.tsv"
  "${HOST}" watch --interval-seconds 30 --output-file "${out}" >/dev/null 2>&1 &
  pid=$!
  for _ in $(seq 50); do [ "$(wc -l <"${out}" 2>/dev/null || echo 0)" -ge 2 ] && break; sleep 0.1; done
  kill -TERM "${pid}"
  wait "${pid}"
  [ "$(wc -l <"${out}")" -eq 2 ]
  [ "$(tail -n 1 "${out}" | awk -F'\t' '{print NF}')" -eq 16 ]
}

@test "watch refuses an interval that is not a number" {
  run --separate-stderr "${HOST}" watch --interval-seconds x
  [ "${status}" -eq 2 ]
}

@test "report: the exact numbers of the fixture" {
  report pass-ok
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"samples:            13 over 02m00s"* ]]
  [[ "${output}" == *"RAM:                64.0 GiB"* ]]
  [[ "${output}" == *"lowest MemAvailable: 24.0 GiB at 1970-01-01 00:17:20"* ]]
  [[ "${output}" == *"peak used:          40.0 GiB"* ]]
  [[ "${output}" == *"peak VM RSS sum:    24.0 GiB"* ]]
  [[ "${output}" == *"orrery-cp1        14.0 GiB"* ]]
  [[ "${output}" == *"orrery-cp2        10.0 GiB"* ]]
  [[ "${output}" == *"host's own peak:    15.0 GiB"* ]]
  [[ "${output}" == *"scratch reserve:    3.0 GiB (tmpfs: RAM or swap backed)"* ]]
  [[ "${output}" == *"swap-in:            3.9 MiB, highest 60 s rate 0.065 MiB/s"* ]]
  [[ "${output}" == *"swap-out:           7.8 MiB, highest 60 s rate 0.130 MiB/s"* ]]
  [[ "${output}" == *"some 5.00 %, full 0.50 %"* ]]
  [[ "${output}" == *"cpu pressure:       some 20.00 %"* ]]
  [[ "${stderr}" == *"✓ no sustained swap-in"* ]]
  [[ "${stderr}" == *"✓ no full memory pressure"* ]]
  [[ "${stderr}" == *"✓ 2 checks passed"* ]]
}

@test "report: the tmpfs scratch is counted once: the host peak leaves it out (min of tmp and Shmem), the reserve is its peak" {
  # used 40 - VMs 24 - tmp 1 = 15 at the peak (the tmp peak of 3 is in another sample); reserve 3; margin ceil(6.4) = 7
  report pass-ok
  [[ "${output}" == *"VM budget = RAM - host peak - scratch reserve - margin = 39.0 GiB, 13.0 GiB per node for 3 nodes"* ]]
  [[ "${output}" == *"(64.0 - 15.0 - 3.0 - 7)"* ]]
  report pass-ok --margin-gib 4
  [[ "${output}" == *"= 42.0 GiB, 14.0 GiB per node for 3 nodes"* ]]
}

@test "report: a scratch that is not a tmpfs reserves nothing and takes nothing out of the host peak" {
  report not-tmpfs
  [[ "${output}" == *"scratch not RAM-backed (ext4): 0"* ]]
  [[ "${output}" == *"host's own peak:    16.0 GiB"* ]]
  [[ "${output}" == *"= 41.0 GiB, 13.7 GiB per node for 3 nodes"* ]]
}

@test "report: --scratch-gib replaces the reserve and says so" {
  report pass-ok --scratch-gib 5
  [[ "${output}" == *"scratch reserve:    5.0 GiB (set by --scratch-gib; the tmp peak was 3.0 GiB, tmpfs)"* ]]
  [[ "${output}" == *"= 37.0 GiB, 12.3 GiB per node for 3 nodes"* ]]
}

@test "report: a sustained swap-in (over 1 MiB/s for 60 s) fails with exit 1" {
  report swap-sustained
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"swap-in:            144.5 MiB, highest 60 s rate 1.237 MiB/s"* ]]
  [[ "${stderr}" == *"✗ no sustained swap-in: 1.237 MiB/s"* ]]
}

@test "report: a spike of swap-in under 60 s does not fail (1000 pages in one 10 s step)" {
  report pass-ok
  [ "${status}" -eq 0 ]
  [[ "${stderr}" != *"✗"* ]]
}

@test "report: full memory pressure above 1 % fails and some above 10 % warns" {
  report psi-high
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ no full memory pressure: 2.00 % over 10 s"* ]]
  [[ "${stderr}" == *"warning:"*"memory some pressure 15.00 %"* ]]
}

@test "report: a quiet file has no warning" {
  report pass-ok
  [[ "${stderr}" != *"warning"* ]]
}

@test "report: fewer than 2 samples is an error" {
  report one-sample
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"fewer than 2 samples"* ]]
}

@test "report: no file, a missing file and an unknown subcommand are refused" {
  run --separate-stderr "${HOST}" report
  [ "${status}" -eq 2 ]
  run --separate-stderr "${HOST}" report --watch-file "${BATS_TEST_TMPDIR}/none.tsv"
  [ "${status}" -eq 1 ]
  run --separate-stderr "${HOST}" nope
  [ "${status}" -eq 2 ]
}

@test "-h prints the usage and exits 0" {
  run --separate-stderr "${HOST}" -h
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"host.sh watch"* ]]
}

@test "the old ORRERY_HOST_TMP still works as ORRERY_HOST_TMP_DIR, with the ⚠ once" {
  unset ORRERY_HOST_TMP_DIR
  ORRERY_HOST_TMP="${BATS_TEST_TMPDIR}" run --separate-stderr "${HOST}" watch --count 1 --interval-seconds 0 --output-file "${BATS_TEST_TMPDIR}/w.tsv"
  [ "${status}" -eq 0 ]
  [ "$(grep -cF '⚠ ORRERY_HOST_TMP is now ORRERY_HOST_TMP_DIR; ORRERY_HOST_TMP stops working on 2027-01-15' <<<"${stderr}")" -eq 1 ]
}

@test "the old watch --interval and --out, report FILE, and make host-watch and host-report with INTERVAL, OUT, FILE, MARGIN and SCRATCH still work, each with the ⚠ once" {
  unset ORRERY_RENAMES_WARNED
  run --separate-stderr "${HOST}" watch --count 1 --interval 0 --out "${BATS_TEST_TMPDIR}/old.tsv"
  [ "${status}" -eq 0 ]
  [ -f "${BATS_TEST_TMPDIR}/old.tsv" ]
  [ "$(grep -cF '⚠ --interval is now --interval-seconds; --interval stops working on 2027-01-15' <<<"${stderr}")" -eq 1 ]
  [ "$(grep -cF '⚠ --out is now --output-file; --out stops working on 2027-01-15' <<<"${stderr}")" -eq 1 ]
  unset ORRERY_RENAMES_WARNED
  run --separate-stderr "${HOST}" report "${FX}/report/pass-ok.tsv"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"samples:            13 over 02m00s"* ]]
  [ "$(grep -cF '⚠ report FILE is now report --watch-file FILE; report FILE stops working on 2027-01-15' <<<"${stderr}")" -eq 1 ]
  run --separate-stderr make -C "${ROOT}" -n host-watch INTERVAL=5 OUT=f.tsv
  [[ "${output}" == *'--interval-seconds "5" --output-file "f.tsv"'* ]]
  [ "$(grep -cF '⚠ INTERVAL is now INTERVAL_SECONDS' <<<"${stderr}")" -eq 1 ]
  [ "$(grep -cF '⚠ OUT is now OUTPUT_FILE' <<<"${stderr}")" -eq 1 ]
  run --separate-stderr make -C "${ROOT}" -n host-report FILE=w.tsv MARGIN=8 SCRATCH=2
  [[ "${output}" == *'--watch-file "w.tsv" --margin-gib "8" --scratch-gib "2"'* ]]
  for v in FILE:WATCH_FILE MARGIN:MARGIN_GIB SCRATCH:SCRATCH_GIB; do
    [ "$(grep -cF "⚠ ${v%%:*} is now ${v#*:}; " <<<"${stderr}")" -eq 1 ]
  done
}

@test 'a file argument given as a literal ~/path is read from \$HOME (watch writes there, report reads it)' {
  run --separate-stderr "${HOST}" watch --count 2 --interval-seconds 0 --output-file '~/w.tsv'
  [ "${status}" -eq 0 ]
  [ -s "${HOME}/w.tsv" ]
  run --separate-stderr "${HOST}" report --watch-file '~/missing.tsv'
  [[ "${stderr}" == *"${HOME}/missing.tsv is not a file"* ]]
}

@test "report without --watch-file names the make variable too" {
  run -2 --separate-stderr "${HOST}" report
  [[ "${stderr}" == *"report needs --watch-file FILE (with make: WATCH_FILE=FILE)"* ]]
}
