#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2153 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# scripts/gitops.sh and OpenBao: up needs the kept unseal key, waits for an active OpenBao, has openbao.sh seed write what is missing and
# waits for the ExternalSecrets. The fixture is tests/lib/gitops-fixture.bash.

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

@test "up without the kept unseal key stops before anything is applied: the lab's own Secrets come from OpenBao" {
  rm "${HOME}/.config/orrery/local/openbao-unseal.key.age"
  STUB_UNSEAL_SECRET='' run "${GITOPS}" up
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"make openbao-keygen"* ]]
  run ! grep -qE ' (apply|patch|delete|annotate|create) |^helm ' "${BATS_TEST_TMPDIR}/calls"
}

@test "up without the kept key file goes on when the unseal Secret is in the cluster, and warns that the copy is missing" {
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"no snapshot of OpenBao can be opened"* ]]
  rm "${HOME}/.config/orrery/local/openbao-unseal.key.age"
  run "${GITOPS}" up
  [ "${status}" -eq 0 ] || {
    echo "${output}"
    false
  }
  [[ "${output}" == *"kept copy"*"is missing"*"no snapshot of OpenBao can be opened"* ]]
}

@test "up with a kept key puts the unseal Secret back before the root Application" {
  kept_key
  STUB_UNSEAL_SECRET='' run "${GITOPS}" up
  [ "${status}" -eq 0 ] || {
    echo "${output}"
    false
  }
  [ "$(calls | grep -n 'create -f -' | head -1 | cut -d: -f1)" -lt "$(calls | grep -n '^openbao.sh seed' | cut -d: -f1)" ]
}

@test "up seeds OpenBao right after the root Application, before it waits for the wave-1 CRDs, and makes none of the five Secrets" {
  backup_file() { mkdir -p "$(dirname "${ORRERY_BACKUP_S3_FILE}")" && printf 'S3_ENDPOINT=https://e.example.invalid\nS3_BUCKET=b\nS3_ACCESS_KEY_ID=i\nS3_SECRET_ACCESS_KEY=k\n' >"${ORRERY_BACKUP_S3_FILE}" && chmod 600 "${ORRERY_BACKUP_S3_FILE}"; }
  backup_file
  run "${GITOPS}" up
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  local seed
  seed=$(calls | grep -n '^openbao.sh seed' | cut -d: -f1)
  [ "$(calls | grep -n 'get applications' | head -1 | cut -d: -f1)" -gt "${seed}" ]
  [ "$(calls | grep -n 'get crd objectstores' | head -1 | cut -d: -f1)" -gt "${seed}" ]
  # the ExternalSecrets are told to read again at once, before up waits for any later add-on
  local nudge
  nudge=$(calls | grep -n 'annotate externalsecret.external-secrets.io grafana-admin' | head -1 | cut -d: -f1)
  [ "${nudge}" -gt "${seed}" ]
  [ "${nudge}" -lt "$(calls | grep -n 'get crd objectstores' | head -1 | cut -d: -f1)" ]
  run ! grep -qE 'name: (grafana-admin|app-db-credentials|app-secrets|app-db-backup-s3|velero-r2-credentials)$' <(grep -B3 'namespace:' "${BATS_TEST_TMPDIR}/stdin" | grep -A3 'kind: Secret')
  run ! grep -qE '"?kind"?: Secret' <(grep -v repo-orrery "${BATS_TEST_TMPDIR}/stdin" | grep -A4 'kind: Secret' | grep -E 'grafana|app-db|app-secrets|velero')
}

@test "up with no active OpenBao writes nothing and says so" {
  STUB_OPENBAO_SEALED=1 run "${GITOPS}" up
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no active OpenBao"*sealed* ]]
  run ! grep -q '^openbao.sh' "${BATS_TEST_TMPDIR}/calls"
}

@test "up stops when the values are not written" {
  STUB_SEED_FAILS=1 run "${GITOPS}" up
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"not written into OpenBao"* ]]
}

@test "up waits for openbao and for the ExternalSecrets, and makes them read again" {
  STUB_ES_NOT_READY=app/app-secrets run "${GITOPS}" up
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ExternalSecret app/app-secrets"* ]]
  calls | grep -q 'annotate externalsecret.external-secrets.io app-secrets force-sync='
  calls | grep -q 'annotate secretstore.external-secrets.io openbao orrery/force-sync='
}

@test "up waits for the alert bot's ExternalSecret only when its file exists: without it nothing stops" {
  export ORRERY_TELEGRAM_FILE="${BATS_TEST_TMPDIR}/telegram.env"
  STUB_ES_NOT_READY=monitoring/alertmanager-telegram run "${GITOPS}" up
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  : >"${ORRERY_TELEGRAM_FILE}"
  STUB_ES_NOT_READY=monitoring/alertmanager-telegram run "${GITOPS}" up
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ExternalSecret monitoring/alertmanager-telegram"* ]]
}

@test "up keeps telling the ExternalSecrets to read again while it waits for a later add-on's CRD" {
  mkdir -p "$(dirname "${ORRERY_BACKUP_S3_FILE}")"
  printf 'S3_ENDPOINT=https://e.example.invalid\nS3_BUCKET=b\nS3_ACCESS_KEY_ID=i\nS3_SECRET_ACCESS_KEY=k\n' >"${ORRERY_BACKUP_S3_FILE}"
  chmod 600 "${ORRERY_BACKUP_S3_FILE}"
  # 5 s, not the fixture's 1 s: up counts whole seconds, so on a slow runner 1 s can be over before the first round tells them again
  ORRERY_GITOPS_TIMEOUT_SECONDS=5 ORRERY_GITOPS_NUDGE_SECONDS=0 STUB_NO_OBJECTSTORE_CRD=1 STUB_ES_NOT_READY=app/app-secrets run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"did not appear within"* ]]
  local first last
  first=$(calls | grep -n 'get crd objectstores' | head -1 | cut -d: -f1)
  last=$(calls | grep -n 'annotate externalsecret.external-secrets.io app-secrets' | tail -1 | cut -d: -f1)
  [ "${last}" -gt "${first}" ]
}

@test "down deletes the ExternalSecrets and stores, with Argo CD's sync stopped, before the root Application" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  local stop del root
  stop=$(calls | grep -n 'patch application root ' | cut -d: -f1)
  del=$(calls | grep -n 'delete externalsecrets.external-secrets.io,secretstores' | cut -d: -f1)
  root=$(calls | grep -n 'delete application root' | cut -d: -f1)
  [ "${stop}" -lt "${del}" ] && [ "${del}" -lt "${root}" ]
  calls | grep -q 'patch application app-db '
}

@test "down still ends when the ExternalSecrets cannot be deleted" {
  STUB_ES_DELETE_FAILS=1 run "${GITOPS}" down
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"not every ExternalSecret"* ]]
  calls | grep -q 'delete validatingwebhookconfiguration externalsecret-validate secretstore-validate'
  calls | grep -q -- '-n app patch externalsecret.external-secrets.io app-secrets .*finalizers'
  calls | grep -q -- '-n app patch secretstore.external-secrets.io openbao .*finalizers'
  [ "$(calls | grep -c 'delete externalsecrets.external-secrets.io,secretstores')" -eq 2 ] # again, once nothing refuses it
  calls | grep -q 'delete application root'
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
