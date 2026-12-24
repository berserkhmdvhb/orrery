#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# scripts/openbao-rehearsal.sh with the real openbao.sh, openbao-key.sh and openbao-restore.sh, the stand-in OpenBao of
# tests/openbao-cli.bats, and stub docker, kind, kubectl, helm, s5cmd, age and free: no cluster, no network.

load lib/stub-path

SENTINEL='SENTINEL-secret-9c1e'

setup_file() {
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=stub -addext subjectAltName=IP:127.0.0.1 \
    -keyout "${BATS_FILE_TMPDIR}/tls.key" -out "${BATS_FILE_TMPDIR}/tls.crt" 2>/dev/null
}

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  S="${ROOT}/scripts/openbao-rehearsal.sh"
  export PATH="${PATH}:${ROOT}/.tools/bin"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_ENV ORRERY_YES ORRERY_RUN_ID ORRERY_MAKE_TARGET ORRERY_KUBECONFIG_FILE KUBECONFIG BAO_TOKEN
  export HOME="${BATS_TEST_TMPDIR}/home" TMPDIR="${BATS_TEST_TMPDIR}/tmp" XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run" ORRERY_BANNER=off
  export ORRERY_OPENBAO_RESTORE_WAIT_SECONDS=30
  BIN="${BATS_TEST_TMPDIR}/bin" ARGS="${BATS_TEST_TMPDIR}/args"
  CONF="${HOME}/.config/orrery" HASH="${HOME}/.local/state/orrery/local/openbao-canary.sha256"
  mkdir -p "${CONF}/local" "${HOME}/.local/state/orrery/local" "${TMPDIR}" "${XDG_RUNTIME_DIR}" "${BIN}"
  chmod 700 "${XDG_RUNTIME_DIR}"
  : >"${ARGS}"
  export STUB_ARGS="${ARGS}" STUB_DIR="${BATS_TEST_TMPDIR}"
  export STUB_BAO_DIR="${BATS_TEST_TMPDIR}/bao" STUB_BAO_CERT_FILE="${BATS_FILE_TMPDIR}/tls.crt" STUB_BAO_KEY_FILE="${BATS_FILE_TMPDIR}/tls.key"
  export STUB_SERVER="${BATS_TEST_DIRNAME}/stubs/openbao/openbao_server.py" STUB_CA="${BATS_FILE_TMPDIR}/tls.crt"
  export STUB_RESTORE_KV="${BATS_TEST_TMPDIR}/restore-kv"
  mkdir -p "${STUB_BAO_DIR}"
  files
  stubs
  stub_path "${BIN}"
}

# files: the four the run needs, and a bucket with one snapshot. The canary of the snapshot's time is the sentinel.
files() {
  local d="${BATS_TEST_TMPDIR}/parts" bucket="${BATS_TEST_TMPDIR}/bucket/openbao/0a1b2c3d" key
  key="$(head -c 32 /dev/urandom | base64 -w0)"
  printf 'made-up identity\n' >"${CONF}/backup-age.key"
  printf 'age-encryption.org/v1\n%s\n' "$(printf '%s' "${key}" | base64 -d | base64 -w0)" >"${CONF}/local/openbao-unseal.key.age"
  printf 'S3_ENDPOINT=https://%s.example.invalid\nS3_BUCKET=made-up-bucket\nS3_ACCESS_KEY_ID=%s-id\nS3_SECRET_ACCESS_KEY=%s-key\n' \
    "${SENTINEL}" "${SENTINEL}" "${SENTINEL}" >"${CONF}/openbao-restore-s3.env"
  printf '%s' "${SENTINEL}" | sha256sum | cut -d' ' -f1 >"${HASH}"
  chmod 600 "${CONF}/backup-age.key" "${CONF}/local/openbao-unseal.key.age" "${CONF}/openbao-restore-s3.env" "${HASH}"
  mkdir -p "${d}" "${bucket}" "${STUB_RESTORE_KV}/platform/rehearsal/canary"
  printf '{"Version":1,"Index":42,"Term":3}\n' >"${d}/meta.json"
  head -c 2000 /dev/urandom >"${d}/state.bin"
  (cd "${d}" && sha256sum meta.json state.bin >SHA256SUMS && echo sealed >SHA256SUMS.sealed && tar -czf "${BATS_TEST_TMPDIR}/good.snap" meta.json state.bin SHA256SUMS SHA256SUMS.sealed)
  { echo age-encryption.org/v1; base64 "${BATS_TEST_TMPDIR}/good.snap"; } >"${bucket}/20261201T000000Z.snap.age"
  touch -d 2026-12-01T00:00:00Z "${bucket}/20261201T000000Z.snap.age"
  printf '%s' "${SENTINEL}" >"${STUB_RESTORE_KV}/platform/rehearsal/canary/1"
}

# STUB_CLUSTERS: what `kind get clusters` lists. STUB_AVAILABLE: free's available bytes. STUB_FAIL_KUBECTL / STUB_FAIL_HELM: the call
# holding this text fails. STUB_CLUSTERS_LATER: listed from the second call on. STUB_FAIL_DELETES: so many first deletions fail.
# STUB_PAUSE_DELETE: the first deletion makes the marker, takes this many seconds and fails. STUB_PAUSE_HELM: helm makes the marker and takes this many seconds.
stubs() {
  cat >"${BIN}/kind" <<'EOS'
#!/bin/bash
printf 'kind %s\n' "$*" >>"${STUB_ARGS}"
if [[ "$*" == "get clusters" ]]; then
  printf '%s\n' ${STUB_CLUSTERS:-}
  [[ "$(grep -c '^kind get clusters' "${STUB_ARGS}")" -lt 2 ]] || printf '%s\n' ${STUB_CLUSTERS_LATER:-}
fi
if [[ "$1 $2" == "delete cluster" ]]; then
  n=$(grep -c '^kind delete cluster' "${STUB_ARGS}")
  if [[ -n "${STUB_PAUSE_DELETE:-}" && "${n}" -eq 1 ]]; then : >"${STUB_DIR}/marker"; /usr/bin/sleep "${STUB_PAUSE_DELETE}"; exit 1; fi
  [[ "${n}" -gt "${STUB_FAIL_DELETES:-0}" ]] || { echo "stub: not deleted" >&2; exit 1; }
fi
[[ "$1 $2" != "create cluster" ]] || : >"$6"
EOS
  cat >"${BIN}/docker" <<'EOS'
#!/bin/bash
printf 'docker %s\n' "$*" >>"${STUB_ARGS}"
EOS
  cat >"${BIN}/free" <<'EOS'
#!/bin/bash
printf '       total used free shared buff available\nMem: 1 1 1 1 1 %s\n' "${STUB_AVAILABLE:-8589934592}"
EOS
  cat >"${BIN}/helm" <<'EOS'
#!/bin/bash
printf 'helm %s\n' "$*" >>"${STUB_ARGS}"
if [[ -n "${STUB_PAUSE_HELM:-}" ]]; then : >"${STUB_DIR}/marker"; /usr/bin/sleep "${STUB_PAUSE_HELM}"; fi
[[ -z "${STUB_FAIL_HELM:-}" ]]
EOS
  cat >"${BIN}/s5cmd" <<'EOS'
#!/bin/bash
read -r verb a b
printf 's5cmd %s\n' "${verb}" >>"${STUB_ARGS}"
[[ -z "${STUB_FAIL_S3:-}" ]] || { echo "ERROR refused" >&2; exit 1; }
key=${a#s3://made-up-bucket/}
case ${verb} in
  ls) prefix=${key%\*}
    (cd "${STUB_DIR}/bucket" && find "${prefix%/}" -type f | sort) | while read -r f; do printf '%s %12s %s\n' "$(date -u -r "${STUB_DIR}/bucket/$f" '+%Y/%m/%d %H:%M:%S')" "$(stat -c %s "${STUB_DIR}/bucket/$f")" "${f#"${prefix}"}"; done ;;
  cp) cp "${STUB_DIR}/bucket/${key}" "${b}" ;;
  *) exit 9 ;;
esac
EOS
  cat >"${BIN}/age" <<'EOS'
#!/bin/bash
printf 'age %s\n' "$*" >>"${STUB_ARGS}"
out='' in=''
while (($#)); do case $1 in -o) out=$2; shift ;; -i) shift ;; -*) ;; *) in=$1 ;; esac; shift; done
if [[ -n "${out}" ]]; then tail -n +2 "${in}" | /usr/bin/base64 -d >"${out}"; else tail -n +2 "${in}" | /usr/bin/base64 -d; fi
EOS
  cat >"${BIN}/kubectl" <<'EOS'
#!/bin/bash
all="$*"
printf 'kubectl %s\n' "${all//$'\n'/ }" >>"${STUB_ARGS}"
if [[ -n "${STUB_FAIL_KUBECTL:-}" && "${all}" == *"${STUB_FAIL_KUBECTL}"* ]]; then echo "stub: refused to work" >&2; exit 1; fi
case " ${all} " in
  *" config view "*) echo kind-openbao-rehearsal ;;
  *" get namespace kube-system "*) echo 9f8e7d6c-made-up-uid ;;
  *" get --raw /readyz "*) echo ok ;;
  *" get secret openbao-unseal "*) ;;
  *" get configmap openbao-ca "*) cat "${STUB_CA}" ;;
  *" create token bao-admin "*) echo stub.service-account.jwt ;;
  *" port-forward "*) exec python3 -I "${STUB_SERVER}" ;;
  *" bao status "*) echo '{"initialized": true, "sealed": false, "raft_committed_index": 50, "raft_applied_index": 50}' ;;
  *" get pods -l openbao-active=true "*) echo True ;;
  *" apply "*) { cat; echo ---; } >>"${STUB_DIR}/applied" ;;
  *" create -f - "*) cat >/dev/null ;;
  *" create secret "* | *" create configmap "* | *" create job "* | *" delete pod "* | *" wait "* | *" logs job/"* | *" delete job "*) ;;
  *) echo "kubectl stub: unexpected: $*" >&2; exit 1 ;;
esac
EOS
  chmod +x "${BIN}"/*
}

teardown() {
  [[ ! -f "${STUB_BAO_DIR:-/nonexistent}/server.pid" ]] || ! grep -q openbao_server "/proc/$(<"${STUB_BAO_DIR}/server.pid")/cmdline" 2>/dev/null ||
    kill "$(<"${STUB_BAO_DIR}/server.pid")" 2>/dev/null || true
}

rehearse() { "${S}" -y run "$@"; }
made() { grep -q '^kind create cluster --name openbao-rehearsal ' "${ARGS}"; }
deleted() { grep -q '^kind delete cluster --name openbao-rehearsal ' "${ARGS}"; }
# nothing_left: no private directory, no download, no kubeconfig of a run.
nothing_left() { [ -z "$(ls -A "${XDG_RUNTIME_DIR}")" ]; }
no_secret() {
  [[ "${output}" != *"${SENTINEL}"* ]] || { echo "in the output"; false; }
  run ! grep -rq "${SENTINEL}" "${ARGS}"
}

@test "run restores into a new kind cluster, compares the canary, deletes the cluster and prints the line for the record" {
  run rehearse
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"came back"* && "${output}" == *"deleted the cluster openbao-rehearsal"* && "${output}" == *"steps:"* ]]
  [[ "${output}" =~ openbao\ rehearsal\ [0-9-]{10}:\ snapshot\ 0a1b2c3d/20261201T000000Z\.snap\.age\ restored,\ canary\ equal,\ [0-9]+\ s ]]
  made && deleted && nothing_left
  cmp "${STUB_BAO_DIR}/restored" "${BATS_TEST_TMPDIR}/good.snap"
  no_secret
  # never the environment's kubeconfig or ~/.kube
  run ! grep -qE "(\.local/state/orrery/local/kubeconfig|\.kube/config)" "${ARGS}"
  grep '^kubectl ' "${ARGS}" >"${BATS_TEST_TMPDIR}/kubectl-calls"
  run ! grep -qv -- "--kubeconfig ${XDG_RUNTIME_DIR}/" "${BATS_TEST_TMPDIR}/kubectl-calls"
}

@test "every CronJob is applied suspended, and nothing of cert-manager, Cilium or Prometheus is" {
  run rehearse
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  local a="${BATS_TEST_TMPDIR}/applied"
  [ "$(yq 'select(.kind == "CronJob" and .metadata.name == "openbao-snapshot") | .spec.suspend' "${a}")" = true ]
  [ -z "$(yq 'select(.kind == "CronJob" and .spec.suspend != true) | .metadata.name' "${a}")" ]
  [ -z "$(yq 'select(.kind == "Certificate" or .kind == "CiliumNetworkPolicy" or .kind == "ServiceMonitor") | .kind' "${a}")" ]
  [ "$(yq 'select(.metadata.name == "rehearsal-apiserver") | .kind' "${a}")" = NetworkPolicy ]
  run ! grep -q openbao-snapshot-s3 "${ARGS}"
  grep -q "^helm .*--version $(awk '/chart: openbao$/ { f = 1 } f && /targetRevision:/ { print $2; exit }' "${ROOT}/gitops/apps/templates/openbao.yaml") " "${ARGS}"
}

@test "a missing file or one that others can read is named and nothing is made" {
  local f
  for f in "${CONF}/backup-age.key" "${CONF}/local/openbao-unseal.key.age" "${CONF}/openbao-restore-s3.env" "${HASH}"; do
    chmod 644 "${f}"
    run rehearse
    [ "${status}" -eq 2 ] || { echo "${f}: ${status} ${output}"; false; }
    [[ "${output}" == *"${f##*/}"* ]] || { echo "${output}"; false; }
    mv "${f}" "${f}.away"
    run rehearse
    [ "${status}" -eq 2 ] && [[ "${output}" == *"${f##*/}"*"missing"* ]] || { echo "${f}: ${status} ${output}"; false; }
    mv "${f}.away" "${f}"
    chmod 600 "${f}"
    no_secret
  done
  run ! grep -q '^kind ' "${ARGS}"
}

@test "an existing cluster, too little memory or a snapshot that cannot be fetched refuse before anything is made" {
  STUB_CLUSTERS='lab openbao-rehearsal' run rehearse
  [ "${status}" -eq 2 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"exists already"* ]]
  STUB_AVAILABLE=3000000000 run rehearse
  [ "${status}" -eq 2 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"memory"* ]]
  STUB_FAIL_S3=1 run rehearse
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"nothing was made"* ]]
  run "${S}" run </dev/null
  [ "${status}" -eq 2 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"0a1b2c3d/20261201T000000Z.snap.age"*"openbao-rehearsal"* ]] || { echo "${output}"; false; }
  run "${S}" run --nonsense
  [ "${status}" -eq 2 ]
  run env CI=true "${S}" -y run
  [ "${status}" -eq 2 ]
  run ! grep -qE '^kind (create|delete)' "${ARGS}"
  nothing_left
}

@test "a canary with another SHA-256 fails the run, and the cluster is deleted" {
  printf 'another' >"${STUB_RESTORE_KV}/platform/rehearsal/canary/1"
  run rehearse
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"another SHA-256"* && "${output}" != *"canary equal"* ]]
  deleted && nothing_left
  no_secret
}

@test "a store without the canary fails the run" {
  rm -r "${STUB_RESTORE_KV}/platform"
  run rehearse
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"cannot read platform/rehearsal/canary"* ]]
  deleted && nothing_left
}

@test "after a failed step the cluster and the private directory are deleted" {
  local how
  for how in STUB_FAIL_HELM=1 'STUB_FAIL_KUBECTL=create secret' 'STUB_FAIL_KUBECTL=job/openbao-config'; do
    : >"${ARGS}"
    run env "${how}" "${S}" -y run
    [ "${status}" -ne 0 ] || { echo "${how}: ${output}"; false; }
    made && deleted && nothing_left || { echo "${how}: ${output}"; false; }
    [[ "${output}" == *"deleted the cluster openbao-rehearsal"* ]]
  done
}

@test "INT and TERM delete the cluster and the private directory" {
  local pair pid i rc
  for pair in INT:130 TERM:143; do
    rm -f "${BATS_TEST_TMPDIR}/marker"
    : >"${ARGS}"
    STUB_PAUSE_HELM=2 setsid env --default-signal=INT,TERM "${S}" -y run >"${BATS_TEST_TMPDIR}/out" 2>&1 &
    pid=$!
    for ((i = 0; i < 100; i++)); do [[ -e "${BATS_TEST_TMPDIR}/marker" ]] && break; sleep 0.1; done
    [[ -e "${BATS_TEST_TMPDIR}/marker" && "${pid}" -gt 1 ]] || { cat "${BATS_TEST_TMPDIR}/out"; false; }
    kill -"${pair%:*}" -- "-${pid}"
    rc=0
    wait "${pid}" || rc=$?
    [ "${rc}" -eq "${pair#*:}" ] || { echo "${pair}: ${rc}"; cat "${BATS_TEST_TMPDIR}/out"; false; }
    deleted && nothing_left || { echo "${pair}"; cat "${BATS_TEST_TMPDIR}/out"; false; }
  done
}

@test "INT during the last deletion: the cluster is deleted by the second try" {
  local pid i rc=0
  STUB_PAUSE_DELETE=2 setsid env --default-signal=INT "${S}" -y run >"${BATS_TEST_TMPDIR}/out" 2>&1 &
  pid=$!
  for ((i = 0; i < 300; i++)); do [[ -e "${BATS_TEST_TMPDIR}/marker" ]] && break; sleep 0.1; done
  [[ -e "${BATS_TEST_TMPDIR}/marker" && "${pid}" -gt 1 ]] || { cat "${BATS_TEST_TMPDIR}/out"; false; }
  kill -INT -- "-${pid}"
  wait "${pid}" || rc=$?
  [ "${rc}" -eq 130 ] || { echo "${rc}"; cat "${BATS_TEST_TMPDIR}/out"; false; }
  [ "$(grep -c '^kind delete cluster' "${ARGS}")" -eq 2 ]
  grep -q "deleted the cluster openbao-rehearsal" "${BATS_TEST_TMPDIR}/out"
  nothing_left
}

@test "a cluster that cannot be deleted is named and fails the run, after the line for the record" {
  STUB_FAIL_DELETES=9 run rehearse
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"canary equal"* && "${output}" == *"was not deleted"*"kind delete cluster --name openbao-rehearsal"* ]]
  [[ "${output}" != *"deleted the cluster openbao-rehearsal and"* ]]
}

@test "a cluster of that name that another run made is never deleted" {
  # made while the question waited
  STUB_CLUSTERS_LATER=openbao-rehearsal run rehearse
  [ "${status}" -eq 2 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"exists already"* ]]
  # a rehearsal of another environment holds the shared lock
  : >"${ARGS}"
  run flock "${HOME}/.local/state/orrery/openbao-rehearsal.lock" "${S}" -y run
  [ "${status}" -eq 2 ] || { echo "${status} ${output}"; false; }
  [[ "${output}" == *"another rehearsal is running"* ]]
  run ! grep -qE '^kind (create|delete)' "${ARGS}"
}

@test "--keep leaves the cluster and its kubeconfig and says how to delete it" {
  run rehearse --keep
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"kind delete cluster --name openbao-rehearsal"* ]]
  made
  run ! deleted
  [ -n "$(find "${XDG_RUNTIME_DIR}" -name kubeconfig)" ]
}

@test "canary writes a random value, keeps only its SHA-256 with mode 600, and shows it nowhere" {
  rm "${HASH}"
  run "${S}" canary
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  local value="${STUB_BAO_DIR}/kv/platform/rehearsal/canary/1"
  [ "$(wc -c <"${value}")" -eq 44 ]
  [ "$(<"${HASH}")" = "$(sha256sum <"${value}" | cut -d' ' -f1)" ]
  [ "$(stat -c %a "${HASH}")" = 600 ]
  [[ "${output}" != *"$(<"${value}")"* ]]
  run ! grep -qF "$(<"${value}")" "${ARGS}" "${HASH}"
}

@test "canary asks before it replaces a value" {
  local v="${STUB_BAO_DIR}/kv/platform/rehearsal/canary" before
  "${S}" canary
  before="$(<"${HASH}")"
  run "${S}" canary </dev/null
  [ "${status}" -eq 2 ] || { echo "${status} ${output}"; false; }
  [ ! -e "${v}/2" ]
  [ "$(<"${HASH}")" = "${before}" ]
  run "${S}" -y canary
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(<"${HASH}")" = "$(sha256sum <"${v}/2" | cut -d' ' -f1)" ]
}

@test "a canary that OpenBao does not take leaves the kept SHA-256 as it was" {
  local before
  before="$(<"${HASH}")"
  STUB_FAIL='POST platform/data' run "${S}" canary
  [ "${status}" -eq 1 ] || { echo "${status} ${output}"; false; }
  [ "$(<"${HASH}")" = "${before}" ]
}
