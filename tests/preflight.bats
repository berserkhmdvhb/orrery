# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
load lib/stub-path

setup() {
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  export ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh"
  export ORRERY_MEMINFO_FILE="${BATS_TEST_TMPDIR}/meminfo"
  PRE="${BATS_TEST_DIRNAME}/../scripts/preflight.sh"
  : > "${BATS_TEST_TMPDIR}/calls"
  meminfo 37
}

meminfo() { printf 'MemTotal: 65000000 kB\nMemAvailable: %d kB\n' $(($1 * 1048576)) > "${ORRERY_MEMINFO_FILE}"; }

@test "passes with 37 GiB available and no route in 10.231.0.0/16" {
  STUB_ROUTES='default via 192.168.1.1 dev wlan0\n192.168.1.0/24 dev wlan0' run "${PRE}"
  [ "${status}" -eq 0 ]
}

@test "fails with 20 GiB available, naming MemAvailable and 37 GiB (4 + 3 x 11)" {
  meminfo 20
  run "${PRE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *MemAvailable* ]]
  [[ "${output}" == *"37 GiB"* ]]
}

@test "one node to start needs only its memory plus 4 GiB: 15 GiB passes" {
  meminfo 15
  run "${PRE}" orrery-cp2
  [ "${status}" -eq 0 ]
}

@test "three nodes to start with 36 GiB refuses with the computed 37 GiB (4 + 3 x 11)" {
  meminfo 36
  run "${PRE}" orrery-cp1 orrery-cp2 orrery-cp3
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"need at least 37 GiB"* ]]
}

@test "three nodes to start with 37 GiB passes the memory check" {
  meminfo 37
  run "${PRE}" orrery-cp1 orrery-cp2 orrery-cp3
  [[ "${output}" == *"✓ MemAvailable is 37 GiB, at least 37 GiB"* ]]
  [[ "${output}" != *"need at least"* ]]
}

@test "one node with 14 GiB refuses with the computed 15 GiB" {
  meminfo 14
  run "${PRE}" orrery-cp1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"need at least 15 GiB"* ]]
}

@test "nothing running and no node named: the whole of nodes.json, 37 GiB" {
  meminfo 36
  run "${PRE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"need at least 37 GiB"* ]]
}

@test "a nodes file of four with cp1, w1 and w2 running needs only the new node: 4 + 10 = 14 GiB" {
  mkdir -p "${BATS_TEST_TMPDIR}/state"
  for n in orrery-cp1 orrery-w1 orrery-w2; do echo running > "${BATS_TEST_TMPDIR}/state/${n}"; done
  export ORRERY_NODES_FILE="${BATS_TEST_DIRNAME}/fixtures/nodes-grow.json"
  meminfo 13
  run "${PRE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"need at least 14 GiB"* ]]
  meminfo 14
  run "${PRE}"
  [[ "${output}" == *"✓ MemAvailable is 14 GiB, at least 14 GiB"* ]]
}

@test "everything in the file already running: the 4 GiB host floor only" {
  mkdir -p "${BATS_TEST_TMPDIR}/state"
  for n in orrery-cp1 orrery-cp2 orrery-cp3; do echo running > "${BATS_TEST_TMPDIR}/state/${n}"; done
  meminfo 4
  run "${PRE}"
  [[ "${output}" == *"✓ MemAvailable is 4 GiB, at least 4 GiB"* ]]
}

@test "ORRERY_MIN_FREE_GIB overrides the computed floor" {
  meminfo 12
  ORRERY_MIN_FREE_GIB=30 run "${PRE}" orrery-cp1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"need at least 30 GiB"* ]]
}

@test "ORRERY_MIN_FREE_GIB=16 lets 20 GiB pass" {
  meminfo 20
  ORRERY_MIN_FREE_GIB=16 run "${PRE}"
  [ "${status}" -eq 0 ]
}

@test "fails when 10.231.0.0/16 is routed via tun0, naming tun0" {
  STUB_ROUTES='10.231.0.0/16 dev tun0 scope link' run "${PRE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *tun0* ]]
}

@test "passes when 10.231.0.0/16 is routed via orrery-br0" {
  STUB_ROUTES='10.231.0.0/16 dev orrery-br0 proto kernel scope link src 10.231.0.1' run "${PRE}"
  [ "${status}" -eq 0 ]
}

@test "fails when virt.sh list fails, naming libvirt access" {
  STUB_VIRSH_FAIL=1 run "${PRE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"libvirt access"* ]]
}

@test "passes with broad routes less specific than /24 (0.0.0.0/1, 10.0.0.0/8 via tun0)" {
  STUB_ROUTES='0.0.0.0/1 via 10.8.0.1 dev tun0\n10.0.0.0/8 dev tun0' run "${PRE}"
  [ "${status}" -eq 0 ]
}

@test "fails with 10.231.0.128/25 via tun0, naming tun0" {
  STUB_ROUTES='10.231.0.128/25 dev tun0' run "${PRE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *tun0* ]]
}

@test "fails with a blackhole route for 10.231.0.0/16" {
  STUB_ROUTES='blackhole 10.231.0.0/16' run "${PRE}"
  [ "${status}" -eq 1 ]
}

@test "fails naming the route check when ip fails" {
  STUB_IP_FAIL=1 run "${PRE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"route check"* ]]
}

@test "ORRERY_MIN_FREE_GIB=16.5 fails, naming the variable" {
  ORRERY_MIN_FREE_GIB=16.5 run "${PRE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *ORRERY_MIN_FREE_GIB* ]]
}

@test "fails naming the route check when python3 fails" {
  mkdir "${BATS_TEST_TMPDIR}/pyfail"
  printf '#!/bin/bash\nexit 1\n' > "${BATS_TEST_TMPDIR}/pyfail/python3"
  chmod +x "${BATS_TEST_TMPDIR}/pyfail/python3"
  PATH="${BATS_TEST_TMPDIR}/pyfail:${PATH}" STUB_ROUTES='192.168.1.0/24 dev wlan0' run "${PRE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"route check"* ]]
}
