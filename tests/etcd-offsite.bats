#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# scripts/etcd-offsite.sh (make etcd-offsite-backup): a fresh age-encrypted etcd snapshot to the second company's storage, the newest 7 kept.
# Fake backup-s3.env and age key files in a temp HOME; talosctl, age, age-keygen, kubectl and s5cmd are the stubs of tests/stubs/etcd.
# The values below are unique sentinels that must never be printed or in argv.

S_ENDPOINT="https://SENTINELacct4f1b.r2.example.invalid"
S_BUCKET="sentinel-bucket-7c1e"
S_KEYID="SENTINELKEYID5d2b"
S_SECRET="SENTINELSECRET8a40"
BUILD=9f3c2a1b

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  OFF="${ROOT}/scripts/etcd-offsite.sh"
  stub_path "${BATS_TEST_DIRNAME}/stubs/etcd"
  unset CI GITHUB_ACTIONS DRY_RUN NO_COLOR ORRERY_BACKUP_S3_FILE
  export ORRERY_YES=1 ORRERY_NODE_POLL_SECONDS=0 ORRERY_NODE_TIMEOUT_SECONDS=2 ORRERY_VIRSH="${BATS_TEST_DIRNAME}/stubs/virsh"
  export ORRERY_NODES_FILE="${BATS_TEST_DIRNAME}/fixtures/nodes-etcd.json" STUB_NODE_COUNT=5
  export HOME="${BATS_TEST_TMPDIR}/home"
  export XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run"
  export STUB_S3_DIR="${BATS_TEST_TMPDIR}/s3"
  mkdir -p "${HOME}/.local/state/orrery/local" "${HOME}/.config/orrery" "${XDG_RUNTIME_DIR}" "${STUB_S3_DIR}/orrery/${BUILD}/etcd"
  chmod 700 "${XDG_RUNTIME_DIR}"
  printf '# created: stub\nAGE-SECRET-KEY-STUBSECRET\n' > "${HOME}/.config/orrery/backup-age.key"
  chmod 600 "${HOME}/.config/orrery/backup-age.key"
  cat > "${HOME}/.config/orrery/backup-s3.env" <<EOS
# fake
S3_ENDPOINT=${S_ENDPOINT}
S3_BUCKET="${S_BUCKET}"
S3_ACCESS_KEY_ID=${S_KEYID}
S3_SECRET_ACCESS_KEY='${S_SECRET}'
EOS
  chmod 600 "${HOME}/.config/orrery/backup-s3.env"
  : > "${BATS_TEST_TMPDIR}/calls"
}

calls() { cat "${BATS_TEST_TMPDIR}/calls"; }
# put N: N old copies in the fake bucket, 20260101T000000Z.db.age and on
put() {
  local i
  for i in $(seq 1 "$1"); do printf 'age-encryption.org/v1\nold %s\n' "${i}" > "${STUB_S3_DIR}/orrery/${BUILD}/etcd/$(printf '202601%02dT000000Z' "${i}").db.age"; done
}
remote() { ls "${STUB_S3_DIR}/orrery/${BUILD}/etcd"; }
# nothing of the file's values, the key or the snapshot in the output or in any argv
clean() {
  local v
  for v in "${S_ENDPOINT}" "${S_ENDPOINT#https://}" "${S_BUCKET}" "${S_KEYID}" "${S_SECRET}" SNAPSHOT-SECRET-BYTES AGE-SECRET-KEY age1stubrecipient; do
    [[ "${output}" != *"${v}"* ]]
    [[ "$(calls | grep -E '^(s5cmd|kubectl) ')" != *"${v}"* ]]
  done
}

@test "uploads etcd/<UTC time>.db.age under the build's path and prints the object name and size, with <bucket> for the bucket" {
  run "${OFF}"
  echo "${output}"
  [ "${status}" -eq 0 ]
  [ "$(remote | wc -l)" -eq 1 ]
  [[ "$(remote)" =~ ^[0-9]{8}T[0-9]{6}Z\.db\.age$ ]]
  [ "$(head -n 1 "${STUB_S3_DIR}/orrery/${BUILD}/etcd/$(remote)")" = "age-encryption.org/v1" ]
  [[ "${output}" == *"<bucket>/orrery/${BUILD}/etcd/$(remote)"* ]]
  [[ "${output}" =~ [0-9]+\ bytes ]]
  clean
}

@test "keeps the newest 7: with 9 copies there and a new one, the 3 oldest are deleted by name, and the output names them" {
  put 9
  run "${OFF}"
  echo "${output}"
  [ "${status}" -eq 0 ]
  [ "$(remote | wc -l)" -eq 7 ]
  [ ! -e "${STUB_S3_DIR}/orrery/${BUILD}/etcd/20260101T000000Z.db.age" ]
  [ ! -e "${STUB_S3_DIR}/orrery/${BUILD}/etcd/20260103T000000Z.db.age" ]
  [ -e "${STUB_S3_DIR}/orrery/${BUILD}/etcd/20260104T000000Z.db.age" ]
  [[ "${output}" == *"20260101T000000Z.db.age"* ]]
  [ "$(grep -c '^rm ' "${BATS_TEST_TMPDIR}/s3cmds")" -eq 3 ]
  clean
}

@test "deletes nothing when there are 7 or fewer copies" {
  put 6
  run "${OFF}"
  [ "${status}" -eq 0 ]
  [ "$(remote | wc -l)" -eq 7 ]
  [ -z "$(grep '^rm ' "${BATS_TEST_TMPDIR}/s3cmds" || true)" ]
}

@test "never deletes an object whose name is not a timestamped .db.age" {
  put 8
  : > "${STUB_S3_DIR}/orrery/${BUILD}/etcd/notes.txt"
  run "${OFF}"
  [ "${status}" -eq 0 ]
  [ -e "${STUB_S3_DIR}/orrery/${BUILD}/etcd/notes.txt" ]
  files=("${STUB_S3_DIR}/orrery/${BUILD}/etcd/"*.db.age)
  [ "${#files[@]}" -eq 7 ]
}

@test "the listing may name objects by full URL: retention works the same" {
  put 9
  STUB_S3_LS_FULL=1 run "${OFF}"
  [ "${status}" -eq 0 ]
  [ "$(remote | wc -l)" -eq 7 ]
}

@test "refuses to upload a file without the age header, and uploads nothing" {
  put 2
  STUB_AGE_PLAIN=1 run "${OFF}"
  echo "${output}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"age-encryption.org/v1"* ]]
  [ -z "$(calls | grep '^s5cmd ' || true)" ]
  [ "$(remote | wc -l)" -eq 2 ]
  clean
}

@test "credentials reach the client through its environment, the bucket and keys go on stdin: no value in any argv" {
  run "${OFF}"
  [ "${status}" -eq 0 ]
  grep -q "^s5cmd run" "${BATS_TEST_TMPDIR}/calls"
  [ "$(grep -c '^s5cmd ' "${BATS_TEST_TMPDIR}/calls")" -ge 2 ]
  grep -qF "AWS_ACCESS_KEY_ID=${S_KEYID} AWS_SECRET_ACCESS_KEY=${S_SECRET} S3_ENDPOINT_URL=${S_ENDPOINT}" "${BATS_TEST_TMPDIR}/s3env"
  grep -qF "s3://${S_BUCKET}/orrery/${BUILD}/etcd/" "${BATS_TEST_TMPDIR}/s3cmds"
  clean
}

@test "a failing client prints a masked error: not the bucket, the endpoint, the key id or the secret" {
  STUB_S3_FAILS=1 run "${OFF}"
  echo "${output}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *InvalidAccessKeyId* ]]
  clean
}

@test "the build id is the first 8 characters of the kube-system UID; an empty UID fails with nothing uploaded" {
  STUB_KS_UID=abcdef12-3456 run "${OFF}"
  [ "${status}" -eq 0 ]
  [ -d "${STUB_S3_DIR}/orrery/abcdef12/etcd" ]
  STUB_KS_UID='' run "${OFF}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"kube-system"*"UID"* ]]
}

@test "no output holds the snapshot's bytes, the age key or its recipient, and no plaintext is left" {
  run "${OFF}"
  [ "${status}" -eq 0 ]
  clean
  [ -z "$(ls -A "${XDG_RUNTIME_DIR}")" ]
}

@test "refuses a backup-s3.env with mode 644, a missing one, and a value missing from it, without printing any value" {
  chmod 644 "${HOME}/.config/orrery/backup-s3.env"
  run "${OFF}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *600* ]]
  chmod 600 "${HOME}/.config/orrery/backup-s3.env"
  sed -i '/S3_BUCKET/d' "${HOME}/.config/orrery/backup-s3.env"
  run "${OFF}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *S3_BUCKET* ]]
  clean
  rm "${HOME}/.config/orrery/backup-s3.env"
  run "${OFF}"
  [ "${status}" -ne 0 ]
  [ -z "$(calls | grep '^s5cmd ' || true)" ]
}

@test "does not execute the backup file: it is read as KEY=value lines, never sourced" {
  printf 'S3_BUCKET=$(touch %s/pwned)\n' "${BATS_TEST_TMPDIR}" >> "${HOME}/.config/orrery/backup-s3.env"
  run "${OFF}"
  [ ! -e "${BATS_TEST_TMPDIR}/pwned" ]
}

@test "DRY_RUN=1 takes no snapshot and calls no client" {
  DRY_RUN=1 run "${OFF}"
  [ "${status}" -eq 0 ]
  [ -z "$(calls | grep -E '^(s5cmd|talosctl) ' || true)" ]
}

@test "-h exits 0, an argument exits 2, and it refuses in CI" {
  run "${OFF}" -h
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Usage: scripts/etcd-offsite.sh"* ]]
  run "${OFF}" extra
  [ "${status}" -eq 2 ]
  CI=true run "${OFF}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"refuses to run in CI"* ]]
}

@test "prints a kept line for every copy that is kept: 1 copy gives 1, 9 copies give the newest 7" {
  run "${OFF}"
  [ "${status}" -eq 0 ]
  [ "$(grep -c 'kept ' <<<"${output}")" -eq 1 ]
  put 8
  run "${OFF}"
  [ "${status}" -eq 0 ]
  [ "$(grep -c 'kept ' <<<"${output}")" -eq 7 ]
  [[ "${output}" != *"kept 20260101T000000Z.db.age"* ]]
}

# --- fetch ---
fetch_put() { printf 'age-encryption.org/v1\nenc\n' > "${STUB_S3_DIR}/orrery/${BUILD}/etcd/$1"; }

@test "fetch downloads the newest copy, decrypts it, prints the status table, and removes both files and the directory" {
  fetch_put 20261201T000000Z.db.age
  fetch_put 20261202T000000Z.db.age
  run "${OFF}" fetch
  echo "${output}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"REVISION"* && "${output}" == *"48213"* ]]
  grep -q "^s5cmd run" "${BATS_TEST_TMPDIR}/calls"
  grep -qF "20261202T000000Z.db.age" "${BATS_TEST_TMPDIR}/s3cmds"
  grep -q '^cp s3://.*20261202T000000Z.db.age ' "${BATS_TEST_TMPDIR}/s3cmds"
  [ -z "$(grep '^cp s3://.*20261201T' "${BATS_TEST_TMPDIR}/s3cmds" || true)" ]
  grep -q "^age -d -i ${HOME}/.config/orrery/backup-age.key -o .*20261202T000000Z.db " "${BATS_TEST_TMPDIR}/calls"
  grep -q '^etcdutl snapshot status .*20261202T000000Z.db -w table' "${BATS_TEST_TMPDIR}/calls"
  [[ "${output}" == *"removed"* ]]
  d="$(sed -n 's/^cp s3:[^ ]* \(.*\)\/$/\1/p' "${BATS_TEST_TMPDIR}/s3cmds" | head -n 1)"
  [ ! -e "${d}" ]
  clean
}

@test "fetch --snapshot-name downloads that copy; a name that is not there, or not of the form, fails" {
  fetch_put 20261201T000000Z.db.age
  fetch_put 20261202T000000Z.db.age
  run "${OFF}" fetch --snapshot-name 20261201T000000Z.db.age
  [ "${status}" -eq 0 ]
  grep -q '^cp s3://.*20261201T000000Z.db.age ' "${BATS_TEST_TMPDIR}/s3cmds"
  run "${OFF}" fetch --snapshot-name 20261209T000000Z.db.age
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"✗"* || "${output}" == *"is not under"* ]]
  run "${OFF}" fetch --snapshot-name ../x.db.age
  [ "${status}" -eq 2 ]
}

@test "fetch --build-id ID needs no cluster: no kubectl call, and no kubectl on the path is needed" {
  mkdir -p "${STUB_S3_DIR}/orrery/deadbeef/etcd"
  printf 'age-encryption.org/v1\nenc\n' > "${STUB_S3_DIR}/orrery/deadbeef/etcd/20261203T000000Z.db.age"
  run "${OFF}" fetch --build-id deadbeef
  echo "${output}"
  [ "${status}" -eq 0 ]
  [ -z "$(calls | grep '^kubectl ' || true)" ]
  grep -qF "orrery/deadbeef/etcd/" "${BATS_TEST_TMPDIR}/s3cmds"
  run "${OFF}" fetch --build-id xyz
  [ "${status}" -eq 2 ]
}

@test "fetch --output-dir DIR makes DIR with mode 700, refuses the state directory, and --keep keeps both files with a plaintext warning (plain mode 600)" {
  fetch_put 20261201T000000Z.db.age
  run "${OFF}" fetch --output-dir "${HOME}/.local/state/orrery/local/out"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"outside the state directory"* ]]
  run "${OFF}" fetch --keep --output-dir "${BATS_TEST_TMPDIR}/out"
  echo "${output}"
  [ "${status}" -eq 0 ]
  [ "$(stat -c %a "${BATS_TEST_TMPDIR}/out")" = 700 ]
  [ "$(stat -c %a "${BATS_TEST_TMPDIR}/out/20261201T000000Z.db")" = 600 ]
  [ -f "${BATS_TEST_TMPDIR}/out/20261201T000000Z.db.age" ]
  [[ "${output}" == *"${BATS_TEST_TMPDIR}/out/20261201T000000Z.db"* && "${output}" == *"Secret"* ]]
}

@test "fetch with no copy, a failed download, a download without the age header, a failed decrypt: ✗, and no plaintext left" {
  run "${OFF}" fetch
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"no copy"* ]]
  fetch_put 20261201T000000Z.db.age
  STUB_S3_GET_FAILS=1 run "${OFF}" fetch --output-dir "${BATS_TEST_TMPDIR}/o1"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"download failed"* ]]
  clean
  printf 'plain\n' > "${STUB_S3_DIR}/orrery/${BUILD}/etcd/20261201T000000Z.db.age"
  run "${OFF}" fetch --output-dir "${BATS_TEST_TMPDIR}/o2"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"age-encryption.org/v1"* ]]
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/o2")" ]
  fetch_put 20261201T000000Z.db.age
  STUB_AGE_FAILS=1 run "${OFF}" fetch --output-dir "${BATS_TEST_TMPDIR}/o3"
  [ "${status}" -ne 0 ]
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/o3")" ]
}

@test "fetch passes the credentials through the environment and stdin only, and masks a client's error" {
  fetch_put 20261201T000000Z.db.age
  run "${OFF}" fetch
  [ "${status}" -eq 0 ]
  grep -qF "AWS_ACCESS_KEY_ID=${S_KEYID} AWS_SECRET_ACCESS_KEY=${S_SECRET} S3_ENDPOINT_URL=${S_ENDPOINT}" "${BATS_TEST_TMPDIR}/s3env"
  STUB_S3_FAILS=1 run "${OFF}" fetch
  [ "${status}" -ne 0 ]
  clean
}

@test "fetch DRY_RUN=1 calls no client" {
  DRY_RUN=1 run "${OFF}" fetch
  [ "${status}" -eq 0 ]
  [ -z "$(calls | grep -E '^(s5cmd|age|etcdutl) ' || true)" ]
}

@test "backup is the same as no verb" {
  run "${OFF}" backup
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"kept "* ]]
}

@test "the old positional NAME, --build and --to of fetch, and make etcd-offsite and etcd-offsite-fetch with NAME, BUILD, DIR and ARGS, still work, each with the ⚠ once" {
  unset ORRERY_RENAMES_WARNED
  fetch_put 20261201T000000Z.db.age
  run --separate-stderr "${OFF}" fetch 20261201T000000Z.db.age --to "${BATS_TEST_TMPDIR}/old"
  [ "${status}" -eq 0 ]
  grep -q '^cp s3://.*20261201T000000Z.db.age ' "${BATS_TEST_TMPDIR}/s3cmds"
  [ "$(grep -cF '⚠ fetch NAME is now fetch --snapshot-name NAME; fetch NAME stops working on 2027-01-15' <<< "${stderr}")" -eq 1 ]
  [ "$(grep -cF '⚠ --to is now --output-dir; --to stops working on 2027-01-15' <<< "${stderr}")" -eq 1 ]
  unset ORRERY_RENAMES_WARNED
  mkdir -p "${STUB_S3_DIR}/orrery/deadbeef/etcd"
  printf 'age-encryption.org/v1\nenc\n' > "${STUB_S3_DIR}/orrery/deadbeef/etcd/20261203T000000Z.db.age"
  run --separate-stderr "${OFF}" fetch --build deadbeef
  [ "${status}" -eq 0 ]
  [ "$(grep -cF '⚠ --build is now --build-id; --build stops working on 2027-01-15' <<< "${stderr}")" -eq 1 ]
  run --separate-stderr make -C "${ROOT}" -n etcd-offsite
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"scripts/etcd-offsite.sh backup"* ]]
  [ "$(grep -cF '⚠ make etcd-offsite is now make etcd-offsite-backup' <<< "${output}")" -eq 1 ]
  run --separate-stderr make -C "${ROOT}" -n etcd-offsite-fetch NAME=20261201T000000Z.db.age BUILD=deadbeef DIR=/x ARGS=--keep
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'--snapshot-name "20261201T000000Z.db.age" --build-id "deadbeef" --output-dir "/x" --keep'* ]]
  for v in NAME:SNAPSHOT_NAME BUILD:BUILD_ID DIR:OUTPUT_DIR ARGS=--keep:KEEP=1; do
    [ "$(grep -cF "⚠ ${v%%:*} is now ${v#*:}; " <<< "${stderr}")" -eq 1 ]
  done
}
