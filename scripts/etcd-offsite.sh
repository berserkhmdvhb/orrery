#!/usr/bin/env bash
# An off-site copy of etcd: a fresh age-encrypted snapshot uploaded to the second company's storage (decision 9A), the newest 7 kept.
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  cat <<'EOS'
etcd-offsite.sh: take a fresh etcd snapshot, encrypted with age, and keep it off site, in the R2 bucket of ~/.config/orrery/backup-s3.env (a lab
script: it declines to run in CI).

Usage: scripts/etcd-offsite.sh [-q]
       scripts/etcd-offsite.sh -h

In this order:
  1. scripts/etcd.sh snapshot (make etcd-snapshot): the snapshot is taken, encrypted to the recipient of ~/.config/orrery/backup-age.key (only the
     public recipient is used) and written as ~/.local/state/orrery/etcd/<UTC yyyymmddThhmmssZ>.db.age (ORRERY_ENV=ovh: under .../ovh).
  2. It refuses to go on unless that file starts with the age header (age-encryption.org/v1): a plaintext snapshot never leaves the machine.
  3. It reads the build id (the first 8 characters of the kube-system UID, as gitops.sh up does) and uploads the file as
     s3://<bucket>/orrery/<build id>/etcd/<UTC time>.db.age.
  4. It lists that prefix, keeps the newest 7 copies and deletes older ones by name (only names of the form <UTC time>.db.age).
It prints object names and sizes only; the bucket is shown as <bucket>. The client is s5cmd (make tools); the credentials and the endpoint reach it
through its environment (AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, S3_ENDPOINT_URL), and its commands, with the bucket in them, on stdin: never
in argv. The file backup-s3.env is read as KEY=value lines, never sourced, and must have mode 600. DRY_RUN=1 takes no snapshot and calls no client.
Restoring from an off-site copy: docs/operations/operate.md, "Restore etcd from an off-site copy".

Environment:
  ORRERY_BACKUP_S3_FILE  another backup-s3.env (tests)
Examples:
  make etcd-offsite
EOS
  help_common
}
parse_args "$@"
set -- "${ARGS[@]}"
[[ $# -eq 0 ]] || usage_error "etcd-offsite takes no argument"
require_lab cluster

KEEP=7
BACKUP_S3="${ORRERY_BACKUP_S3_FILE:-${HOME}/.config/orrery/backup-s3.env}"
state_dir=$(orrery_state_dir)
KC=(kubectl --kubeconfig "${state_dir}/kubeconfig")
need_cmd s5cmd kubectl

banner "etcd off-site" "snapshot, encrypt, upload, keep ${KEEP}"
need_file "${BACKUP_S3}" 600 "the R2 credentials: make backup-keygen and docs/operations/build.md"
backup_read

# mask: stdin to stdout, every value of the file replaced (the bucket by <bucket>), so a client's error shows no bucket, endpoint or key.
mask() {
  local out v
  out="$(cat)"
  for v in "${BK[S3_ENDPOINT]}" "${BK[S3_ENDPOINT]#https://}" "${BK[S3_ACCESS_KEY_ID]}" "${BK[S3_SECRET_ACCESS_KEY]}"; do out="${out//"${v}"/***}"; done
  printf '%s\n' "${out//"${BK[S3_BUCKET]}"/<bucket>}"
}
# s3 COMMANDS: one `s5cmd run` with the commands on stdin; its output on stdout, its errors masked on stderr. The environment is set in a
# subshell, so it is in no argv and in no other process.
s3() {
  local out rc=0
  out="$(
    export AWS_ACCESS_KEY_ID="${BK[S3_ACCESS_KEY_ID]}" AWS_SECRET_ACCESS_KEY="${BK[S3_SECRET_ACCESS_KEY]}" AWS_REGION=auto \
      AWS_EC2_METADATA_DISABLED=true S3_ENDPOINT_URL="${BK[S3_ENDPOINT]}"
    s5cmd run <<<"$1" 2>&1
  )" || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    mask <<<"${out}" >&2
    return "${rc}"
  fi
  printf '%s\n' "${out}"
}

if dry; then
  step "snapshot (scripts/etcd.sh snapshot), refuse a file without the age header, upload etcd/<UTC time>.db.age, keep the newest ${KEEP}"
  summary "dry run: no snapshot taken, nothing uploaded"
  exit 0
fi

build_id="$(k_uid=$("${KC[@]}" get namespace kube-system -o jsonpath='{.metadata.uid}') && printf '%s' "${k_uid:0:8}")" ||
  die "could not read the kube-system namespace UID, the source of the build id in the backup path"
[[ -n "${build_id}" ]] || die "the kube-system namespace UID is empty, so there is no build id for the backup path (s3://<bucket>/orrery/<build id>)"
prefix="s3://${BK[S3_BUCKET]}/orrery/${build_id}/etcd/"

step "snapshot"
file="$("${here}/etcd.sh" snapshot | tail -n 1)"
[[ -f "${file}" ]] || die "etcd.sh snapshot printed no file"
[[ "$(head -c 21 "${file}" | tr -d '\0')" == "age-encryption.org/v1" ]] ||
  die "${file} does not start with the age header (age-encryption.org/v1): refusing to upload it"
name="${file##*/}"
[[ "${name}" =~ ^[0-9]{8}T[0-9]{6}Z\.db\.age$ ]] || die "${name} is not of the form <UTC time>.db.age"
size="$(stat -c %s "${file}")"

step "upload ${name} (${size} bytes) to <bucket>/orrery/${build_id}/etcd/"
s3 "cp ${file} ${prefix}${name}" >/dev/null || die "the upload failed (the error above is masked); nothing was deleted"

# list: "<size> <name>" per copy of the form <UTC time>.db.age, oldest first; the client may name an object by its bare name or by its URL.
listing="$(s3 "ls ${prefix}*")" || die "the listing failed (the error above is masked); nothing was deleted"
mapfile -t copies < <(awk '{n = $NF; sub(/^.*\//, "", n); if (n ~ /^[0-9]{8}T[0-9]{6}Z\.db\.age$/) print n, $3}' <<<"${listing}" | sort)
printf '%s\n' "${copies[@]}" | grep -q "^${name} " || die "${name} is not in the listing after the upload: nothing was deleted"
ok "uploaded <bucket>/orrery/${build_id}/etcd/${name} (${size} bytes)"

if [[ "${#copies[@]}" -gt "${KEEP}" ]]; then
  cmds=""
  for c in "${copies[@]:0:${#copies[@]}-KEEP}"; do
    cmds+="rm ${prefix}${c%% *}"$'\n'
    info "deleting ${c%% *} (older than the newest ${KEEP})"
  done
  s3 "${cmds}" >/dev/null || die "deleting the oldest copies failed (the error above is masked)"
fi
for c in "${copies[@]: -KEEP}"; do ok "kept ${c%% *} (${c##* } bytes)"; done
summary "etcd snapshot ${name} is off site (the newest ${KEEP} kept)"
