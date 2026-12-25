#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# OpenBao's snapshots and their restore: scripts/openbao-snapshot.sh (what the CronJob runs) with stub bao, age and curl; the job's
# manifests; scripts/gitops.sh's Secret; and scripts/openbao-restore.sh against the stand-in OpenBao of tests/openbao-cli.bats with a
# stub s5cmd, kubectl and age. What a real store does was measured on kind (records/0015-openbao-restore.md).

load lib/stub-path

SENTINEL='SENTINEL-secret-9c1e'

setup_file() {
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=stub -addext subjectAltName=IP:127.0.0.1 \
    -keyout "${BATS_FILE_TMPDIR}/tls.key" -out "${BATS_FILE_TMPDIR}/tls.crt" 2>/dev/null
}

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  SNAP="${ROOT}/scripts/openbao-snapshot.sh"
  RESTORE="${ROOT}/scripts/openbao-restore.sh"
  Y="${ROOT}/gitops/openbao/snapshot.yaml"
  export PATH="${PATH}:${ROOT}/.tools/bin"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_ENV ORRERY_YES ORRERY_RUN_ID ORRERY_MAKE_TARGET BAO_TOKEN
  export HOME="${BATS_TEST_TMPDIR}/home" TMPDIR="${BATS_TEST_TMPDIR}/tmp" XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run" ORRERY_BANNER=off
  BIN="${BATS_TEST_TMPDIR}/bin" ARGS="${BATS_TEST_TMPDIR}/args" W="${BATS_TEST_TMPDIR}/work"
  mkdir -p "${HOME}/.config/orrery" "${TMPDIR}" "${XDG_RUNTIME_DIR}" "${BIN}" "${W}/tools" "${BATS_TEST_TMPDIR}/age-release/age"
  chmod 700 "${XDG_RUNTIME_DIR}"
  : >"${ARGS}"
  export STUB_ARGS="${ARGS}" STUB_DIR="${BATS_TEST_TMPDIR}"
}

# snapshot_file FILE: a made-up Raft snapshot, as OpenBao writes one: a gzipped tar with the sums of its parts.
snapshot_file() {
  local d="${BATS_TEST_TMPDIR}/snapshot-parts"
  mkdir -p "${d}"
  printf '{"Version":1,"Index":42,"Term":3}\n' >"${d}/meta.json"
  head -c 20000 /dev/urandom >"${d}/state.bin"
  (cd "${d}" && sha256sum meta.json state.bin >SHA256SUMS && echo sealed >SHA256SUMS.sealed && tar -czf "$1" meta.json state.bin SHA256SUMS SHA256SUMS.sealed)
}

# --- the script in the job --------------------------------------------------------------------------------------------
job_stubs() {
  snapshot_file "${BATS_TEST_TMPDIR}/good.snap"
  cat >"${BIN}/bao" <<'EOS'
#!/bin/bash
printf 'bao %s\n' "$*" >>"${STUB_ARGS}"
case "$1 $2 $3" in
  "write -field=token auth/kubernetes/login") echo "s.SENTINEL-secret-9c1e" ;;
  "operator raft snapshot")
    case "${STUB_SNAPSHOT:-good}" in
      good) cp "${STUB_DIR}/good.snap" "$5" ;;
      empty) : >"$5" ;;
      cut) head -c 5000 "${STUB_DIR}/good.snap" >"$5" ;;
      fails) head -c 5000 "${STUB_DIR}/good.snap" >"$5"; echo "Error taking the snapshot: incomplete snapshot" >&2; exit 2 ;;
    esac ;;
  "token revoke -self") ;;
  *) exit 9 ;;
esac
EOS
  printf '#!/bin/sh\nset -e\n[ "$1" = -r ] && [ "$3" = -o ] || exit 9\nprintf "age %%s\\n" "$*" >>"$STUB_ARGS"\nif [ -n "${STUB_AGE_PLAIN:-}" ]; then cp "$5" "$4"; else { echo age-encryption.org/v1; base64 "$5"; } >"$4"; fi\n' >"${BATS_TEST_TMPDIR}/age-release/age/age"
  chmod +x "${BATS_TEST_TMPDIR}/age-release/age/age"
  tar -C "${BATS_TEST_TMPDIR}/age-release" -czf "${BATS_TEST_TMPDIR}/age.tgz" age/age
  # curl: the download of age, and the store (made-up: STUB_DIR/bucket); STUB_PUT_CODE answers a PUT, STUB_SHORT makes it keep less
  cat >"${BIN}/curl" <<'EOS'
#!/bin/bash
printf 'curl %s\n' "$*" >>"${STUB_ARGS}"
out='' file='' head=0 config=0 headers=()
while (($#)); do
  case $1 in
    -o) out=$2; shift ;; -T) file=$2; shift ;; -I | --head) head=1 ;; -K) config=1; shift ;; -H) headers+=("$2"); shift ;;
    -w | --max-time | --proto | --proto-redir) shift ;; -*) ;; *) url=$1 ;;
  esac
  shift
done
if ((config)); then
  conf=$(cat)
  printf '%s\n' "${conf}" >>"${STUB_DIR}/curl-config"
  url=$(sed -n 's/^url = "\(.*\)"$/\1/p' <<<"${conf}")
else
  cp "${STUB_DIR}/age.tgz" "${out}"
  exit 0
fi
object="${STUB_DIR}/bucket/${url##*/made-up-bucket/}"
if [[ -n "${file}" ]]; then
  printf '%s\n' "${headers[@]}" >>"${STUB_DIR}/headers"
  if [[ -e "${object}" && " ${headers[*]} " == *"If-None-Match: *"* ]] || [[ -n "${STUB_PUT_CODE:-}" ]]; then
    printf '<Error><Code>PreconditionFailed</Code><Message>SENTINEL-secret-9c1e</Message></Error>' >"${out}"
    printf '%s' "${STUB_PUT_CODE:-412}"
    exit 0
  fi
  mkdir -p "$(dirname "${object}")"
  if [[ -n "${STUB_SHORT:-}" ]]; then head -c 10 "${file}" >"${object}"; else cp "${file}" "${object}"; fi
  : >"${out}"
  printf 200
elif ((head)); then
  printf 'HTTP/1.1 200 OK\r\nContent-Length: %s\r\n\r\n' "$(stat -c %s "${object}")" >"${out}"
  printf 200
fi
EOS
  chmod +x "${BIN}/bao" "${BIN}/curl"
  stub_path "${BIN}"
  export BAO_ADDR=https://openbao.invalid:8200 S3_ENDPOINT=https://SENTINEL-secret-9c1e.example.invalid S3_BUCKET=made-up-bucket
  export S3_ACCESS_KEY_ID="${SENTINEL}-id" S3_SECRET_ACCESS_KEY="${SENTINEL}-key" BUILD_ID=0a1b2c3d
  export AGE_RECIPIENT=age1madeuprecipient AGE_URL=https://example.invalid/age.tgz
  AGE_SHA256="$(sha256sum "${BATS_TEST_TMPDIR}/age.tgz" | cut -d' ' -f1)"
  export AGE_SHA256
  echo stub-jwt >"${BATS_TEST_TMPDIR}/jwt"
}
take() { sh "${SNAP}" take "${W}" "${BATS_TEST_TMPDIR}/jwt"; }
upload() { sh "${SNAP}" upload "${W}"; }
uploaded() { find "${BATS_TEST_TMPDIR}/bucket" -type f 2>/dev/null; }

@test "the job runs every six hours and encrypts before the upload" {
  [ "$(yq '.kind + " " + .metadata.name + " " + .spec.schedule + " " + .spec.concurrencyPolicy' "${Y}" | head -n 1)" = "CronJob openbao-snapshot 0 */6 * * * Forbid" ]
  # a schedule missed for days still runs once at the next start: no deadline that would drop it
  [ "$(yq 'select(.kind == "CronJob") | .spec | has("startingDeadlineSeconds")' "${Y}")" = false ]
  [ "$(yq 'select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec | .initContainers[0].args[0] + " " + .containers[0].args[0]' "${Y}")" = "take upload" ]
  job_stubs
  take
  run upload
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  local object
  object="$(uploaded)"
  [[ "${object}" =~ /openbao/0a1b2c3d/[0-9]{8}T[0-9]{6}Z\.snap\.age$ ]]
  [ "$(head -c 21 "${object}")" = "age-encryption.org/v1" ]
  [ ! -e "${W}/openbao.snap" ]
  grep -q '^age -r age1madeuprecipient ' "${ARGS}"
  grep -q '^aws-sigv4 = "aws:amz:auto:s3"$' "${BATS_TEST_TMPDIR}/curl-config"
  grep -q '^If-None-Match: \*$' "${BATS_TEST_TMPDIR}/headers"
}

@test "its policy may take a snapshot and nothing else" {
  local g="${ROOT}/gitops/openbao/generated/config-files.yaml"
  [ "$(yq '.data["bao-snapshot.policy"]' "${g}")" = 'path "sys/storage/raft/snapshot" { capabilities = ["read"] }' ]
  [ "$(yq '.data["bao-snapshot.role"]' "${g}" | jq -cS .)" = '{"audience":"openbao","bound_service_account_names":["bao-snapshot"],"bound_service_account_namespaces":["openbao"],"token_max_ttl":"10m","token_policies":["bao-snapshot"],"token_ttl":"10m"}' ]
  "${ROOT}/scripts/openbao-render.sh" --check -q
  # the job logs in with it, with a token of its own account and audience
  [ "$(yq 'select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.serviceAccountName' "${Y}")" = bao-snapshot ]
  [ "$(yq 'select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.volumes[] | select(.projected) | .projected.sources[0].serviceAccountToken.audience' "${Y}")" = openbao ]
}

@test "the job's containers are restricted, images by digest, the plaintext only in memory, age by the pinned hash" {
  local s row
  s="$(yq -o=json 'select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec' "${Y}")"
  [ "$(jq -r '.automountServiceAccountToken' <<<"${s}")" = false ]
  [ "$(jq -r '.securityContext.runAsNonRoot' <<<"${s}")" = true ]
  [ "$(jq -r '[(.initContainers[], .containers[]) | .securityContext | select(.allowPrivilegeEscalation == false and .readOnlyRootFilesystem and .capabilities.drop == ["ALL"])] | length' <<<"${s}")" = 2 ]
  [ "$(jq -r '[(.initContainers[], .containers[]).image | select(test("@sha256:[0-9a-f]{64}$"))] | length' <<<"${s}")" = 2 ]
  [ "$(jq -r '.volumes[] | select(.name == "work") | .emptyDir | .medium + " " + .sizeLimit' <<<"${s}")" = "Memory 128Mi" ]
  [ "$(jq -r '.containers[0].envFrom[0].secretRef | .name + " " + (.optional | tostring)' <<<"${s}")" = "openbao-snapshot-s3 true" ]
  [ "$(jq -r '[.initContainers[].envFrom // empty] | length' <<<"${s}")" = 0 ]
  row="$(awk -F'\t' '$1 == "age"' "${ROOT}/tools/pins.tsv")"
  [ "$(jq -r '.containers[0].env[] | select(.name == "AGE_URL") | .value' <<<"${s}")" = "$(cut -f4 <<<"${row}")" ]
  [ "$(jq -r '.containers[0].env[] | select(.name == "AGE_SHA256") | .value' <<<"${s}")" = "$(cut -f5 <<<"${row}")" ]
}

@test "an empty, cut-off or unencrypted snapshot is an error and nothing is uploaded" {
  job_stubs
  local how
  for how in empty cut fails; do
    STUB_SNAPSHOT="${how}" run take
    [ "${status}" -eq 1 ] || { echo "${how}: ${status} ${output}"; false; }
    [ ! -e "${W}/openbao.snap" ] || { echo "${how}: the file stayed"; false; }
    run upload
    [ "${status}" -eq 1 ]
  done
  # the upload checks again: a file cut after it was taken
  head -c 5000 "${BATS_TEST_TMPDIR}/good.snap" >"${W}/openbao.snap"
  run upload
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"cut off"* ]]
  # parts that do not match their sums
  local d="${BATS_TEST_TMPDIR}/snapshot-parts"
  echo changed >>"${d}/state.bin"
  tar -C "${d}" -czf "${W}/openbao.snap" meta.json state.bin SHA256SUMS SHA256SUMS.sealed
  run upload
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *state.bin* ]]
  cp "${BATS_TEST_TMPDIR}/good.snap" "${W}/openbao.snap"
  STUB_AGE_PLAIN=1 run upload
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"age header"* ]]
  [ -z "$(uploaded)" ]
}

@test "an existing object is never overwritten, and a short upload is an error" {
  job_stubs
  take
  STUB_PUT_CODE=412 run upload
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"never overwritten"* ]]
  [ -z "$(uploaded)" ]
  take
  STUB_SHORT=1 run upload
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"size"* ]]
  run ! grep -qE -- '-X *DELETE|list-type' "${ARGS}" "${BATS_TEST_TMPDIR}/curl-config"
}

@test "without the Secret the job takes nothing off the cluster and fails" {
  job_stubs
  take
  unset S3_ENDPOINT S3_BUCKET S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY AGE_RECIPIENT BUILD_ID
  run upload
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *openbao-snapshot-s3* ]]
  [ -z "$(uploaded)" ]
}

@test "no secret in argv or output" {
  job_stubs
  run take
  [[ "${output}" != *"${SENTINEL}"* ]]
  run upload
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"${SENTINEL}"* ]]
  take
  STUB_PUT_CODE=403 run upload
  [ "${status}" -eq 1 ]
  [[ "${output}" != *"${SENTINEL}"* ]]
  run ! grep -q "${SENTINEL}" "${ARGS}"
}

@test "the snapshot Pod reaches DNS, OpenBao and HTTPS to the outside, and nothing else in the cluster" {
  local p
  p="$(yq -o=json 'select(.kind == "NetworkPolicy")' "${Y}")"
  [ "$(jq -c '.spec.podSelector.matchLabels' <<<"${p}")" = '{"app.kubernetes.io/name":"bao-snapshot"}' ]
  [ "$(jq -c '.spec.policyTypes' <<<"${p}")" = '["Ingress","Egress"]' ]
  [ "$(jq '.spec | has("ingress")' <<<"${p}")" = false ]
  [ "$(jq '.spec.egress | length' <<<"${p}")" = 3 ]
  [ "$(jq -c '.spec.egress[1]' <<<"${p}")" = '{"to":[{"podSelector":{"matchLabels":{"app.kubernetes.io/name":"openbao"}}}],"ports":[{"protocol":"TCP","port":8200}]}' ]
  [ "$(jq -c '.spec.egress[2]' <<<"${p}")" = '{"to":[{"ipBlock":{"cidr":"0.0.0.0/0","except":["10.0.0.0/8","100.64.0.0/10","169.254.0.0/16","172.16.0.0/12","192.168.0.0/16"]}}],"ports":[{"protocol":"TCP","port":443}]}' ]
  [ "$(yq 'select(.kind == "CronJob") | .spec.jobTemplate.spec.template.metadata.labels["app.kubernetes.io/name"]' "${Y}")" = bao-snapshot ]
}

# --- the restore -------------------------------------------------------------------------------------------------------
# restore_stubs: the stand-in OpenBao behind a stub kubectl, a stub s5cmd over STUB_DIR/bucket and a stub age.
restore_stubs() {
  export STUB_BAO_DIR="${BATS_TEST_TMPDIR}/bao" STUB_BAO_CERT_FILE="${BATS_FILE_TMPDIR}/tls.crt" STUB_BAO_KEY_FILE="${BATS_FILE_TMPDIR}/tls.key"
  export STUB_SERVER="${BATS_TEST_DIRNAME}/stubs/openbao/openbao_server.py" STUB_CA="${BATS_FILE_TMPDIR}/tls.crt"
  KUBE="${BATS_TEST_TMPDIR}/kubeconfig"
  mkdir -p "${STUB_BAO_DIR}" "${BATS_TEST_TMPDIR}/bucket/openbao/0a1b2c3d"
  : >"${KUBE}"
  printf 'made-up identity\n' >"${HOME}/.config/orrery/backup-age.key"
  chmod 600 "${HOME}/.config/orrery/backup-age.key"
  printf 'S3_ENDPOINT=https://%s.example.invalid\nS3_BUCKET=made-up-bucket\nS3_ACCESS_KEY_ID=%s-id\nS3_SECRET_ACCESS_KEY=%s-key\n' \
    "${SENTINEL}" "${SENTINEL}" "${SENTINEL}" >"${HOME}/.config/orrery/openbao-restore-s3.env"
  chmod 600 "${HOME}/.config/orrery/openbao-restore-s3.env"
  snapshot_file "${BATS_TEST_TMPDIR}/good.snap"
  put_object 0a1b2c3d 20261201T000000Z
  put_object 0a1b2c3d 20261202T000000Z
  cat >"${BIN}/s5cmd" <<'EOS'
#!/bin/bash
read -r verb a b
printf 's5cmd %s %s\n' "$*" "${verb}" >>"${STUB_ARGS}"
key=${a#s3://made-up-bucket/}
case ${verb} in
  ls) prefix=${key%\*}
    (cd "${STUB_DIR}/bucket" && find "${prefix%/}" -type f 2>/dev/null | sort) | while read -r f; do printf '%s %12s %s\n' "$(date -u -r "${STUB_DIR}/bucket/$f" '+%Y/%m/%d %H:%M:%S')" "$(stat -c %s "${STUB_DIR}/bucket/$f")" "${f#"${prefix}"}"; done ;;
  cp) cp "${STUB_DIR}/bucket/${key}" "${b}" ;;
  *) exit 9 ;;
esac
EOS
  # age: the stub's "encryption" is the header and base64; STUB_AGE_WRONG_KEY refuses as age does
  cat >"${BIN}/age" <<'EOS'
#!/bin/bash
printf 'age %s\n' "$*" >>"${STUB_ARGS}"
[[ -z "${STUB_AGE_WRONG_KEY:-}" ]] || { echo "age: error: no identity matched any of the recipients" >&2; exit 1; }
out=''
while (($#)); do case $1 in -o) out=$2; shift ;; -i) shift ;; -*) ;; *) in=$1 ;; esac; shift; done
tail -n +2 "${in}" | /usr/bin/base64 -d >"${out}"
EOS
  cat >"${BIN}/kubectl" <<'EOS'
#!/bin/bash
printf 'kubectl %s\n' "$*" >>"${STUB_ARGS}"
case " $* " in
  *" config view "*) echo made-up-cluster ;;
  *" get namespace kube-system "*) [[ -z "${STUB_UID_FAILS:-}" ]] || exit 1; echo 9f8e7d6c-made-up-uid ;;
  *" get --raw /readyz "*) echo ok ;;
  *" get configmap openbao-ca "*) cat "${STUB_CA}" ;;
  *" create token bao-admin "*) echo stub.service-account.jwt ;;
  *" port-forward "*) exec python3 -I "${STUB_SERVER}" ;;
  *" exec openbao-"*" bao status "*)
    if [[ -n "${STUB_STATUS_NO_INDEX:-}" ]]; then echo '{"initialized": true, "sealed": false}'; exit 0; fi
    echo '{"initialized": true, "sealed": false, "raft_committed_index": 50, "raft_applied_index": 50}' ;;
  *" delete pod -l app.kubernetes.io/name=openbao,component=server "*) ;;
  *" get pods -l openbao-active=true "*)
    # no replica is active for the first STUB_NO_ACTIVE answers after the restart
    if grep -q ' delete pod -l ' "${STUB_ARGS}" && [[ $(grep -c 'openbao-active=true' "${STUB_ARGS}") -le $(($(sed -n '/ delete pod -l /q;/openbao-active=true/p' "${STUB_ARGS}" | wc -l) + ${STUB_NO_ACTIVE:-0})) ]]; then echo; else echo True; fi ;;
  *" create job "*) ;;
  *" wait "*) [[ -z "${STUB_CHECK_FAILS:-}" ]] ;;
  *" logs job/"*) ;;
  *" delete job "*) ;;
  *) echo "kubectl stub: unexpected: $*" >&2; exit 1 ;;
esac
EOS
  chmod +x "${BIN}/s5cmd" "${BIN}/age" "${BIN}/kubectl"
  stub_path "${BIN}"
}
put_object() {
  local d="${BATS_TEST_TMPDIR}/bucket/openbao/$1"
  mkdir -p "${d}"
  { echo age-encryption.org/v1; base64 "${BATS_TEST_TMPDIR}/good.snap"; } >"${d}/$2.snap.age"
  # the bucket's own time of change: the name's, or the third argument
  touch -d "${3:-${2:0:4}-${2:4:2}-${2:6:2}T${2:9:2}:${2:11:2}:${2:13:2}Z}" "${d}/$2.snap.age"
}
# stamp WHEN: a snapshot name's time, such as "now" or "1 hour"
stamp() { date -u -d "$1" +%Y%m%dT%H%M%SZ; }
teardown() {
  [[ ! -f "${STUB_BAO_DIR:-/nonexistent}/server.pid" ]] || ! grep -q openbao_server "/proc/$(<"${STUB_BAO_DIR}/server.pid")/cmdline" 2>/dev/null ||
    kill "$(<"${STUB_BAO_DIR}/server.pid")" 2>/dev/null || true
}
seed_value() {
  mkdir -p "${STUB_BAO_DIR}/kv/apps/shop/dev/api-key"
  printf '%s' "${SENTINEL}" >"${STUB_BAO_DIR}/kv/apps/shop/dev/api-key/1"
}
restore() { "${RESTORE}" -y restore --kubeconfig-file "${KUBE}" "$@"; }
restored() { [ -e "${STUB_BAO_DIR}/restored" ]; }
# no_plaintext: nothing decrypted or downloaded is left anywhere the run could write.
no_plaintext() { [ -z "$(find "${XDG_RUNTIME_DIR}" "${TMPDIR}" -type f \( -name '*.snap' -o -name '*.snap.age' \))" ] && [ -z "$(ls -A "${XDG_RUNTIME_DIR}")" ]; }

@test "fetch takes the newest copy, decrypts it, prints a summary without content and keeps nothing" {
  restore_stubs
  run "${RESTORE}" fetch
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"0a1b2c3d/20261202T000000Z.snap.age"* ]]
  [[ "${output}" == *"index 42"* ]]
  [[ "${output}" != *"${SENTINEL}"* ]]
  run ! grep -q "${SENTINEL}" "${ARGS}"
  no_plaintext
  run "${RESTORE}" fetch --snapshot-name 20261201T000000Z.snap.age
  [ "${status}" -eq 0 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"20261201T000000Z"* ]]
}

@test "with copies of two clusters fetch asks for --build-id: a new cluster's empty store is never taken for the old one" {
  restore_stubs
  put_object 99999999 20261230T000000Z
  run "${RESTORE}" fetch
  [ "${status}" -eq 2 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *--build-id* && "${output}" == *0a1b2c3d* && "${output}" == *99999999* ]]
  run "${RESTORE}" fetch --build-id 0a1b2c3d
  [ "${status}" -eq 0 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"20261202T000000Z"* ]]
}

@test "a copy without the age header is refused" {
  restore_stubs
  echo plain >"${BATS_TEST_TMPDIR}/bucket/openbao/0a1b2c3d/20261203T000000Z.snap.age"
  run "${RESTORE}" fetch
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"age header"* ]]
  run ! grep -q '^age ' "${ARGS}"
  no_plaintext
}

@test "restore into an empty store puts the snapshot in, never forced, and checks voters and the configuration" {
  restore_stubs
  run restore
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  cmp "${STUB_BAO_DIR}/restored" "${BATS_TEST_TMPDIR}/good.snap"
  grep -qx 'POST sys/storage/raft/snapshot' "${STUB_BAO_DIR}/requests"
  run ! grep -q snapshot-force "${STUB_BAO_DIR}/requests"
  grep -q 'create job .*--from=cronjob/openbao-config-check' "${ARGS}"
  grep -q 'GET sys/storage/raft/configuration' "${STUB_BAO_DIR}/requests"
  grep -q "kubectl --kubeconfig ${KUBE} " "${ARGS}"
  no_plaintext
}

@test "after a restore the three replicas restart together, before the checks" {
  restore_stubs
  run restore
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(grep -c 'delete pod -l app.kubernetes.io/name=openbao,component=server' "${ARGS}")" -eq 1 ]
  awk '/delete pod -l/ { d = 1 } /create job/ { exit !d }' "${ARGS}"
}

@test "the login after the restart waits for an active replica: unsealed is not enough" {
  restore_stubs
  STUB_NO_ACTIVE=2 run restore
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(sed -n '/ delete pod -l /,/create token bao-admin/p' "${ARGS}" | grep -c 'openbao-active=true')" -eq 3 ]
}

@test "restore refuses a store with values, unless --replace names the cluster" {
  restore_stubs
  seed_value
  run restore
  [ "${status}" -eq 2 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"apps/shop/dev/api-key"* && "${output}" == *"--replace made-up-cluster/9f8e7d6c"* ]]
  [[ "${output}" != *"${SENTINEL}"* ]]
  [ ! -e "${STUB_BAO_DIR}/restored" ]
  local name
  for name in another-cluster/9f8e7d6c made-up-cluster made-up-cluster/00000000; do
    run restore --replace "${name}"
    [ "${status}" -eq 2 ] || { echo "${name}: ${status} ${output}"; false; }
    [[ "${output}" == *"made-up-cluster/9f8e7d6c"* ]]
    [ ! -e "${STUB_BAO_DIR}/restored" ]
  done
  STUB_UID_FAILS=1 run restore --replace made-up-cluster/9f8e7d6c
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [ ! -e "${STUB_BAO_DIR}/restored" ]
  run restore --replace made-up-cluster/9f8e7d6c
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"apps/shop/dev/api-key"* ]]
  restored
}

@test "restore asks before it replaces anything, and needs an explicit kubeconfig" {
  restore_stubs
  run "${RESTORE}" restore --kubeconfig-file "${KUBE}" </dev/null
  [ "${status}" -ne 0 ]
  [ ! -e "${STUB_BAO_DIR}/restored" ]
  run "${RESTORE}" -y restore
  [ "${status}" -eq 2 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *--kubeconfig-file* ]]
}

@test "a wrong age key and a wrong unseal key are told" {
  restore_stubs
  STUB_AGE_WRONG_KEY=1 run restore
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"backup-age.key"* ]]
  [ ! -e "${STUB_BAO_DIR}/restored" ]
  STUB_SEAL_MISMATCH=1 run restore
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
  [[ "${output}" == *"another unseal key"* && "${output}" == *"nothing was replaced"* ]]
  [ ! -e "${STUB_BAO_DIR}/restored" ]
  no_plaintext
}

@test "root tokens that came back with the data are revoked" {
  restore_stubs
  export STUB_ROOT_ACCESSOR=1
  run restore
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"root token"* ]]
  grep -qx 'POST auth/token/revoke-accessor' "${STUB_BAO_DIR}/requests"
}

@test "a failed configuration check fails the restore and says so" {
  restore_stubs
  STUB_CHECK_FAILS=1 run restore
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"openbao-config-check"* ]]
}

restarted() { grep -q 'delete pod -l app.kubernetes.io/name=openbao' "${ARGS}"; }

@test "an accepted restore goes on to the restart and the checks when openbao.sh ends non-zero, and still ends non-zero" {
  restore_stubs
  STUB_CLOSE_503=1 run restore
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"NOT revoked"* && "${output}" == *"restored"* ]] || { echo "${output}"; false; }
  restarted
  grep -q 'create job .*--from=cronjob/openbao-config-check' "${ARGS}"
}

@test "the restart waits until OpenBao no longer knows the token of before the restore" {
  restore_stubs
  STUB_OLD_LOOKUPS=3 ORRERY_OPENBAO_RESTORE_WAIT_SECONDS=30 run restore
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  # one lookup before the restore, three that still know the token, the 403 and the close of openbao.sh
  [ "$(sed -n '/sys\/storage\/raft\/snapshot/,/auth\/token\/revoke-self/p' "${STUB_BAO_DIR}/requests" | grep -c 'GET auth/token/lookup-self')" -eq 4 ] || { cat "${STUB_BAO_DIR}/requests"; false; }
  restarted
}

@test "a restore that OpenBao took but never shows is not believed and nothing restarts" {
  restore_stubs
  STUB_OLD_LOOKUPS=always ORRERY_OPENBAO_RESTORE_WAIT_SECONDS=3 run restore
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"still knows"* ]] || { echo "${output}"; false; }
  run ! restarted
  no_plaintext
}

@test "no answer to the restore: the token of before tells whether it happened" {
  restore_stubs
  STUB_DROP='POST sys/storage/raft/snapshot' run restore
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  restarted
}

@test "a replica that does not give its Raft index is not caught up, and nothing restarts" {
  restore_stubs
  STUB_STATUS_NO_INDEX=1 ORRERY_OPENBAO_RESTORE_WAIT_SECONDS=3 run restore
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  run ! restarted
}

@test "a listing that cannot be read is never an empty store" {
  restore_stubs
  seed_value
  local how
  for how in 'STUB_FAIL=GET apps/metadata' 'STUB_DROP=GET apps/metadata' 'STUB_GARBLE=GET apps/metadata' \
    'STUB_GARBLE=GET apps/metadata/shop' 'STUB_GARBLE=GET sys/mounts' 'STUB_FAIL=GET sys/mounts'; do
    run env "${how}" "${RESTORE}" -y restore --kubeconfig-file "${KUBE}" --replace made-up-cluster/9f8e7d6c
    [ "${status}" -eq 1 ] || { echo "${how}: ${status} ${output}"; false; }
    [ ! -e "${STUB_BAO_DIR}/restored" ] || { echo "${how}: restored"; false; }
  done
  # 404 is empty only at a mount's root
  STUB_FAIL='GET apps/metadata/shop' STUB_FAIL_STATUS=404 run restore --replace made-up-cluster/9f8e7d6c
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [ ! -e "${STUB_BAO_DIR}/restored" ]
}

@test "a store without sys/, apps/ or platform/ in its mounts is refused without --replace, and said why" {
  restore_stubs
  local mount
  for mount in sys/ apps/ platform/; do
    STUB_MOUNTS_WITHOUT="${mount}" run restore
    [ "${status}" -eq 2 ] || { echo "${mount}: ${status} ${output}"; false; }
    [[ "${output}" == *"no mount ${mount}"* ]] || { echo "${output}"; false; }
    [ ! -e "${STUB_BAO_DIR}/restored" ]
  done
  STUB_MOUNTS_WITHOUT=apps/ run restore --replace made-up-cluster/9f8e7d6c
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "names with #, ?, % and a space are listed, and the store is not taken for empty" {
  restore_stubs
  mkdir -p "${STUB_BAO_DIR}/kv/apps/a#b ?%c/d #?% e"
  echo x >"${STUB_BAO_DIR}/kv/apps/a#b ?%c/d #?% e/1"
  run restore
  [ "${status}" -eq 2 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *'apps/a#b ?%c/d #?% e'* ]] || { echo "${output}"; false; }
}

@test "a token that cannot be looked at stops the root-token check; the server's invalid accessor is skipped" {
  restore_stubs
  local how
  for how in 'STUB_FAIL=POST auth/token/lookup-accessor' 'STUB_DROP=POST auth/token/lookup-accessor' \
    'STUB_GARBLE=POST auth/token/lookup-accessor' 'STUB_FAIL=GET auth/token/accessors' 'STUB_DROP=GET auth/token/accessors' \
    'STUB_GARBLE=GET auth/token/accessors'; do
    run env "${how}" "${RESTORE}" -y restore --kubeconfig-file "${KUBE}"
    [ "${status}" -eq 1 ] || { echo "${how}: ${status} ${output}"; false; }
    [[ "${output}" != *"no root token"* ]] || { echo "${how}: ${output}"; false; }
  done
  STUB_GARBLE='GET auth/token/accessors' STUB_GARBLE_BODY='{"data":{"keys":[]}}' run restore
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  STUB_ENDED_ACCESSOR=1 run restore
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "a copy named in the future is refused" {
  restore_stubs
  put_object 0a1b2c3d "$(stamp '1 hour')"
  run "${RESTORE}" fetch
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"in the future"* ]]
  run "${RESTORE}" fetch --snapshot-name 20261202T000000Z.snap.age
  [ "${status}" -eq 0 ] || { echo "${status} ${output}"; false; }
}

@test "the question shows the bucket's time, and an old or renamed copy is warned about" {
  restore_stubs
  local fresh
  fresh="$(stamp '1 minute ago')"
  put_object 0a1b2c3d "${fresh}"
  run restore
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"the bucket's time"* && "${output}" != *"hours old"* && "${output}" != *"differ"* ]] || { echo "${output}"; false; }
  touch -d '3 hours ago' "${BATS_TEST_TMPDIR}/bucket/openbao/0a1b2c3d/${fresh}.snap.age"
  run "${RESTORE}" fetch
  [[ "${output}" == *"differ"* ]] || { echo "${output}"; false; }
  rm "${BATS_TEST_TMPDIR}/bucket/openbao/0a1b2c3d/${fresh}.snap.age"
  run "${RESTORE}" fetch
  [[ "${output}" == *"hours old"* ]] || { echo "${output}"; false; }
}

@test "the plaintext is gone after success, failure and INT" {
  restore_stubs
  run restore
  [ "${status}" -eq 0 ] || { echo "${status} ${output}"; false; }
  no_plaintext
  STUB_SEAL_MISMATCH=1 run restore
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  no_plaintext
  local pair pid i rc
  for pair in INT:130 TERM:143 HUP:129; do
    rm -f "${STUB_BAO_DIR}/paused"
    STUB_PAUSE='POST sys/storage/raft/snapshot' STUB_PAUSE_SECONDS=3 setsid env --default-signal=INT,TERM,HUP "${RESTORE}" -y restore --kubeconfig-file "${KUBE}" >"${BATS_TEST_TMPDIR}/out" 2>&1 &
    pid=$!
    for ((i = 0; i < 100; i++)); do [[ -e "${STUB_BAO_DIR}/paused" ]] && break; sleep 0.1; done
    [[ -e "${STUB_BAO_DIR}/paused" && "${pid}" -gt 1 ]] || { cat "${BATS_TEST_TMPDIR}/out"; false; }
    [ -n "$(find "${XDG_RUNTIME_DIR}" -name '*.snap')" ]
    kill -"${pair%:*}" -- "-${pid}"
    rc=0
    wait "${pid}" || rc=$?
    [ "${rc}" -eq "${pair#*:}" ] || { echo "${pair}: ${rc}"; cat "${BATS_TEST_TMPDIR}/out"; false; }
    # no copy, encrypted or not, and no answer with a token at the moment the run ends. The rest of the private directory (a log, the
    # public CA) may still be on its way out: once on GitHub, the removal was seen halfway
    [ -z "$(find "${XDG_RUNTIME_DIR}" "${TMPDIR}" -type f \( -name '*.snap' -o -name '*.snap.age' -o -name answer \))" ] || { echo "${pair}: left $(find "${XDG_RUNTIME_DIR}")"; false; }
    for ((i = 0; i < 50; i++)); do no_plaintext && break; sleep 0.1; done
    no_plaintext || { echo "${pair}: left after 5 s: $(find "${XDG_RUNTIME_DIR}")"; cat "${BATS_TEST_TMPDIR}/out"; false; }
  done
}
