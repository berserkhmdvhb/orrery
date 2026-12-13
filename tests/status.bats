# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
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
