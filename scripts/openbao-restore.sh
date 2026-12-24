#!/usr/bin/env bash
# Fetches an off-site snapshot of OpenBao and restores it into a cluster.
# Usage: scripts/openbao-restore.sh [-q] [-n] [-y] fetch | restore --kubeconfig-file FILE [--replace NAME]
# Environment: ORRERY_OPENBAO_RESTORE_S3_FILE, ORRERY_OPENBAO_RESTORE_WAIT_SECONDS, ORRERY_YES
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
         holds and asks; a store with values is refused unless --replace names the cluster of FILE as the refusal prints it:
         <name in FILE>/<build id>, the first 8 characters of the live kube-system UID. The restore is never forced, so OpenBao
         refuses a snapshot made with another unseal key before anything is replaced. It counts only when OpenBao no longer knows the
         token used before it. Then: three replicas restarted together, a login, three voters, root tokens that came back with the
         data revoked, and the configuration comparison run as a Job.

The copies lie under openbao/<build id>/, the build id of the cluster that made them. With copies of one cluster it is found; with
several --build-id ID (8 hex characters) is required, so that a new cluster's empty store is never taken for the old one. A copy whose
name is in the future is refused; a newest copy older than 8 hours, or a name that differs from the bucket's own time by more than an
hour, is warned about.

The bucket and its Object Read only key are in ~/.config/orrery/openbao-restore-s3.env (mode 600; S3_ENDPOINT, S3_BUCKET,
S3_ACCESS_KEY_ID, S3_SECRET_ACCESS_KEY), read as NAME=value, never sourced. Nothing in the bucket is changed or deleted.

Environment:
  ORRERY_OPENBAO_RESTORE_S3_FILE  another file of the bucket and the read-only key
  ORRERY_YES=1                    restore without asking (-y); it never stands for --replace
  ORRERY_OPENBAO_RESTORE_WAIT_SECONDS  how long the proof of a restore may take (180), and the replicas' catching up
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
# keys_of: the list in ${work}/answer into ${work}/keys, one key a line: URL-encoded, a tab, and escaped for printing. A list that
# cannot be read, or an empty one, fails.
keys_of() {
  jq -er '.data.keys | if type == "array" and length > 0 then .[] else error("no list") end |
    (if endswith("/") then (.[:-1] | @uri) + "/" else @uri end) + "\t" + (@json | .[1:-1])' "${work}/answer" >"${work}/keys"
}
# names_under MOUNT PREFIX SHOWN: every key under a kv store is added to held. A 404 is an empty store only at its root.
names_under() {
  local line
  local -a lines
  api GET "$1/metadata/$2?list=true"
  if [[ "${code}" == 404 && -z "$2" ]] && jq -e '.errors == []' "${work}/answer" >/dev/null; then return 0; fi
  [[ "${code}" == 200 ]] || die "cannot list $1/$3 (${code}); nothing was replaced"
  keys_of || die "cannot read the list of $1/$3; nothing was replaced"
  mapfile -t lines <"${work}/keys"
  for line in "${lines[@]}"; do
    if [[ "${line%%$'\t'*}" == */ ]]; then names_under "$1" "$2${line%%$'\t'*}" "$3${line#*$'\t'}"; else held+=("$1/$3${line#*$'\t'}"); fi
  done
}
# look: what the store holds (held) and what is not as this script knows it (odd).
look() {
  local mount type version
  api GET sys/mounts
  [[ "${code}" == 200 ]] || die "cannot read the store's mounts (${code}); nothing was replaced"
  jq -er '.data | to_entries[] | .key + " " + .value.type + " " + (.value.options.version // "-")' "${work}/answer" >"${work}/mounts" ||
    die "cannot read the store's mounts; nothing was replaced"
  for mount in sys apps platform; do
    grep -q "^${mount}/ " "${work}/mounts" || odd+=("no mount ${mount}/")
  done
  local -a mounts
  mapfile -t mounts <"${work}/mounts"
  for mount in "${mounts[@]}"; do
    read -r mount type version <<<"${mount}"
    case "${mount}:${type}" in
      apps/:kv | platform/:kv)
        if [[ "${version}" == 2 ]]; then names_under "${mount%/}" "" ""; else odd+=("${mount} is not a version 2 store"); fi
        ;;
      sys/:* | identity/:* | cubbyhole/:*) ;;
      *) held+=("the mount ${mount} (${type})") ;;
    esac
  done
}
# put SNAPSHOT LABEL WHEN CLUSTER REPLACE MARK: MARK says "sent" once OpenBao may have taken the snapshot, "restored" once it is proven.
put() {
  local snapshot=$1 label=$2 when=$3 cluster=$4 replace=$5 mark=$6 end
  local -a held=() odd=()
  # the token of before the restore proves it afterwards, so it has to be known to work now
  api GET auth/token/lookup-self
  [[ "${code}" == 200 ]] || die "the token is not accepted before the restore (${code}); nothing was replaced"
  look
  if [[ ${#held[@]} -gt 0 ]]; then
    info "the store of ${cluster} holds ${#held[@]} values or mounts (names only):"
    printf '  %s\n' "${held[@]:0:40}" >&2
    [[ ${#held[@]} -le 40 ]] || info "  and $((${#held[@]} - 40)) more"
  fi
  [[ ${#odd[@]} -eq 0 ]] || warn "the store of ${cluster} is not as expected, so it is not taken for empty: $(printf '%s; ' "${odd[@]}")"
  if [[ ${#held[@]} -gt 0 || ${#odd[@]} -gt 0 ]]; then
    [[ "${replace}" == "${cluster}" ]] ||
      _refuse "a restore replaces all of the store; nothing was replaced. To do it: --replace ${cluster}"
  else
    info "the store of ${cluster} holds no values"
  fi
  confirm "Replace the whole store of the cluster ${cluster} with the snapshot ${label} (the bucket's time: ${when} UTC)?"
  # sys/storage/raft/snapshot, never snapshot-force: OpenBao checks the snapshot against its own unseal key first
  api POST sys/storage/raft/snapshot --data-binary @"${snapshot}"
  case "${code}" in
    200 | 204) echo sent >"${mark}" ;;
    000)
      echo sent >"${mark}"
      warn "no answer to the restore: the token of before will tell whether it happened"
      ;;
    *)
      local why
      why="$(jq -r '.errors // [] | join("; ")' "${work}/answer" 2>/dev/null || true)"
      [[ "${why}" != *"autoseal key"* && "${why}" != *"hash file"* ]] ||
        die "this store has another unseal key than the one the snapshot was made with; nothing was replaced. Put the kept key into the cluster (docs/operations/openbao.md, \"Restore\"). OpenBao said: ${why}"
      die "OpenBao did not take the snapshot (${code}): ${why}"
      ;;
  esac
  # an accepted request is not a restore: the token of before cannot be in the snapshot, so only a 403 for it proves one
  local start=${SECONDS} asked=0
  end=$((SECONDS + limit))
  while :; do
    asked=$((asked + 1))
    api GET auth/token/lookup-self
    [[ "${code}" != 403 ]] || break
    [[ "${SECONDS}" -lt "${end}" ]] ||
      die "after ${limit} s OpenBao still knows the token of before the restore, or does not say that it does not (${code}): the restore is not proven and nothing was restarted. Look at the values before anything else (docs/operations/openbao.md, \"Restore\")"
    sleep 1
  done
  echo restored >"${mark}"
  pass "OpenBao took the snapshot ${label}: the token of before is gone (lookup ${asked}, after $((SECONDS - start)) s)"
}
# after: the restored store has three voters and no root token.
after() {
  local i voters=0 line accessor root revoked=0
  local -a lines
  for ((i = 0; i < 90; i++)); do
    api GET sys/storage/raft/configuration
    voters=0
    [[ "${code}" != 200 ]] || voters=$(jq '[.data.config.servers[] | select(.voter)] | length' "${work}/answer") || voters=0
    [[ "${voters}" != 3 ]] || break
    sleep 2
  done
  [[ "${voters}" == 3 ]] || die "the store has ${voters} voters, not 3 (docs/operations/openbao.md, \"Check the voters\")"
  pass "three voters"
  local unchecked="look for a root token yourself (docs/operations/openbao.md, \"Restore\")"
  api GET "auth/token/accessors?list=true"
  [[ "${code}" == 200 ]] || die "cannot list the tokens (${code}): ${unchecked}"
  keys_of || die "cannot read the list of tokens: ${unchecked}"
  mapfile -t lines <"${work}/keys"
  for line in "${lines[@]}"; do
    accessor=${line#*$'\t'}
    api POST auth/token/lookup-accessor --data-binary @<(printf '%s' "${accessor}" | jq -Rs '{accessor: .}')
    # the server's own answer for a token that ended since the list was made; anything else stops
    if [[ "${code}" == 400 ]] && jq -e '.errors | join(" ") | contains("invalid accessor")' "${work}/answer" >/dev/null; then continue; fi
    [[ "${code}" == 200 ]] || die "cannot look at a token (${code}): ${unchecked}"
    root=$(jq -r '.data.policies | if type == "array" then index("root") != null else error("no policies") end' "${work}/answer") &&
      [[ "${root}" == true || "${root}" == false ]] || die "cannot read what a token may do: ${unchecked}"
    [[ "${root}" == true ]] || continue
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

# how long the proof of a restore, and the replicas' catching up, may take
limit=${ORRERY_OPENBAO_RESTORE_WAIT_SECONDS:-180}
[[ "${limit}" =~ ^[0-9]{1,4}$ ]] || usage_error "ORRERY_OPENBAO_RESTORE_WAIT_SECONDS is a number of seconds"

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
  name=$(run_read "${KC[@]}" config view --minify -o 'jsonpath={.clusters[0].name}') || die "cannot read the cluster's name from $(display_path "${kubeconfig}")"
  [[ "${name}" =~ ^[A-Za-z0-9][A-Za-z0-9._@:-]*$ ]] || die "$(display_path "${kubeconfig}") names no cluster"
  # every Talos cluster here has the same name: the UID tells one build from another
  uid=$(run_read "${KC[@]}" get namespace kube-system -o 'jsonpath={.metadata.uid}') || die "cannot read the kube-system UID of the cluster of $(display_path "${kubeconfig}")"
  [[ "${uid:0:8}" =~ ^[0-9a-f]{8}$ ]] || die "the kube-system UID of the cluster of $(display_path "${kubeconfig}") is not readable"
  cluster="${name}/${uid:0:8}"
  [[ -z "${replace}" || "${replace}" == "${cluster}" ]] ||
    _refuse "--replace ${replace} does not name the cluster of this kubeconfig; nothing was done. It is: --replace ${cluster}"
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
  if (n ~ /^[0-9a-f]+\/[0-9]+T[0-9]+Z\.snap\.age$/) { split(n, p, "/"); print p[1], p[2], $(NF - 1), $1, $2 } }' <<<"${listing}" | sort)
[[ "${#copies[@]}" -gt 0 ]] || die "no snapshot under <bucket>/openbao/${build:+${build}/}"
mapfile -t builds < <(printf '%s\n' "${copies[@]}" | cut -d ' ' -f 1 | uniq)
if [[ ${#builds[@]} -gt 1 ]]; then
  for b in "${builds[@]}"; do
    last=$(printf '%s\n' "${copies[@]}" | grep "^${b} " | tail -n 1)
    read -r _ name size _ <<<"${last}"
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
# the name is the job's word for the time; the bucket has its own
read -r _ _ _ day clock <<<"$(printf '%s\n' "${copies[@]}" | grep "^${build} ${name} ")"
named=$(date -u -d "${name:0:4}-${name:4:2}-${name:6:2}T${name:9:2}:${name:11:2}:${name:13:2}Z" +%s) || die "${name} holds no time"
[[ "${day}" =~ ^[0-9]{4}/[0-9]{2}/[0-9]{2}$ && "${clock}" =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2} ]] || die "the listing gives no time of change for ${name}"
changed=$(date -u -d "${day//\//-}T${clock}Z" +%s) || die "the listing gives no time of change for ${name}"
when="${day//\//-} ${clock}" now=$(date -u +%s)
[[ $((named - now)) -le 600 ]] || die "${name} is in the future by its name: refused. Pick a copy with --snapshot-name"
apart=$((named > changed ? named - changed : changed - named))
[[ "${apart}" -le 3600 ]] || warn "the name ${name} and the bucket's time of change (${when} UTC) differ by $((apart / 3600)) hours or more"
age_hours=$(((now - (named < changed ? named : changed)) / 3600))
[[ -n "${want}" || "${age_hours}" -lt 8 ]] || warn "the newest copy is ${age_hours} hours old: is the CronJob openbao-snapshot still running?"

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
pass "snapshot ${build}/${name} (the bucket's time: ${when} UTC): $(stat -c %s "${enc}") bytes, $(stat -c %s "${plain}") decrypted, Raft index ${index}"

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

# wait_caught_up: every replica has applied what the furthest one has committed, so none of them restarts with the old data. A replica
# that does not say how far it is has not caught up.
wait_caught_up() {
  local p out top low applied committed seen end=$((SECONDS + limit))
  while :; do
    top=0 low='' seen=0
    for p in 0 1 2; do
      # not wrapped: polled; the step line of wait_unsealed and the result say what happens
      out="$("${KCW[@]}" -n openbao exec "openbao-${p}" -c openbao -- bao status -format=json 2>/dev/null)" || continue
      read -r committed applied <<<"$(jq -r '"\(.raft_committed_index // 0) \(.raft_applied_index // 0)"' <<<"${out}" 2>/dev/null)" || continue
      [[ "${committed}" =~ ^[1-9][0-9]*$ && "${applied}" =~ ^[1-9][0-9]*$ ]] || continue
      seen=$((seen + 1))
      [[ "${committed}" -le "${top}" ]] || top=${committed}
      [[ -n "${low}" && "${low}" -le "${applied}" ]] || low=${applied}
    done
    [[ "${seen}" -ne 3 || "${low}" -lt "${top}" ]] || return 0
    [[ "${SECONDS}" -lt "${end}" ]] || break
    sleep 2
  done
  die "a replica is behind after the restore, or does not say: do not restart one alone (docs/operations/openbao.md, \"Restore\")"
}

# every replica up first: a restore into a store that is still forming is not something that was tried
wait_unsealed
mark="${work}/accepted" put_rc=0
session __put "${plain}" "${build}/${name}" "${when}" "${cluster}" "${replace}" "${mark}" || put_rc=$?
rm -f "${plain}" "${enc}"
# A proven restore goes on, whatever openbao.sh says afterwards: a store left without the joint restart loses a replica later.
[[ -f "${mark}" && "$(<"${mark}")" == restored ]] || exit $((put_rc > 0 ? put_rc : 1))
[[ "${put_rc}" -eq 0 ]] || warn "scripts/openbao.sh ended with exit ${put_rc} after the restore (above): the restart and the checks go on"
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
[[ "${put_rc}" -eq 0 ]] || die "restored and checked, but scripts/openbao.sh ended with exit ${put_rc} right after the restore (above)"
summary "restored ${build}/${name} into the cluster ${cluster}"
