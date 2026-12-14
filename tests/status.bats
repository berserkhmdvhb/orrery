# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031 # BATS_* are bats's; single quotes hold script text
load lib/stub-path

setup() {
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  export ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh"
  STATUS="${BATS_TEST_DIRNAME}/../scripts/status.sh"
  unset CI GITHUB_ACTIONS
  : > "${BATS_TEST_TMPDIR}/calls"
}

@test "a clean host reports no leftovers and exits 0 with --check" {
  STUB_NETS=$' default   active   yes   yes\n' run "${STATUS}" --check
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"no orrery- domains"* ]]
  [[ "${output}" == *"no orrery- leftovers"* ]]
}

@test "a leftover data volume is reported, and --check fails" {
  STUB_POOLS=$' orrery-pool   active   yes\n' STUB_VOLS=$' orrery-w1-data   /var/lib/libvirt/images/orrery/orrery-w1-data\n' run "${STATUS}" --check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"leftover volume:"*"orrery-w1-data"* ]]
}

@test "a leftover network and pool are reported; without --check the exit is 0" {
  STUB_NETS=$' orrery-net   active   yes   yes\n' STUB_POOLS=$' orrery-pool   active   yes\n' STUB_VOLS='' run "${STATUS}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"leftover network:"*"orrery-net"* ]]
  [[ "${output}" == *"leftover pool:"*"orrery-pool"* ]]
}

@test "a running domain is listed" {
  STUB_LIST=$' 1   orrery-cp1   running\n' run "${STATUS}" --check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"orrery-cp1"* ]]
}

@test "unreachable libvirt is a failure, not a clean host" {
  STUB_VIRSH_FAIL=1 run "${STATUS}" --check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"libvirt could not be listed"* ]]
  [[ "${output}" != *"no orrery- leftovers"* ]]
}

@test "a failing net-list or pool-list is a failure" {
  STUB_VIRSH_FAIL_ON=net-list run "${STATUS}" --check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"libvirt could not be listed"* ]]
  STUB_VIRSH_FAIL_ON=pool-list run "${STATUS}" --check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"libvirt could not be listed"* ]]
}

@test "volumes are listed only when orrery-pool exists" {
  STUB_POOLS=$' orrery-pool   active   yes\n' STUB_VOLS='' run "${STATUS}" --check
  grep -q 'vol-list' "${BATS_TEST_TMPDIR}/calls"
  : > "${BATS_TEST_TMPDIR}/calls"
  run "${STATUS}" --check
  [ "${status}" -eq 0 ]
  [ "$(grep -c 'vol-list' "${BATS_TEST_TMPDIR}/calls")" -eq 0 ]
}

@test "a pool named orrery-pool-old is a leftover but does not trigger a volume listing" {
  STUB_POOLS=$' orrery-pool-old   active   yes\n' run "${STATUS}" --check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"leftover pool:"*"orrery-pool-old"* ]]
  [ "$(grep -c 'vol-list' "${BATS_TEST_TMPDIR}/calls")" -eq 0 ]
}

# A defined lab: three shut-off nodes, its network and pool, and its volumes (disk and -data per node, plus the base image).
lab_fixture() {
  export STUB_LIST=$' -   orrery-cp-1   shut off\n -   orrery-w-1   shut off\n -   orrery-w-2   shut off\n'
  export STUB_NETS=$' orrery-net   active   yes   yes\n'
  export STUB_POOLS=$' orrery-pool   active   yes\n'
  export STUB_VOLS=$' orrery-cp-1-disk   /p/orrery-cp-1-disk\n orrery-cp-1-data   /p/orrery-cp-1-data\n orrery-w-1-disk   /p/a\n orrery-w-1-data   /p/b\n orrery-w-2-disk   /p/c\n orrery-w-2-data   /p/d\n orrery-talos-abc-v1.13.0   /p/e\n'
}

@test "a stopped lab is reported as the lab, with no leftovers" {
  lab_fixture
  run "${STATUS}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ the lab is defined: 3 nodes (3 shut off)"* ]]
  [[ "${output}" == *"✓ its network, pool and 7 volumes are present"* ]]
  [[ "${output}" != *leftover* ]]
}

@test "a lab in mixed states lists each state" {
  lab_fixture
  export STUB_LIST=$' 1   orrery-cp-1   running\n 2   orrery-w-1   running\n -   orrery-w-2   shut off\n'
  run "${STATUS}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"the lab is defined: 3 nodes (2 running, 1 shut off)"* ]]
}

@test "an orrery- volume that belongs to no node is a leftover even when the lab is defined" {
  lab_fixture
  export STUB_VOLS="${STUB_VOLS} orrery-old-data   /p/old"$'\n'
  run "${STATUS}"
  [ "${status}" -eq 0 ]
  [ "$(grep -c leftover <<<"${output}")" -eq 1 ]
  [[ "${output}" == *"⚠ leftover volume: orrery-old-data"* ]]
  [[ "${output}" == *"7 volumes are present"* ]]
}

@test "a defined lab without its network is a warning, exit 0 without --check" {
  lab_fixture
  export STUB_NETS=$' default   active   yes   yes\n'
  run "${STATUS}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠ the lab's network orrery-net is missing"* ]]
  run "${STATUS}" --check
  [ "${status}" -eq 1 ]
}

@test "with no domain each leftover is one plain line, with no padded columns or warning prefix" {
  STUB_NETS=$' orrery-net   active   yes   yes\n' STUB_POOLS=$' orrery-pool   inactive   yes\n' STUB_VOLS=$' orrery-cp-1-data   /p/x\n' run "${STATUS}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠ leftover network: orrery-net (active)"* ]]
  [[ "${output}" == *"⚠ leftover pool: orrery-pool (inactive)"* ]]
  [[ "${output}" == *"⚠ leftover volume: orrery-cp-1-data"* ]]
  [[ "${output}" != *"status.sh: warning:"* ]]
  [[ "${output}" != *"  "* ]]
}

@test "a volume whose name only starts like a node's is a leftover (n10 is not n1)" {
  export STUB_LIST=$' -   orrery-n1   shut off\n'
  export STUB_NETS=$' orrery-net   active   yes   yes\n'
  export STUB_POOLS=$' orrery-pool   active   yes\n'
  export STUB_VOLS=$' orrery-n1-disk   /p/a\n orrery-n1-data   /p/b\n orrery-n10-disk   /p/c\n'
  run "${STATUS}"
  [ "${status}" -eq 0 ]
  [ "$(grep -c leftover <<<"${output}")" -eq 1 ]
  [[ "${output}" == *"⚠ leftover volume: orrery-n10-disk"* ]]
  [[ "${output}" == *"its network, pool and 2 volumes are present"* ]]
}
