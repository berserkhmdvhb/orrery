#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031,SC2089,SC2090 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0

# scripts/lib/redaction.sh (redaction::add, redaction::stream, redaction::run), scripts/redact.sh and where the scripts use them. Every secret here is a
# SENTINEL-... value in a fixture under this test's own HOME (never the real ~/.config); the stubs print them only where a real tool could.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  stub_path "${BATS_TEST_DIRNAME}/stubs"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES ORRERY_ENV ORRERY_NODES_FILE
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}/.config/orrery" "${HOME}/.local/state/orrery/ovh"
  cd "${ROOT}" || return 1
}

# lib SCRIPT: SCRIPT run in a bash that has sourced common.sh (so the redaction library).
lib() { bash -c 'source scripts/lib/common.sh; '"$1" _ "${@:2}"; }

@test "longest first: abcd and abcdefgh registered, xabcdefghx becomes x***x" {
  run lib 'redaction::add abcd abcdefgh; echo xabcdefghx | redaction::stream'
  [ "${output}" = 'x***x' ]
  run lib 'redaction::add abcdefgh abcd; echo xabcdefghx abcd | redaction::stream'
  [ "${output}" = 'x***x ***' ]
}

@test "empty values and values shorter than 4 characters are ignored" {
  run lib 'redaction::add "" 1 ab 123; echo "1 ab 123 0123 x" | redaction::stream'
  [ "${output}" = '1 ab 123 0123 x' ]
  run lib 'redaction::add 1234; echo "1 12345 1234" | redaction::stream'
  [ "${output}" = '1 12345 ***' ]
}

@test "a value with a newline is registered line by line, each of at least 4 characters" {
  run lib 'redaction::add $'"'"'first-line\nxy\nsecond-line\n'"'"'; echo "first-line xy second-line" | redaction::stream'
  [ "${output}" = '*** xy ***' ]
}

@test "the digit rule: 10.0.0.1 leaves 10.0.0.11 and 110.0.0.1 alone" {
  run lib 'redaction::add 10.0.0.1; printf "%s\n" 10.0.0.1/32 10.0.0.11 110.0.0.1 "a 10.0.0.1 b" 10.0.0.1x | redaction::stream'
  [ "${lines[0]}" = '***/32' ]
  [ "${lines[1]}" = '10.0.0.11' ]
  [ "${lines[2]}" = '110.0.0.1' ]
  [ "${lines[3]}" = 'a *** b' ]
  [ "${lines[4]}" = '***x' ]
}

@test "versions, dotted numbers, durations and ports pass" {
  run lib 'redaction::add 10.0.0.1 abcdefgh; printf "%s\n" v1.36.7 10.20.2 128s 50001 | redaction::stream'
  [ "${lines[0]}" = 'v1.36.7' ]
  [ "${lines[1]}" = '10.20.2' ]
  [ "${lines[2]}" = '128s' ]
  [ "${lines[3]}" = '50001' ]
}

@test "a UUID becomes <id> under ovh only" {
  u=0a1b2c3d-4e5f-6789-abcd-ef0123456789
  run lib 'echo "id '"${u}"' end" | redaction::stream'
  [ "${output}" = "id ${u} end" ]
  ORRERY_ENV=ovh run lib 'echo "id '"${u}"' end" | redaction::stream'
  [ "${output}" = 'id <id> end' ]
}

@test "regex metacharacters match literally" {
  run lib 'redaction::add "a.b*c\$x"; printf "%s\n" "a.b*c\$x" aXb*c\$x "a.bbbc\$x" | redaction::stream'
  [ "${lines[0]}" = '***' ]
  [ "${lines[1]}" = 'aXb*c$x' ]
  [ "${lines[2]}" = 'a.bbbc$x' ]
}

@test "the API address becomes <api>, from endpoints.json, under ovh" {
  printf '{"api_address":"198.51.100.9"}' > "${HOME}/.local/state/orrery/ovh/endpoints.json"
  ORRERY_ENV=ovh run lib '_redaction::api_load; echo "at 198.51.100.9:50001" | redaction::stream'
  [ "${output}" = 'at <api>:50001' ]
}

@test "redaction::run returns 0, 1 and 42 unchanged" {
  for n in 0 1 42; do
    run -"${n}" lib 'rc=0; redaction::run bash -c "exit '"${n}"'" || rc=$?; exit "${rc}"'
  done
}

@test "redaction::run masks stdout and stderr, keeps them apart and each in order" {
  run --separate-stderr lib 'redaction::add SENTINEL-A; redaction::run bash -c "echo out1 SENTINEL-A; echo err1 SENTINEL-A >&2; echo out2; echo err2 >&2"'
  [ "${status}" -eq 0 ]
  [ "${output}" = $'out1 ***\nout2' ]
  [ "${stderr}" = $'err1 ***\nerr2' ]
}

@test "--stderr-only leaves stdout byte-identical and still masks stderr" {
  printf 'x\0y\r\nSENTINEL-A no newline' > "${BATS_TEST_TMPDIR}/data"
  bash -c 'source scripts/lib/common.sh; redaction::add SENTINEL-A; redaction::run --stderr-only bash -c "cat \"\$1\"; echo SENTINEL-A >&2" _ "$1"' _ "${BATS_TEST_TMPDIR}/data" > "${BATS_TEST_TMPDIR}/got" 2> "${BATS_TEST_TMPDIR}/err"
  [ "$(cat "${BATS_TEST_TMPDIR}/err")" = '***' ]
  cmp "${BATS_TEST_TMPDIR}/data" "${BATS_TEST_TMPDIR}/got"
}

@test "a child of redaction::run does not see the registered values in its environment or its command line" {
  # a stub that runs env and greps for the sentinel: the unmasked output of the child is what it prints
  printf '#!/bin/bash\n{ env; ps -eo args; } | grep -c \"[S]ENTINEL-HIDDEN-VALUE\" || true\n' > "${BATS_TEST_TMPDIR}/envstub"
  chmod +x "${BATS_TEST_TMPDIR}/envstub"
  run lib 'v=VALUE; redaction::add "SENTINEL-HIDDEN-${v}"; redaction::run --stderr-only "$1"' "${BATS_TEST_TMPDIR}/envstub"
  [ "${output}" = 0 ]
}

@test "redaction::run returns only after both filters flushed: a masked line never prints after the next step" {
  for _ in 1 2 3 4 5 6 7 8; do
    run lib 'redaction::add SENTINEL-A
      redaction::run bash -c "sleep 0.05; echo err1 SENTINEL-A >&2; echo out1"
      redaction::run bash -c "echo err2 >&2; echo out2"
      echo END' 2>&1
    [ "${lines[-1]}" = END ]
  done
}

@test "sourcing the library a second time keeps the registered values" {
  run lib 'redaction::add SENTINEL-KEEP; source scripts/lib/redaction.sh; source scripts/lib/common.sh; echo "x SENTINEL-KEEP" | redaction::stream'
  [ "${output}" = 'x ***' ]
}

@test "the three credential-file paths come from common.sh, with their overrides" {
  run lib 'orrery_ovh_openstack_env_file; orrery_ovh_owner_file; orrery_backup_s3_file'
  [ "${lines[0]}" = "${HOME}/.config/orrery/ovh-openstack.env" ]
  [ "${lines[1]}" = "${HOME}/.config/orrery/ovh.env" ]
  [ "${lines[2]}" = "${HOME}/.config/orrery/backup-s3.env" ]
  ORRERY_OVH_OPENSTACK_ENV_FILE=/a ORRERY_OVH_ENV_FILE=/b ORRERY_BACKUP_S3_FILE=/c run lib 'orrery_ovh_openstack_env_file; orrery_ovh_owner_file; orrery_backup_s3_file'
  [ "${output}" = $'/a\n/b\n/c' ]
}

@test "no script redefines a library function" {
  lib_fns=$(grep -hoE '^[A-Za-z_][A-Za-z0-9_]*\(\)' scripts/lib/*.sh | LC_ALL=C sort -u)
  script_fns=$(grep -hoE '^[A-Za-z_][A-Za-z0-9_]*\(\)' scripts/*.sh scripts/check/*.sh | LC_ALL=C sort -u)
  dup=$(LC_ALL=C comm -12 <(printf '%s\n' "${lib_fns}") <(printf '%s\n' "${script_fns}") | grep -v '^usage()$' || true)
  [ -z "${dup}" ] || { echo "${dup}"; false; }
  grep -q '^redact_cert_output()' scripts/certs.sh
}

# --- the registrations and the call sites, with fixtures under this test's HOME -----------------------------------------------

# ovh_fixture: the credentials, the owner file and the R2 file, SENTINEL values (the owner address is TEST-NET-3: the file must validate).
ovh_fixture() {
  export ORRERY_ENV=ovh STUB_SENTINEL=1
  printf 'fixture-pass\n' > "${HOME}/.config/orrery/state-passphrase"
  cat > "${HOME}/.config/orrery/ovh-openstack.env" <<'EOS'
OS_AUTH_URL=https://SENTINEL-AUTH-HOST.invalid/v3
OS_IDENTITY_API_VERSION=3
OS_USER_DOMAIN_NAME=Default
OS_PROJECT_DOMAIN_NAME=Default
OS_PROJECT_ID=SENTINEL-PROJECT-ID
OS_USERNAME=SENTINEL-USER-NAME
OS_PASSWORD=SENTINEL-PASS-WORD
OS_REGION_NAME=GRA11
EOS
  printf 'OWNER_CIDRS=203.0.113.77/32,198.51.100.0/24\n' > "${HOME}/.config/orrery/ovh.env"
  cat > "${HOME}/.config/orrery/backup-s3.env" <<'EOS'
S3_ENDPOINT=https://SENTINEL-S3-HOST.invalid
S3_BUCKET=SENTINEL-S3-BUCKET
S3_ACCESS_KEY_ID=SENTINEL-S3-KEY-ID
S3_SECRET_ACCESS_KEY=SENTINEL-S3-SECRET
EOS
  chmod 600 "${HOME}"/.config/orrery/*.env "${HOME}/.config/orrery/state-passphrase"
  : > "${BATS_TEST_TMPDIR}/calls"
}
no_sentinel() { if grep -qE 'SENTINEL|203\.0\.113\.77' <<<"$1"; then echo "a registered value leaked"; return 1; fi; }

@test "tofu.sh ovh plan and apply: no registered value reaches stdout or stderr, the stub's data lines are masked" {
  stub_path "${BATS_TEST_DIRNAME}/stubs/nosleep" "${BATS_TEST_DIRNAME}/stubs" # a retried command fails here on purpose: no real pauses
  ovh_fixture
  run --separate-stderr scripts/tofu.sh ovh plan
  [ "${status}" -eq 0 ]
  no_sentinel "${output}"
  no_sentinel "${stderr}"
  [[ "${output}" == *'remote_ip_prefix = "***"'* ]]
  [[ "${stderr}" == *'auth url https://'* || "${stderr}" == *'***'* ]]
  run --separate-stderr scripts/tofu.sh ovh apply
  [ "${status}" -eq 0 ]
  no_sentinel "${output}"
  no_sentinel "${stderr}"
  # the failing exit status of tofu comes through
  STUB_FAIL_ARGS=' plan ' run --separate-stderr scripts/tofu.sh ovh plan
  [ "${status}" -eq 1 ]
  no_sentinel "${output}"
  no_sentinel "${stderr}"
}

@test "tofu.sh ovh output -raw and show -json: stdout is the stub's bytes, stderr is masked" {
  ovh_fixture
  STUB_KUBECONFIG_FILE="${BATS_TEST_TMPDIR}/kc" STUB_PLAN_JSON='{"a":"SENTINEL-CIDR 203.0.113.77","b":1}'
  export STUB_KUBECONFIG_FILE STUB_PLAN_JSON
  printf 'kube\nSENTINEL-PASS-WORD\nno newline' > "${BATS_TEST_TMPDIR}/kc"
  scripts/tofu.sh ovh output -raw kubeconfig > "${BATS_TEST_TMPDIR}/o1" 2> "${BATS_TEST_TMPDIR}/e1"
  cmp "${BATS_TEST_TMPDIR}/kc" "${BATS_TEST_TMPDIR}/o1"
  scripts/tofu.sh ovh show -json "${BATS_TEST_TMPDIR}/plan" > "${BATS_TEST_TMPDIR}/o2" 2> "${BATS_TEST_TMPDIR}/e2"
  printf '%s\n' "${STUB_PLAN_JSON}" | cmp - "${BATS_TEST_TMPDIR}/o2"
  run ! grep -qE 'SENTINEL|203\.0\.113\.77' "${BATS_TEST_TMPDIR}/e1" "${BATS_TEST_TMPDIR}/e2"
}

@test "tofu.sh ovh plan -json is data: stdout is the stub's (nothing), stderr masked" {
  ovh_fixture
  run --separate-stderr scripts/tofu.sh ovh plan -json
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
  no_sentinel "${stderr}"
}

@test "ovh-check.sh and ovh-preflight.sh print no registered value though openstack's errors name them" {
  ovh_fixture
  for s in ovh-check.sh ovh-preflight.sh; do
    run --separate-stderr scripts/"${s}"
    no_sentinel "${output}"
    no_sentinel "${stderr}"
  done
}

@test "_on_err: the failing command's text is masked" {
  ovh_fixture
  s="${BATS_TEST_TMPDIR}/s.sh"
  printf '#!/bin/bash\nsource "%s/scripts/lib/common.sh"\nbackup_read\nfalse SENTINEL-S3-KEY-ID\n' "${ROOT}" > "${s}"
  chmod +x "${s}"
  ORRERY_ENV=local run --separate-stderr -1 "${s}"
  [[ "${stderr}" == *"command failed (exit 1): false ***"* ]]
  no_sentinel "${stderr}"
}

@test "scripts/redact.sh masks everything the ovh scripts register, and the API address" {
  ovh_fixture
  printf '{"api_address":"192.0.2.55"}' > "${HOME}/.local/state/orrery/ovh/endpoints.json"
  cat > "${BATS_TEST_TMPDIR}/in" <<'EOS'
user SENTINEL-USER-NAME pass SENTINEL-PASS-WORD project SENTINEL-PROJECT-ID
url https://SENTINEL-AUTH-HOST.invalid/v3 from 203.0.113.77 net 198.51.100.0/24 api 192.0.2.55:6443
bucket SENTINEL-S3-BUCKET key SENTINEL-S3-KEY-ID secret SENTINEL-S3-SECRET host SENTINEL-S3-HOST.invalid
id 0a1b2c3d-4e5f-6789-abcd-ef0123456789 and 192.0.2.5 stays
EOS
  run --separate-stderr bash -c 'scripts/redact.sh < "$1"' _ "${BATS_TEST_TMPDIR}/in"
  [ "${status}" -eq 0 ]
  no_sentinel "${output}"
  [[ "${output}" == *'api <api>:6443'* ]]
  [[ "${output}" == *'id <id> and 192.0.2.5 stays'* ]]
  no_sentinel "${stderr}"
}

@test "scripts/redact.sh on local masks the R2 file and does not need the ovh files" {
  ovh_fixture
  export ORRERY_ENV=local
  run scripts/redact.sh <<<"key SENTINEL-S3-KEY-ID and 192.0.2.5"
  [ "${status}" -eq 0 ]
  [ "${output}" = 'key *** and 192.0.2.5' ]
}

@test "scripts/redact.sh -h exits 0 and a missing file is a warning, not a leak" {
  run scripts/redact.sh -h
  [ "${status}" -eq 0 ]
  export ORRERY_ENV=ovh
  run --separate-stderr scripts/redact.sh <<<"hello"
  [ "${status}" -eq 0 ]
  [ "${output}" = hello ]
  [[ "${stderr}" == *"not loaded"* ]]
}

# The linter (shellcheck -x) follows source directives with source-path=SCRIPTDIR, so a library that shares a script's name made it follow a source cycle
# without end (17.4 GiB, 2026-12-13).
@test "no file name in scripts/lib/ equals a file name in scripts/ or scripts/check/" {
  dup=$(comm -12 <(cd scripts/lib && printf '%s\n' * | LC_ALL=C sort) <( (cd scripts && printf '%s\n' *; cd check && printf '%s\n' *) | LC_ALL=C sort -u))
  [ -z "${dup}" ] || { echo "${dup}"; false; }
}

@test "redact.sh prints no ⚠ of its own: a script piped through it with the old layout shows the ⚠ once" {
  unset ORRERY_RENAMES_WARNED
  : > "${HOME}/.local/state/orrery/kubeconfig"
  printf '#!/bin/bash\nsource "%s/scripts/lib/common.sh"\nenv_rename OLD_X NEW_X\necho done\n' "${ROOT}" > "${BATS_TEST_TMPDIR}/s.sh"
  chmod +x "${BATS_TEST_TMPDIR}/s.sh"
  OLD_X=1 run --separate-stderr bash -c '"$1" 2>&1 | scripts/redact.sh 2>/dev/null' _ "${BATS_TEST_TMPDIR}/s.sh"
  [ "${status}" -eq 0 ]
  [ "$(grep -cF '⚠ OLD_X is now NEW_X' <<<"${output}")" -eq 1 ]
  [ "$(grep -cF '⚠ the local state is still in' <<<"${output}")" -eq 1 ]
  [[ "${output}" == *done* ]]
}

@test "redact.sh still prints its own errors and warnings that are not renames" {
  : > "${HOME}/.local/state/orrery/kubeconfig"
  run --separate-stderr bash -c 'echo x | scripts/redact.sh >/dev/null'
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"not loaded"* ]]
  [[ "${stderr}" != *"⚠"* ]]
}
