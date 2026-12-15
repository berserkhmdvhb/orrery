#!/usr/bin/env bash
# An off-site copy of etcd: a fresh age-encrypted snapshot uploaded to the second company's storage (decision 9A), the newest 7 kept.
# Usage: scripts/etcd-offsite.sh [-q] [backup]
# Environment: ORRERY_BACKUP_S3_FILE
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  cat <<'EOS'
etcd-offsite.sh: take a fresh etcd snapshot, encrypted with age, and keep it off site, in the R2 bucket of ~/.config/orrery/backup-s3.env (a lab
script: it declines to run in CI).

Usage: scripts/etcd-offsite.sh [-q] [backup]
       scripts/etcd-offsite.sh [-q] fetch [--snapshot-name NAME] [--build-id ID] [--output-dir DIR] [--keep]
       scripts/etcd-offsite.sh -h

backup (the default, so a call with no verb still works) does, in this order:
  1. scripts/etcd.sh snapshot (make etcd-snapshot): the snapshot is taken, encrypted to the recipient of ~/.config/orrery/backup-age.key (only the
     public recipient is used) and written as ~/.local/state/orrery/<env>/etcd/<UTC yyyymmddThhmmssZ>.db.age.
  2. It refuses to go on unless that file starts with the age header (age-encryption.org/v1): a plaintext snapshot never leaves the machine.
  3. It reads the build id (the first 8 characters of the kube-system UID, as gitops.sh up does) and uploads the file as
     s3://<bucket>/orrery/<build id>/etcd/<UTC time>.db.age.
  4. It lists that prefix, keeps the newest 7 copies and deletes older ones by name (only names of the form <UTC time>.db.age).
It prints object names and sizes only; the bucket is shown as <bucket>. The client is s5cmd (make tools); the credentials and the endpoint reach it
through its environment (AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, S3_ENDPOINT_URL), and its commands, with the bucket in them, on stdin: never
in argv. The file backup-s3.env is read as NAME=value lines, never sourced, and must have mode 600. DRY_RUN=1 takes no snapshot and calls no client.

fetch [--snapshot-name NAME] [--build-id ID] [--output-dir DIR] [--keep]  (make etcd-offsite-fetch SNAPSHOT_NAME= BUILD_ID= OUTPUT_DIR= KEEP=1)
  Downloads the newest copy under s3://<bucket>/orrery/<build id>/etcd/, or the named one (--snapshot-name: <UTC yyyymmddThhmmssZ>.db.age), into DIR
  (default: a new mktemp -d directory; it must be outside ~/.local/state/orrery and is made with mode 700). The build id is read from the
  running cluster, or given with --build-id ID (8 hex characters) when the cluster the copy came from is gone: then no cluster is needed.
  It refuses a download without the age header, decrypts it with ~/.config/orrery/backup-age.key to DIR/<NAME without .age> (mode 600), and
  prints `etcdutl snapshot status -w table` of it (hash, revision, total keys, size) and nothing else of the content. Then it deletes the
  plaintext and the download; --keep keeps both and warns: the plaintext is every Secret of the cluster. No copy, or a failed download: ✗.

The old forms still work until 2027-01-15, with a ⚠: the positional NAME, --build and --to.

Restoring from an off-site copy: docs/operations/operate.md, "Restore etcd from an off-site copy".

Environment:
  ORRERY_BACKUP_S3_FILE  another backup-s3.env (tests)
Examples:
  make etcd-offsite-backup
EOS
  help_common
}
parse_args "$@"
set -- "${args[@]}"
mode=upload
[[ "${1:-}" != backup ]] || shift
if [[ "${1:-}" == fetch ]]; then
  mode=fetch
  shift
  want='' build='' to='' keep=0
  while [[ $# -gt 0 ]]; do
    case $1 in
      --build | --build-id)
        [[ "$1" != --build ]] || renamed_warn --build --build-id
        [[ "${2:-}" =~ ^[0-9a-f]{8}$ ]] || usage_error "$1 needs a build id: 8 hex characters"
        build=$2
        shift
        ;;
      --to | --output-dir)
        [[ "$1" != --to ]] || renamed_warn --to --output-dir
        [[ -n "${2:-}" ]] || usage_error "$1 needs a directory"
        to=$(expand_home "$2")
        shift
        ;;
      --snapshot-name)
        [[ -z "${want}" && "${2:-}" =~ ^[0-9]{8}T[0-9]{6}Z\.db\.age$ ]] || usage_error "--snapshot-name must be one <UTC time>.db.age, such as 20261211T101500Z.db.age"
        want=$2
        shift
        ;;
      --keep) keep=1 ;;
      -*) usage_error "unknown option: $1" ;;
      *)
        renamed_warn "fetch NAME" "fetch --snapshot-name NAME"
        [[ -z "${want}" && "$1" =~ ^[0-9]{8}T[0-9]{6}Z\.db\.age$ ]] || usage_error "--snapshot-name must be one <UTC time>.db.age, such as 20261211T101500Z.db.age"
        want=$1
        ;;
    esac
    shift
  done
else
  [[ $# -eq 0 ]] || usage_error "etcd-offsite takes no argument (or the subcommand backup or fetch)"
fi
need_lab cluster

KEEP=7
backup_s3_file="$(orrery_backup_s3_file)"
readonly backup_s3_file
state_dir=$(orrery_state_dir)
use_kubeconfig "${state_dir}/kubeconfig"
need_cmd s5cmd
[[ "${mode}" == fetch && -n "${build}" ]] || need_cmd kubectl
[[ "${mode}" == upload ]] || need_cmd age etcdutl

run_banner "etcd off-site"
banner "etcd off-site" "$([[ "${mode}" == fetch ]] && echo "fetch and check a copy" || echo "snapshot, encrypt, upload, keep ${KEEP}")"
need_secret_file "${backup_s3_file}" "the R2 credentials: make backup-keygen and docs/operations/build.md"
backup_read

# redact_output: stdin to stdout, every value of the file replaced (the bucket by <bucket>), so a client's error shows no bucket, endpoint or key.
redact_output() {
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
    redact_output <<<"${out}" >&2
    return "${rc}"
  fi
  printf '%s\n' "${out}"
}

if [[ "${mode}" == fetch ]]; then
  AGE_KEY="${HOME}/.config/orrery/backup-age.key"
  need_secret_file "${AGE_KEY}" "make backup-keygen, or your copy from the password manager"
  if dry; then
    step "list etcd/ under the build's prefix, download the newest (or ${want:-the named}) copy, refuse a file without the age header, decrypt, print etcdutl snapshot status"
    summary "dry run: nothing downloaded, no client called"
    exit 0
  fi
  if [[ -z "${build}" ]]; then
    need_cluster
    build="$(k_uid=$(run_read "${KC[@]}" get namespace kube-system -o jsonpath='{.metadata.uid}') && printf '%s' "${k_uid:0:8}")" ||
      die "could not read the kube-system namespace UID, the source of the build id (the cluster is gone? use --build-id ID)"
    [[ -n "${build}" ]] || die "the kube-system namespace UID is empty: use --build-id ID"
  fi
  prefix="s3://${BK[S3_BUCKET]}/orrery/${build}/etcd/"
  step "list <bucket>/orrery/${build}/etcd/"
  listing="$(s3 "ls ${prefix}*")" || die "the listing failed (the error above is masked)"
  mapfile -t names < <(awk '{n = $NF; sub(/^.*\//, "", n); if (n ~ /^[0-9]{8}T[0-9]{6}Z\.db\.age$/) print n}' <<<"${listing}" | sort)
  [[ "${#names[@]}" -gt 0 ]] || die "no copy under <bucket>/orrery/${build}/etcd/ (a rebuilt cluster has a new build id: --build-id ID)"
  if [[ -n "${want}" ]]; then
    printf '%s\n' "${names[@]}" | grep -qx "${want}" || die "${want} is not under <bucket>/orrery/${build}/etcd/ (newest: ${names[-1]})"
    name=${want}
  else
    name=${names[-1]}
  fi
  made=0
  if [[ -z "${to}" ]]; then
    # standard S52: the snapshot copy can be large, so it stays under TMPDIR, not in the small $XDG_RUNTIME_DIR tmpfs
    to="$(make_private_dir "${TMPDIR:-/tmp}")"
    made=1
  else
    [[ "${to}" != *[[:space:]\"\'\\]* ]] || die "--output-dir must not hold spaces or quotes"
    real="$(realpath -m "${to}")"
    sreal="${state_dir%/ovh}" # the root of every environment's state, so an --output-dir under any of them is refused
    sreal="$(realpath -m "${sreal%/local}")"
    [[ "${real}/" != "${sreal}/"* ]] || die "--output-dir must be outside the state directory ${sreal}"
    if [[ -d "${real}" ]]; then
      [[ -z "$(ls -A "${real}")" ]] || die "${real} is not empty"
    fi
    mkdir -p "${real}"
    to=${real}
  fi
  chmod 700 "${to}"
  enc="${to}/${name}"
  plain="${to}/${name%.age}"
  [[ "${keep}" == 1 ]] || cleanup_add "${enc}" "${plain}"
  step "download ${name} to ${to}"
  s3 "cp ${prefix}${name} ${to}/" >/dev/null || die "the download failed (the error above is masked)"
  [[ -f "${enc}" ]] || die "the download left no file"
  [[ "$(head -c 21 "${enc}" | tr -d '\0')" == "age-encryption.org/v1" ]] || die "${name} does not start with the age header (age-encryption.org/v1): refusing to decrypt it"
  step "decrypt"
  (umask 077 && age -d -i "${AGE_KEY}" -o "${plain}" "${enc}") || {
    rm -f "${plain}"
    die "age could not decrypt ${name} (is ~/.config/orrery/backup-age.key the key it was made with?)"
  }
  chmod 600 "${plain}"
  step "etcdutl snapshot status"
  etcdutl snapshot status "${plain}" -w table || {
    rm -f "${plain}"
    die "etcdutl could not read the decrypted snapshot"
  }
  if [[ "${keep}" == 1 ]]; then
    warn "kept ${plain} (and ${enc}): the plaintext is etcd, every Secret of the cluster; delete it when done"
    printf '%s\n' "${plain}"
    summary "fetched ${name}; kept in ${to}"
  else
    rm -f "${plain}" "${enc}"
    ok "removed the decrypted file and the download"
    [[ "${made}" == 0 ]] || rmdir "${to}" 2>/dev/null || true
    summary "fetched ${name}: ${build}'s copy is readable (nothing kept)"
  fi
  exit 0
fi

if dry; then
  step "snapshot (scripts/etcd.sh snapshot), refuse a file without the age header, upload etcd/<UTC time>.db.age, keep the newest ${KEEP}"
  summary "dry run: no snapshot taken, nothing uploaded"
  exit 0
fi

need_cluster
build_id="$(k_uid=$(run_read "${KC[@]}" get namespace kube-system -o jsonpath='{.metadata.uid}') && printf '%s' "${k_uid:0:8}")" ||
  die "could not read the kube-system namespace UID, the source of the build id in the backup path"
[[ -n "${build_id}" ]] || die "the kube-system namespace UID is empty, so there is no build id for the backup path (s3://<bucket>/orrery/<build id>)"
prefix="s3://${BK[S3_BUCKET]}/orrery/${build_id}/etcd/"

step "snapshot"
file="$("${here}/etcd.sh" snapshot | tail -n 1)"
[[ -f "${file}" ]] || die "etcd.sh snapshot printed no file"
[[ "$(head -c 21 "${file}" | tr -d '\0')" == "age-encryption.org/v1" ]] ||
  die "$(display_path "${file}") does not start with the age header (age-encryption.org/v1): refusing to upload it"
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
for c in "${copies[@]:$((${#copies[@]} > KEEP ? ${#copies[@]} - KEEP : 0))}"; do ok "kept ${c%% *} (${c##* } bytes)"; done
summary "etcd snapshot ${name} is off site (the newest ${KEEP} kept)"
