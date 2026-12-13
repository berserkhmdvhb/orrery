#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# Task 10c1: the helpers that keep an old name working until RENAMES_END (scripts/lib/common.sh and the Makefile), each with the one ⚠ line.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  LIB="${ROOT}/scripts/lib/common.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES ORRERY_ENV ORRERY_RENAMES_WARNED OLD_X NEW_X
  export HOME="${BATS_TEST_TMPDIR}/home" TMPDIR="${BATS_TEST_TMPDIR}/tmp" ORRERY_BANNER=off
  mkdir -p "${HOME}" "${TMPDIR}"
  T="${BATS_TEST_TMPDIR}/t.sh"
  C="${BATS_TEST_TMPDIR}/child.sh"
}

# mk FILE BODY: a scratch script that sources the library, then runs BODY.
mk() {
  printf '#!/bin/bash\nsource "%s"\n%s\n' "${LIB}" "$2" >"$1"
  chmod +x "$1"
}

# count TEXT PATTERN: how many lines of TEXT contain PATTERN.
count() { grep -cF -- "$2" <<<"$1" || true; }

@test "RENAMES_END is the same date in common.sh and the Makefile" {
  lib=$(sed -n 's/^readonly RENAMES_END=//p' "${LIB}")
  mk_end=$(sed -n 's/^RENAMES_END := //p' "${ROOT}/Makefile")
  [[ "${lib}" =~ ^20[0-9]{2}-[0-9]{2}-[0-9]{2}$ ]]
  [ "${lib}" = "${mk_end}" ]
}

@test "env_rename: the old variable works as the new one, with the ⚠ once, also across a child script" {
  mk "${C}" 'env_rename OLD_X NEW_X; echo "child sees ${NEW_X}"'
  mk "${T}" 'env_rename OLD_X NEW_X; echo "parent sees ${NEW_X}"; "$1"'
  OLD_X=value run --separate-stderr "${T}" "${C}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"parent sees value"* && "${output}" == *"child sees value"* ]]
  [ "$(count "${stderr}" '⚠ OLD_X is now NEW_X; OLD_X stops working on 2027-01-15')" -eq 1 ]
}

@test "env_rename: the new name alone prints nothing; the same value under both prints the ⚠ only" {
  mk "${T}" 'env_rename OLD_X NEW_X; echo "${NEW_X-unset}"'
  NEW_X=v run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  [ "${output}" = v ]
  [[ "${stderr}" != *⚠* ]]
  OLD_X=v NEW_X=v run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  [ "$(count "${stderr}" '⚠ OLD_X is now NEW_X')" -eq 1 ]
}

@test "env_rename: the old and the new name set to different values stops with one ✗ line naming both, exit 2" {
  mk "${T}" 'env_rename OLD_X NEW_X; echo ran'
  OLD_X=a NEW_X=b run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${output}" != *ran* ]]
  [ "$(count "${stderr}" '✗ OLD_X and NEW_X are both set, to different values; set only NEW_X')" -eq 1 ]
}

@test "renamed_warn: the one-line form for a renamed option prints once per run, also across a child script" {
  mk "${C}" 'renamed_warn --old-opt --new-opt'
  mk "${T}" 'renamed_warn --old-opt --new-opt; renamed_warn --old-opt --new-opt; "$1"'
  run --separate-stderr "${T}" "${C}"
  [ "${status}" -eq 0 ]
  [ "$(count "${stderr}" '⚠ --old-opt is now --new-opt; --old-opt stops working on 2027-01-15')" -eq 1 ]
}

# The Makefile's patterns, between its renames markers, with a tiny makefile that uses them.
mkfile() {
  {
    printf 'RENAMES_END := 2027-01-15\n'
    sed -n '/^# renames:begin/,/^# renames:end/p' "${ROOT}/Makefile" | grep -v '^RENAMES_END'
    cat <<'EOS'
$(eval $(call renamed_var,OLD_V,NEW_V))
$(eval $(call renamed_target,old-t,new-t))
new-t: ; @echo new-ran
show: ; @echo "NEW_V=$(NEW_V)"
sub: ; @$(MAKE) --no-print-directory show
EOS
  } >"${BATS_TEST_TMPDIR}/Makefile"
}

@test "Makefile: a renamed variable works as the new one, with the ⚠ once, also through a sub-make" {
  mkfile
  run --separate-stderr make --no-print-directory -C "${BATS_TEST_TMPDIR}" sub OLD_V=x
  [ "${status}" -eq 0 ]
  [ "${output}" = "NEW_V=x" ]
  [ "$(count "${stderr}" '⚠ OLD_V is now NEW_V; OLD_V stops working on 2027-01-15')" -eq 1 ]
}

@test "Makefile: a renamed variable under both names with different values stops, exit 2, naming both" {
  mkfile
  run --separate-stderr make --no-print-directory -C "${BATS_TEST_TMPDIR}" show OLD_V=x NEW_V=y
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ OLD_V and NEW_V are both set, to different values; set only NEW_V"* ]]
}

@test "Makefile: a renamed target prints the ⚠ and runs the new one" {
  mkfile
  run --separate-stderr make --no-print-directory -C "${BATS_TEST_TMPDIR}" old-t
  [ "${status}" -eq 0 ]
  [ "${output}" = new-ran ]
  [ "$(count "${stderr}" '⚠ make old-t is now make new-t; make old-t stops working on 2027-01-15')" -eq 1 ]
}

@test "the old ORRERY_OVH_OPENSTACK_ENV and ORRERY_OVH_ENV work as the _FILE names, each with the ⚠ once, also across a child script" {
  unset ORRERY_OVH_OPENSTACK_ENV_FILE ORRERY_OVH_ENV_FILE
  mk "${C}" 'orrery_ovh_openstack_env_file; orrery_ovh_owner_file'
  mk "${T}" 'orrery_ovh_openstack_env_file; orrery_ovh_owner_file; "$1"'
  ORRERY_OVH_OPENSTACK_ENV=/a ORRERY_OVH_ENV=/b run --separate-stderr "${T}" "${C}"
  [ "${status}" -eq 0 ]
  [ "${output}" = $'/a\n/b\n/a\n/b' ]
  [ "$(count "${stderr}" '⚠ ORRERY_OVH_OPENSTACK_ENV is now ORRERY_OVH_OPENSTACK_ENV_FILE; ORRERY_OVH_OPENSTACK_ENV stops working on 2027-01-15')" -eq 1 ]
  [ "$(count "${stderr}" '⚠ ORRERY_OVH_ENV is now ORRERY_OVH_ENV_FILE; ORRERY_OVH_ENV stops working on 2027-01-15')" -eq 1 ]
}

@test "env_rename: the old name is gone after the rename, so a child that gets another value under the new name sees no conflict" {
  mk "${C}" 'env_rename OLD_X NEW_X; echo "child sees ${NEW_X}"'
  mk "${T}" 'env_rename OLD_X NEW_X; export NEW_X=other; "$1"'
  OLD_X=value run --separate-stderr "${T}" "${C}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "child sees other" ]
}

@test "env_rename: a third argument is the name the ⚠ and the conflict message print (an option's variable)" {
  mk "${T}" 'env_rename OLD_X opt_x --opt-x; echo "${opt_x}"'
  OLD_X=v run --separate-stderr "${T}"
  [ "${status}" -eq 0 ]
  [ "$(count "${stderr}" '⚠ OLD_X is now --opt-x; OLD_X stops working on 2027-01-15')" -eq 1 ]
  mk "${T}" 'opt_x=a; env_rename OLD_X opt_x --opt-x; echo ran'
  OLD_X=b run --separate-stderr "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"✗ OLD_X and --opt-x are both set, to different values; set only --opt-x"* ]]
}
