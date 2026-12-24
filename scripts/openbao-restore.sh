#!/usr/bin/env bash
# Fetches an off-site snapshot of OpenBao and restores it into a cluster.
# Usage: scripts/openbao-restore.sh [-q] [-n] [-y] fetch | restore --kubeconfig-file FILE [--replace NAME]
# Environment: ORRERY_OPENBAO_RESTORE_S3_FILE, ORRERY_YES
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
set +x +a
export -n SHELLOPTS BASHOPTS

usage() {
  cat <<'EOS'
openbao-restore.sh: OpenBao's off-site snapshots, read back (a lab script: it refuses to run in CI).

Usage: scripts/openbao-restore.sh [-q] fetch [--build-id ID] [--snapshot-name NAME]
       scripts/openbao-restore.sh [-q] [-y] restore --kubeconfig-file FILE [--build-id ID] [--snapshot-name NAME] [--replace NAME]
       scripts/openbao-restore.sh -h

fetch    download the newest copy, or NAME (<UTC yyyymmddThhmmssZ>.snap.age), into a private temporary directory; refuse it without
         the age header; decrypt it with ~/.config/orrery/backup-age.key; check that it is whole; print its size and Raft index and
         nothing of its content; remove it. A trial of the copy and of both keys that changes nothing.
restore  the same, then put it into the OpenBao of the cluster of FILE (always named: there is no default). It lists what the store
         holds and asks; a store with values is refused unless --replace names the cluster of FILE. The restore is never forced, so
         OpenBao refuses a snapshot made with another unseal key before anything is replaced. Then: three replicas unsealed, a login,
         three voters, root tokens that came back with the data revoked, and the configuration comparison run as a Job.

The copies lie under openbao/<build id>/, the build id of the cluster that made them. With copies of one cluster it is found; with
several --build-id ID (8 hex characters) is required, so that a new cluster's empty store is never taken for the old one.

The bucket and its Object Read only key are in ~/.config/orrery/openbao-restore-s3.env (mode 600; S3_ENDPOINT, S3_BUCKET,
S3_ACCESS_KEY_ID, S3_SECRET_ACCESS_KEY), read as NAME=value, never sourced. Nothing in the bucket is changed or deleted.

Environment:
  ORRERY_OPENBAO_RESTORE_S3_FILE  another file of the bucket and the read-only key
  ORRERY_YES=1                    restore without asking (-y); it never stands for --replace
Examples:
  make openbao-restore-fetch
  make openbao-restore KUBECONFIG_FILE=$HOME/.local/state/orrery/local/kubeconfig
EOS
  help_common
}

parse_args "$@"
set -- "${args[@]}"
cmd=${1:-}
[[ $# -eq 0 ]] || shift

# --- the two halves that run inside `scripts/openbao.sh login`: the administrator's token is in BAO_TOKEN ------------------
# api METHOD PATH [CURL_ARG...]: one request; sets code, the answer is in ${work}/answer. The token goes in a header from a pipe.
api() {
  local method=$1 path=$2
  shift 2
  # not wrapped: the token is in a header from a pipe; the line of each step says what is asked
  code=$(curl -q -sS --noproxy '*' --proto '=https' --cacert "${BAO_CACERT}" --connect-timeout 10 --max-time 300 -X "${method}" \
    -H @<(printf 'X-Vault-Token: %s\n' "${BAO_TOKEN}") -o "${work}/answer" -w '%{http_code}' "$@" "${BAO_ADDR}/v1/${path}") || code=000
}
# names_under MOUNT PREFIX: every key under a kv store, one full path a line.
names_under() {
  local name
  local -a names
  api GET "$1/metadata/$2?list=true"
  [[ "${code}" != 404 ]] || return 0
  [[ "${code}" == 200 ]] || die "cannot list $1/$2 (${code}); nothing was replaced"
  mapfile -t names < <(jq -r '.data.keys[]' "${work}/answer")
  for name in "${names[@]}"; do
    name=${name//[^[:print:]]/}
    if [[ "${name}" == */ ]]; then names_under "$1" "$2${name}"; else printf '%s/%s\n' "$1" "$2${name}"; fi
  done
}
# put SNAPSHOT LABEL CLUSTER REPLACE
put() {
  local snapshot=$1 label=$2 cluster=$3 replace=$4 mount type
  local -a held=()
  api GET sys/mounts
  [[ "${code}" == 200 ]] || die "cannot read the store's mounts (${code}); nothing was replaced"
  while IFS=$'\t' read -r mount type; do
    case "${mount}:${type}" in
      apps:kv | platform:kv) names_under "${mount}" "" >"${work}/names" && mapfile -t -O "${#held[@]}" held <"${work}/names" ;;
      sys:* | identity:* | cubbyhole:*) ;;
      *) held+=("the mount ${mount}/ (${type})") ;;
    esac
  done < <(jq -r '.data | to_entries[] | (.key | rtrimstr("/")) + "\t" + .value.type' "${work}/answer")
  if [[ ${#held[@]} -gt 0 ]]; then
    info "the store of ${cluster} holds ${#held[@]} values or mounts (names only):"
    printf '  %s\n' "${held[@]:0:40}" >&2
    [[ ${#held[@]} -le 40 ]] || info "  and $((${#held[@]} - 40)) more"
    [[ "${replace}" == "${cluster}" ]] ||
      _refuse "the store holds values and a restore replaces all of them; nothing was replaced. To do it: --replace ${cluster}"
  else
    info "the store of ${cluster} holds no values"
  fi
  confirm "Replace the whole store of the cluster ${cluster} with the snapshot ${label}?"
  # sys/storage/raft/snapshot, never snapshot-force: OpenBao checks the snapshot against its own unseal key first
  api POST sys/storage/raft/snapshot --data-binary @"${snapshot}"
  if [[ "${code}" != 200 && "${code}" != 204 ]]; then
    local why
    why="$(jq -r '.errors // [] | join("; ")' "${work}/answer" 2>/dev/null || true)"
    [[ "${why}" != *"autoseal key"* && "${why}" != *"hash file"* ]] ||
      die "this store has another unseal key than the one the snapshot was made with; nothing was replaced. Put the kept key into the cluster (docs/operations/openbao.md, \"Restore\"). OpenBao said: ${why}"
    [[ "${code}" != 000 ]] || die "no answer from OpenBao: the store may or may not be replaced; log in and look before anything else"
    die "OpenBao did not take the snapshot (${code}): ${why}"
  fi
  pass "OpenBao took the snapshot ${label}"
}
# after: the restored store has three voters and no root token.
after() {
  local i voters=0 accessor revoked=0
  local -a accessors
  for ((i = 0; i < 90; i++)); do
    api GET sys/storage/raft/configuration
    voters=0
    [[ "${code}" != 200 ]] || voters=$(jq '[.data.config.servers[] | select(.voter)] | length' "${work}/answer")
    [[ "${voters}" != 3 ]] || break
    sleep 2
  done
  [[ "${voters}" == 3 ]] || die "the store has ${voters} voters, not 3 (docs/operations/openbao.md, \"Check the voters\")"
  pass "three voters"
  api GET "auth/token/accessors?list=true"
  [[ "${code}" == 200 ]] || die "cannot list the tokens (${code}): look for a root token yourself (docs/operations/openbao.md, \"Restore\")"
  mapfile -t accessors < <(jq -r '.data.keys[]' "${work}/answer")
  for accessor in "${accessors[@]}"; do
    api POST auth/token/lookup-accessor --data-binary @<(printf '%s' "${accessor}" | jq -Rs '{accessor: .}')
    [[ "${code}" == 200 ]] || continue # it ended in between
    jq -e '.data.policies | index("root")' "${work}/answer" >/dev/null || continue
    api POST auth/token/revoke-accessor --data-binary @<(printf '%s' "${accessor}" | jq -Rs '{accessor: .}')
    [[ "${code}" == 200 || "${code}" == 204 ]] || die "a root token came back with the data and could not be revoked (${code})"
    revoked=$((revoked + 1))
  done
  if [[ "${revoked}" -gt 0 ]]; then
    warn "revoked ${revoked} root token(s) that came back with the data"
  else
    pass "no root token in the restored store"
  fi
}

case "${cmd}" in
  __put | __after)
    [[ -n "${BAO_TOKEN:-}" && -n "${BAO_ADDR:-}" && -n "${BAO_CACERT:-}" ]] || usage_error "${cmd} is run by restore only"
    need_cmd curl jq
    orrery_tmpdir work
    code=000
    if [[ "${cmd}" == __put ]]; then put "$@"; else after; fi
    summary
    exit 0
    ;;
  fetch | restore) ;;
  '') usage_error "a subcommand is required: fetch or restore" ;;
  *) usage_error "unknown subcommand (fetch or restore)" ;;
esac

build='' want='' kubeconfig='' replace=''
while [[ $# -gt 0 ]]; do
  case $1 in
    --build-id)
      [[ "${2:-}" =~ ^[0-9a-f]{8}$ ]] || usage_error "--build-id needs 8 hex characters"
      build=$2
      ;;
    --snapshot-name)
      [[ "${2:-}" =~ ^[0-9]{8}T[0-9]{6}Z\.snap\.age$ ]] || usage_error "--snapshot-name is <UTC time>.snap.age, such as 20261224T060000Z.snap.age"
      want=$2
      ;;
    --kubeconfig-file)
      [[ "${cmd}" == restore && -n "${2:-}" ]] || usage_error "--kubeconfig-file FILE belongs to restore"
      kubeconfig=$(expand_home "$2")
      ;;
    --replace)
      [[ "${cmd}" == restore && -n "${2:-}" ]] || usage_error "--replace NAME belongs to restore"
      replace=$2
      ;;
    *) usage_error "unknown option or argument: $1" ;;
  esac
  shift 2
done
[[ "${cmd}" != restore || -n "${kubeconfig}" ]] || usage_error "restore needs --kubeconfig-file FILE: it never picks a cluster by itself"

need_lab cluster
need_cmd s5cmd age jq gzip tar sha256sum
[[ "${cmd}" == fetch ]] || need_cmd kubectl curl
s3_file=$(orrery_openbao_restore_s3_file)
IDENTITY="$(orrery_config_dir)/backup-age.key"

run_banner "openbao restore ${cmd}"
banner "openbao ${cmd}" "a snapshot from off site"
if dry; then
  summary "DRY_RUN: would download, decrypt and check a snapshot$([[ "${cmd}" == fetch ]] || echo ", then restore it"): nothing was called"
  exit 0
fi

cluster=''
if [[ "${cmd}" == restore ]]; then
  [[ -f "${kubeconfig}" ]] || die "no kubeconfig at $(display_path "${kubeconfig}")" 2
  need_cluster "${kubeconfig}"
  use_kubeconfig "${kubeconfig}"
  cluster=$(run_read "${KC[@]}" config view --minify -o 'jsonpath={.clusters[0].name}') || die "cannot read the cluster's name from $(display_path "${kubeconfig}")"
  [[ "${cluster}" =~ ^[A-Za-z0-9][A-Za-z0-9._@:-]*$ ]] || die "$(display_path "${kubeconfig}") names no cluster"
  [[ -z "${replace}" || "${replace}" == "${cluster}" ]] ||
    _refuse "--replace ${replace} does not name the cluster of this kubeconfig, which is ${cluster}; nothing was done"
fi

need_secret_file "${s3_file}" "the bucket and the read-only key: docs/operations/openbao.md, \"Snapshots\""
need_secret_file "${IDENTITY}" "your copy from the password manager"
backup_read "${s3_file}"

# s3 COMMAND: one `s5cmd run` with the command on stdin, the key in a subshell's environment; errors are masked.
s3() {
  local out rc=0 v
  out="$(
    export AWS_ACCESS_KEY_ID="${BK[S3_ACCESS_KEY_ID]}" AWS_SECRET_ACCESS_KEY="${BK[S3_SECRET_ACCESS_KEY]}" AWS_REGION=auto \
      AWS_EC2_METADATA_DISABLED=true S3_ENDPOINT_URL="${BK[S3_ENDPOINT]}"
    s5cmd run <<<"$1" 2>&1
  )" || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    for v in "${BK[S3_ENDPOINT]}" "${BK[S3_ENDPOINT]#https://}" "${BK[S3_BUCKET]}" "${BK[S3_ACCESS_KEY_ID]}" "${BK[S3_SECRET_ACCESS_KEY]}"; do out="${out//"${v}"/***}"; done
    printf '%s\n' "${out}" >&2
    return "${rc}"
  fi
  printf '%s\n' "${out}"
}

# --- the copy ---------------------------------------------------------------------------------------------------------
prefix="s3://${BK[S3_BUCKET]}/openbao/"
listing="$(s3 "ls ${prefix}${build:+${build}/}*")" || die "the listing failed (the error above is masked)"
# "<build id> <name> <size>", oldest first within a cluster
mapfile -t copies < <(awk -v b="${build}" '{n = $NF; sub(/^.*openbao\//, "", n); if (b != "" && n !~ /\//) n = b "/" n
  if (n ~ /^[0-9a-f]+\/[0-9]+T[0-9]+Z\.snap\.age$/) { split(n, p, "/"); print p[1], p[2], $(NF - 1) } }' <<<"${listing}" | sort)
[[ "${#copies[@]}" -gt 0 ]] || die "no snapshot under <bucket>/openbao/${build:+${build}/}"
mapfile -t builds < <(printf '%s\n' "${copies[@]}" | cut -d ' ' -f 1 | uniq)
if [[ ${#builds[@]} -gt 1 ]]; then
  for b in "${builds[@]}"; do
    last=$(printf '%s\n' "${copies[@]}" | grep "^${b} " | tail -n 1)
    read -r _ name size <<<"${last}"
    info "build ${b}: newest ${name} (${size} bytes)"
  done
  die "copies of ${#builds[@]} clusters: name one with --build-id ID (the lost cluster's; a new one's empty store is among them)" 2
fi
build=${builds[0]}
if [[ -n "${want}" ]]; then
  printf '%s\n' "${copies[@]}" | grep -q "^${build} ${want} " || die "${want} is not under <bucket>/openbao/${build}/"
  name=${want}
else
  read -r _ name _ <<<"${copies[-1]}"
fi

work=''
orrery_tmpdir work # removed on every way out
enc="${work}/${name}" plain="${work}/openbao.snap"
step "download ${build}/${name}"
s3 "cp ${prefix}${build}/${name} ${enc}" >/dev/null || die "the download failed (the error above is masked)"
[[ -s "${enc}" && "$(head -c 21 "${enc}" | tr -d '\0')" == "age-encryption.org/v1" ]] ||
  die "${name} does not start with the age header: refusing to decrypt it"
step "decrypt and check"
(umask 077 && age -d -i "${IDENTITY}" -o "${plain}" "${enc}") || die "age could not decrypt ${name}: is $(display_path "${IDENTITY}") the key it was encrypted to?"
sh "${here}/openbao-snapshot.sh" verify "${plain}" || die "${name} decrypts, but it is no whole snapshot"
index=$(tar -xzOf "${plain}" meta.json | jq -r '.Index')
pass "snapshot ${build}/${name}: $(stat -c %s "${enc}") bytes, $(stat -c %s "${plain}") decrypted, Raft index ${index}"

if [[ "${cmd}" == fetch ]]; then
  rm -f "${plain}" "${enc}"
  summary "the copy is readable (nothing kept)"
  exit 0
fi

# --- the restore ------------------------------------------------------------------------------------------------------
# session HALF ARG...: one half of this script with the administrator's token, which openbao.sh makes and revokes.
session() { ORRERY_KUBECONFIG_FILE="${kubeconfig}" "${here}/openbao.sh" login -- "${here}/openbao-restore.sh" "$@"; }
# unsealed: all three replicas say so, and one of them is active and Ready (after a restart that takes a moment longer).
unsealed() {
  local i
  for i in 0 1 2; do
    # not wrapped: polled for up to 3 minutes; the step line says what it waits for
    [[ "$("${KCW[@]}" -n openbao exec "openbao-${i}" -c openbao -- bao status -format=json 2>/dev/null | jq -r .sealed)" == false ]] || return 1
  done
  [[ "$(run_read "${KC[@]}" -n openbao get pods -l openbao-active=true -o 'jsonpath={.items[*].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" == True ]]
}

# wait_unsealed: up to 3 minutes for all three replicas; a failure says where to look.
wait_unsealed() {
  local i
  step "waiting for the three replicas"
  for ((i = 0; i < 90; i++)); do
    ! unsealed || return 0
    sleep 2
  done
  die "a replica is sealed or does not answer (docs/operations/openbao.md, \"Unseal problems\")"
}

# wait_caught_up: every replica has applied what the furthest one has committed, so none of them restarts with the old data.
wait_caught_up() {
  local i p out top low applied committed
  for ((i = 0; i < 90; i++)); do
    top=0 low=-1
    for p in 0 1 2; do
      # not wrapped: polled; the step line of wait_unsealed and the result say what happens
      out="$("${KCW[@]}" -n openbao exec "openbao-${p}" -c openbao -- bao status -format=json 2>/dev/null)" || true
      committed=$(jq -r '.raft_committed_index // 0' <<<"${out}") applied=$(jq -r '.raft_applied_index // 0' <<<"${out}")
      [[ "${committed:-0}" -le "${top}" ]] || top=${committed}
      [[ "${low}" -ge 0 && "${low}" -le "${applied:-0}" ]] || low=${applied:-0}
    done
    [[ "${low}" -le 0 || "${low}" -lt "${top}" ]] || return 0
    sleep 2
  done
  die "a replica is behind after the restore: do not restart one alone (docs/operations/openbao.md, \"Restore\")"
}

# every replica up first: a restore into a store that is still forming is not something that was tried
wait_unsealed
session __put "${plain}" "${build}/${name}" "${cluster}" "${replace}" || exit $?
rm -f "${plain}" "${enc}"
wait_unsealed
# The replica that took the snapshot keeps the new store's Raft keys in memory and the old ones on disk: restarted alone, it can no
# longer join ("tls: unrecognized name"). So all three restart together, once the others have what it has.
wait_caught_up
step "restarting the three replicas together"
run "${KCW[@]}" -n openbao delete pod -l app.kubernetes.io/name=openbao,component=server
wait_unsealed
pass "three replicas restarted and are unsealed"
# the logins came back with the data: a new one proves them
session __after || die "the data is restored, but the checks after it failed (above)"
step "comparing the policies and roles with the files (a Job from openbao-config-check)"
job="openbao-config-restore-$(date -u +%H%M%S)"
run "${KC[@]}" -n openbao create job "${job}" --from=cronjob/openbao-config-check
if ! run "${KCW[@]}" -n openbao wait --for=condition=complete --timeout=300s "job/${job}"; then
  run_read "${KCW[@]}" -n openbao logs "job/${job}" >&2 || true
  die "the data is restored, but the Job ${job} from openbao-config-check did not succeed: see its log above, then sync openbao (docs/operations/openbao.md, \"The weekly comparison\")"
fi
run "${KCW[@]}" -n openbao delete job "${job}"
pass "the configuration equals the files"
summary "restored ${build}/${name} into the cluster ${cluster}"
