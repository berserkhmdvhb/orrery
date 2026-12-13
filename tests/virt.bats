# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
load lib/stub-path

setup() {
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  export ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh"
  VIRT="${BATS_TEST_DIRNAME}/../scripts/virt.sh"
  : > "${BATS_TEST_TMPDIR}/calls"
}

@test "shutdown orrery-cp1 runs virsh -c qemu:///system shutdown orrery-cp1" {
  run "${VIRT}" shutdown orrery-cp1
  [ "${status}" -eq 0 ]
  [ "$(cat "${BATS_TEST_TMPDIR}/calls")" = "virsh -c qemu:///system shutdown orrery-cp1" ]
}

@test "destroy lab is refused with exit 2, and virsh is never called" {
  run "${VIRT}" destroy lab
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not an orrery- object"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "net-destroy default is refused with exit 2" {
  run "${VIRT}" net-destroy default
  [ "${status}" -eq 2 ]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "list --all is allowed" {
  run "${VIRT}" list --all
  [ "${status}" -eq 0 ]
  [ "$(cat "${BATS_TEST_TMPDIR}/calls")" = "virsh -c qemu:///system list --all" ]
}

@test "-c qemu:///session is refused with exit 2" {
  run "${VIRT}" -c qemu:///session list --all
  [ "${status}" -eq 2 ]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "LIBVIRT_DEFAULT_URI=qemu+ssh://x/system does not change the URI used" {
  LIBVIRT_DEFAULT_URI=qemu+ssh://x/system run "${VIRT}" list --all
  [ "${status}" -eq 0 ]
  [ "$(cat "${BATS_TEST_TMPDIR}/calls")" = "virsh -c qemu:///system list --all" ]
}

@test "without the libvirt group, the call goes through sg libvirt -c" {
  STUB_GROUPS="user adm" run "${VIRT}" list --all
  [ "${status}" -eq 0 ]
  grep -q '^sg libvirt -c ' "${BATS_TEST_TMPDIR}/calls"
  grep -q '^virsh -c qemu:///system list --all$' "${BATS_TEST_TMPDIR}/calls"
}

@test "with_libvirt_group quotes arguments with spaces and metacharacters through sg" {
  export STUB_GROUPS="user adm"
  # In a script of its own: the library sets traps and strict mode, which must not reach bats.
  run bash -c 'source "$1"; with_libvirt_group "$2" "a b" "\$HOME;x"' _ "${BATS_TEST_DIRNAME}/../scripts/lib/common.sh" "${ORRERY_VIRSH}"
  [ "${status}" -eq 0 ]
  [ "$(tail -n1 "${BATS_TEST_TMPDIR}/calls")" = 'virsh a b $HOME;x' ]
}

never_called() { [ ! -s "${BATS_TEST_TMPDIR}/calls" ]; }

@test "a leading global option cannot hide the subcommand" {
  run "${VIRT}" -l orrery-x destroy lab
  [ "${status}" -eq 2 ]
  never_called
}

@test "suspend lab is refused with exit 2" {
  run "${VIRT}" suspend lab
  [ "${status}" -eq 2 ]
  never_called
}

@test "dominfo lab is allowed (read-only allowlist)" {
  run "${VIRT}" dominfo lab
  [ "${status}" -eq 0 ]
}

@test "suspend orrery-w1 is allowed" {
  run "${VIRT}" suspend orrery-w1
  [ "${status}" -eq 0 ]
}

@test "no subcommand is refused (bare virsh opens a shell)" {
  run "${VIRT}"
  [ "${status}" -eq 2 ]
  run "${VIRT}" -c qemu:///system
  [ "${status}" -eq 2 ]
  never_called
}

@test "a subcommand with a semicolon is refused" {
  run "${VIRT}" 'list; destroy lab'
  [ "${status}" -eq 2 ]
  never_called
}

@test "an argument with a semicolon is refused" {
  run "${VIRT}" start 'orrery-x; destroy lab'
  [ "${status}" -eq 2 ]
  never_called
}

@test "an argument with a newline is refused" {
  run "${VIRT}" list $'--all\ndestroy lab'
  [ "${status}" -eq 2 ]
  never_called
}
