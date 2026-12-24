#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# scripts/gitops.sh and OpenBao: with a kept unseal key, up puts the Secret back, waits for openbao and publishes the CA; without one it says
# so and does not wait for it. The fixture is tests/lib/gitops-fixture.bash.

load lib/stub-path
load lib/gitops-fixture

kept_key() {
  mkdir -p "${HOME}/.config/orrery/local"
  {
    echo age-encryption.org/v1
    head -c 32 /dev/urandom | base64 -w0 | rev
  } >"${HOME}/.config/orrery/local/openbao-unseal.key.age"
  chmod 600 "${HOME}/.config/orrery/local/openbao-unseal.key.age"
  printf 'made-up identity\n' >"${HOME}/.config/orrery/backup-age.key"
  chmod 600 "${HOME}/.config/orrery/backup-age.key"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  printf '#!/bin/bash\nprintf "age %%s\\n" "$*" >>"${BATS_TEST_TMPDIR}/calls"\ntail -n +2 "${@: -1}" | rev | base64 -d\n' >"${BATS_TEST_TMPDIR}/bin/age"
  chmod +x "${BATS_TEST_TMPDIR}/bin/age"
  stub_path "${BATS_TEST_TMPDIR}/bin" "${BATS_TEST_DIRNAME}/stubs/git" "${BATS_TEST_DIRNAME}/stubs"
}

@test "up without an unseal key says so, and neither waits for openbao nor touches it" {
  STUB_APPS="$(printf '%s\n' 'root Synced Progressing' 'openbao Synced Progressing')
$(sed -n 's/^\([a-z-]*\)\.yaml$/\1 Synced Healthy/p' < <(cd "${ROOT}/gitops/apps/templates" && ls) | grep -vE '^(openbao|projects) ')"
  export STUB_APPS
  run "${GITOPS}" up
  [ "${status}" -eq 0 ] || {
    echo "${output}"
    false
  }
  [[ "${output}" == *"make openbao-keygen"* ]]
  run ! grep -q openbao "${BATS_TEST_TMPDIR}/calls"
}

@test "up with a kept key puts the Secret back before the root Application and publishes the CA" {
  kept_key
  export STUB_OPENBAO_CA=1
  STUB_APPS="root Synced Healthy
$(cd "${ROOT}/gitops/apps/templates" && printf '%s Synced Healthy\n' *.yaml | sed 's/\.yaml//' | grep -v '^projects ')"
  export STUB_APPS
  run "${GITOPS}" up
  [ "${status}" -eq 0 ] || {
    echo "${output}"
    false
  }
  calls | grep -q 'create -f -'
  grep -q 'name: openbao-ca' "${BATS_TEST_TMPDIR}/stdin"
  grep -q 'BEGIN CERTIFICATE' "${BATS_TEST_TMPDIR}/stdin"
}

@test "up with a kept key waits for openbao" {
  kept_key
  STUB_APPS="root Synced Healthy
openbao Synced Progressing
$(cd "${ROOT}/gitops/apps/templates" && printf '%s Synced Healthy\n' *.yaml | sed 's/\.yaml//' | grep -vE '^(openbao|projects) ')"
  export STUB_APPS
  run "${GITOPS}" up
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"openbao (Synced/Progressing)"* ]]
}

@test "down removes the namespace openbao when a key is kept" {
  kept_key
  run "${GITOPS}" down
  [ "${status}" -eq 0 ] || {
    echo "${output}"
    false
  }
  calls | grep -q 'delete namespace openbao '
}
