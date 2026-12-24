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

@test "down removes the namespace openbao, with a kept key or without one" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  calls | grep -q 'delete namespace openbao '
}
# --- the owner's R2 file of OpenBao's snapshots -------------------------------------------------------------------------
snapshot_env() {
  mkdir -p "${HOME}/.config/orrery"
  printf 'S3_ENDPOINT=https://SENTINEL-endpoint.example.invalid\nS3_BUCKET=SENTINEL-bucket\nS3_ACCESS_KEY_ID=SENTINEL-id\nS3_SECRET_ACCESS_KEY=SENTINEL-key\n' >"${HOME}/.config/orrery/openbao-snapshot-s3.env"
  chmod 600 "${HOME}/.config/orrery/openbao-snapshot-s3.env"
  printf 'made-up identity\n' >"${HOME}/.config/orrery/backup-age.key"
  chmod 600 "${HOME}/.config/orrery/backup-age.key"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  printf '#!/bin/bash\necho age1madeuprecipient\n' >"${BATS_TEST_TMPDIR}/bin/age-keygen"
  chmod +x "${BATS_TEST_TMPDIR}/bin/age-keygen"
  stub_path "${BATS_TEST_TMPDIR}/bin" "${BATS_TEST_DIRNAME}/stubs/git" "${BATS_TEST_DIRNAME}/stubs"
}

full_backup_env() {
  mkdir -p "$(dirname "${ORRERY_BACKUP_S3_FILE}")"
  printf 'S3_ENDPOINT=https://SENTINEL-endpoint.example.invalid\nS3_BUCKET=SENTINEL-db\nS3_ACCESS_KEY_ID=SENTINEL-db-id\nS3_SECRET_ACCESS_KEY=SENTINEL-db-key\n' >"${ORRERY_BACKUP_S3_FILE}"
  chmod 600 "${ORRERY_BACKUP_S3_FILE}"
}
applied_nothing() { ! grep -qE '(^| )(apply|create|delete|patch)( |$)' "${BATS_TEST_TMPDIR}/calls" 2>/dev/null; }

@test "up never fills OpenBao's file from the backup file: an empty or half-filled one stops it before anything is applied" {
  snapshot_env
  full_backup_env
  local file="${HOME}/.config/orrery/openbao-snapshot-s3.env"
  : >"${file}"
  run "${GITOPS}" up
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"openbao-snapshot-s3.env has no value for S3_ENDPOINT"* ]] || { echo "${output}"; false; }
  applied_nothing
  printf 'S3_ENDPOINT=https://SENTINEL-other.example.invalid\nS3_BUCKET=SENTINEL-bucket\nS3_ACCESS_KEY_ID=SENTINEL-id\n' >"${file}"
  run "${GITOPS}" up
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"has no value for S3_SECRET_ACCESS_KEY"* && "${output}" != *SENTINEL* ]] || { echo "${output}"; false; }
  applied_nothing
}

@test "up refuses OpenBao's bucket when it is the database backups' bucket, before anything is applied" {
  snapshot_env
  full_backup_env
  sed -i 's/SENTINEL-db$/SENTINEL-bucket/; s/SENTINEL-endpoint.example.invalid/SENTINEL-endpoint.example.invalid\//' "${ORRERY_BACKUP_S3_FILE}"
  run "${GITOPS}" up
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"the same bucket"* && "${output}" != *SENTINEL* ]] || { echo "${output}"; false; }
  applied_nothing
}

@test "up without the file warns and succeeds" {
  STUB_APPS="$(cd "${ROOT}/gitops/apps/templates" && printf '%s Synced Healthy\n' *.yaml | sed 's/\.yaml//' | grep -v '^projects ')
root Synced Healthy"
  export STUB_APPS
  run "${GITOPS}" up
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"openbao-snapshot-s3.env does not exist"* && "${output}" == *OpenBaoSnapshotMissing* ]]
  run ! grep -q 'name: openbao-snapshot-s3' "${BATS_TEST_TMPDIR}/stdin"
}

@test "up with the file makes the Secret openbao-snapshot-s3, with the public recipient and no value in argv or output" {
  snapshot_env
  STUB_APPS="$(cd "${ROOT}/gitops/apps/templates" && printf '%s Synced Healthy\n' *.yaml | sed 's/\.yaml//' | grep -v '^projects ')
root Synced Healthy"
  export STUB_APPS
  run "${GITOPS}" up
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" != *SENTINEL* ]]
  run ! grep -q SENTINEL "${BATS_TEST_TMPDIR}/calls"
  grep -q 'name: openbao-snapshot-s3' "${BATS_TEST_TMPDIR}/stdin"
  grep -q 'AGE_RECIPIENT: age1madeuprecipient' "${BATS_TEST_TMPDIR}/stdin"
  grep -q 'S3_SECRET_ACCESS_KEY: SENTINEL-key' "${BATS_TEST_TMPDIR}/stdin"
  grep -qE 'BUILD_ID: "?[0-9a-z-]{1,8}"?$' "${BATS_TEST_TMPDIR}/stdin"
  run ! grep -q 'AGE-SECRET-KEY\|made-up identity' "${BATS_TEST_TMPDIR}/stdin"
}
