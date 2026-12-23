#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# scripts/openbao-trial.sh with stub kind, kubectl, helm and curl: no cluster, no network. A test only signals a process it started itself.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  S="${ROOT}/scripts/openbao-trial.sh"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN ORRERY_YES ORRERY_ENV ORRERY_BANNER_SHOWN ORRERY_RUN_ID ORRERY_MAKE_TARGET
  export HOME="${BATS_TEST_TMPDIR}/home" XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run" TMPDIR="${BATS_TEST_TMPDIR}/tmp" ORRERY_BANNER=off
  export STUB_STORE="${BATS_TEST_TMPDIR}/store"
  CALLS="${BATS_TEST_TMPDIR}/calls"
  M="${BATS_TEST_TMPDIR}/marker"
  mkdir -p "${HOME}" "${XDG_RUNTIME_DIR}" "${TMPDIR}" "${STUB_STORE}" "${BATS_TEST_TMPDIR}/bin"
  chmod 700 "${XDG_RUNTIME_DIR}"
  : >"${CALLS}"
  stubs
  stub_path "${BATS_TEST_TMPDIR}/bin" "${BATS_TEST_DIRNAME}/stubs/nosleep"
}

# stubs: kind, kubectl (a store that answers like a healthy one), helm and curl. STUB_CLUSTERS: what `kind get clusters` lists.
# STUB_FAIL: a kubectl call that holds this text fails. STUB_PAUSE: a kubectl call that holds this text makes the marker and takes 1 s.
stubs() {
  cat >"${BATS_TEST_TMPDIR}/bin/kind" <<'EOS'
#!/bin/bash
printf 'kind %s\n' "$*" >>"${BATS_TEST_TMPDIR}/calls"
[[ "$*" != "get clusters" ]] || printf '%s\n' ${STUB_CLUSTERS:-}
EOS
  printf '#!/bin/bash\nprintf "helm %%s\\n" "$*" >>"${BATS_TEST_TMPDIR}/calls"\n' >"${BATS_TEST_TMPDIR}/bin/helm"
  printf '#!/bin/bash\nprintf "curl %%s\\n" "$*" >>"${BATS_TEST_TMPDIR}/calls"\nprintf 200\n' >"${BATS_TEST_TMPDIR}/bin/curl"
  cat >"${BATS_TEST_TMPDIR}/bin/kubectl" <<'EOS'
#!/bin/bash
all="$*"
printf 'kubectl %s\n' "${all//$'\n'/ }" >>"${BATS_TEST_TMPDIR}/calls"
if [[ -n "${STUB_PAUSE:-}" && "${all}" == *"${STUB_PAUSE}"* ]]; then
  : >"${BATS_TEST_TMPDIR}/marker"
  /usr/bin/sleep 1
fi
if [[ -n "${STUB_FAIL:-}" && "${all}" == *"${STUB_FAIL}"* ]]; then
  echo "stub: refused to work" >&2
  exit 1
fi
ns=default prev=''
for a in "$@"; do [[ "${prev}" != -n ]] || ns=$a; prev=$a; done
refused() { echo "Code: 403. permission denied" >&2; exit 2; }
value() { cat "${STUB_STORE}/apps_$1_dev_db-password"; }
case "${all}" in
  *"exec audit-full"*) printf 'blocked=%s\nsealed=false\n' error ;;
  *"exec audit-pipe"*) printf 'blocked=%s\nsealed=false\n' "${STUB_PIPE:-hang}" ;;
  *"create token"*) echo s.STUBTOKEN ;;
  *"auth/kubernetes/login"*) cat >/dev/null; printf 's.STUB-%s' "${@: -1}" ;;
  *"exec bao"*)
    read -r token
    while [[ "$1" != *"exec bao"* ]]; do shift; done
    shift 2
    b="$*"
    if [[ "${token}" == s.STUB-config ]]; then
      case "${b}" in
        "policy write app-"* | "write auth/kubernetes/role/app-cfg bound_service_account_names=external-secrets "*) cat >/dev/null 2>&1 ;;
        *) [[ -n "${STUB_CONFIG_ALLOWS:-}" && "${b}" == *"${STUB_CONFIG_ALLOWS}"* ]] || refused ;;
      esac
      exit 0
    fi
    case "${b}" in
      "kv put "*) cat >"${STUB_STORE}/${3//\//_}" ;;
      "kv get "*) cat "${STUB_STORE}/${4//\//_}" ;;
      *"sys/rotate/recovery/init"*) echo '{"data":{"keys":["STUBRECOVERYKEY"]}}' ;;
      "operator raft snapshot restore"*) [[ "${ns}" != other ]] || refused ;;
      "policy write "*) cat >/dev/null ;;
    esac
    ;;
  *"bao status -format=json"*) echo '{"initialized":true,"sealed":false,"cluster_id":"c1"}' ;;
  *"bao status"*) echo "HA Mode    active" ;;
  *"get pods -l component=server"*) printf 'openbao-%s   1/1   Running\n' 0 1 2 ;;
  *"logs openbao-"*) echo '{"type":"response"}'; [[ -z "${STUB_LEAK_LOG:-}" ]] || echo "Root Token: s.STUBLEAK" ;;
  *"get secrets -o name"*) printf 'secret/openbao-unseal\nsecret/sh.helm.release.v1.openbao.v1\n' ;;
  *"-- cat /tmp/trial.snap"*) echo snapshot-bytes ;;
  *"get pod openbao-0"*) echo quay.io/openbao/openbao:stub ;;
  *"get pod probe"*) echo Succeeded ;;
  *"logs probe"*) if [[ "${ns}" == eso ]]; then echo reached; else echo blocked; fi ;;
  *"port-forward"*) echo "Forwarding from 127.0.0.1:40001 -> 8200"; exec /usr/bin/sleep 20 ;;
  *"get externalsecret own"*) printf SecretSynced ;;
  *"get externalsecret"*) printf SecretSyncedError ;;
  *"get secret own"*) if [[ "${ns}" == shop-dev ]]; then value shop | base64 -w0; else value pay | base64 -w0; fi ;;
  *"-i openbao-0 -- sh -c cat >"* | *"apply -f -"*) cat >/dev/null ;;
esac
EOS
  chmod +x "${BATS_TEST_TMPDIR}"/bin/*
}

deleted() { grep -c "^kind delete cluster --name $1 " "${CALLS}" || true; }
created() { grep -c "^kind create cluster --name $1 " "${CALLS}" || true; }

@test "-h exits 0 and names every check" {
  run "${S}" -h
  [ "${status}" -eq 0 ]
  for c in first-start recovery-keys restart-all snapshot config-job external-secrets port-forward audit-blocked; do
    [[ "${output}" == *"  ${c} "* ]] || { echo "no ${c}"; false; }
  done
}

@test "an unknown check is exit 2 and nothing is called" {
  run --separate-stderr "${S}" snapshots
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"unknown check: snapshots"* ]]
  [ ! -s "${CALLS}" ]
}

@test "an existing cluster of either name is refused with exit 2: nothing is created or deleted" {
  local c
  for c in openbao-trial openbao-trial-restore; do
    : >"${CALLS}"
    STUB_CLUSTERS="lab ${c}" run --separate-stderr "${S}"
    [ "${status}" -eq 2 ]
    [[ "${stderr}" == *"a kind cluster named ${c} exists already; nothing was touched"* ]]
    [ "$(cat "${CALLS}")" = "kind get clusters" ]
  done
}

@test "all checks: one ✓ line each, both clusters made and deleted, the trial's own kubeconfig on every call" {
  run --separate-stderr "${S}"
  [ "${status}" -eq 0 ] || { echo "${stderr}"; false; }
  for c in first-start recovery-keys restart-all snapshot config-job external-secrets port-forward audit-blocked; do
    [ "$(grep -cx "✓ ${c}" <<<"${stderr}")" -eq 1 ] || { echo "no line for ${c}: ${stderr}"; false; }
  done
  for c in openbao-trial openbao-trial-restore; do
    [ "$(created "${c}")" -eq 1 ]
    [ "$(deleted "${c}")" -eq 1 ]
  done
  [ -z "$(grep -E '^(kubectl|helm) ' "${CALLS}" | grep -v -- "--kubeconfig ${XDG_RUNTIME_DIR}/" || true)" ]
  grep -q -- '--version 0.30.9 ' "${CALLS}"
  grep -q -- '--version 2.15.0 ' "${CALLS}"
  [ -z "$(ls -A "${XDG_RUNTIME_DIR}")" ]
}

@test "named checks run with first-start only, and no second cluster without snapshot" {
  run --separate-stderr "${S}" recovery-keys
  [ "${status}" -eq 0 ] || { echo "${stderr}"; false; }
  [[ "${stderr}" == *"✓ first-start"* && "${stderr}" == *"✓ recovery-keys"* && "${stderr}" != *"config-job"* ]]
  [ "$(created openbao-trial-restore)" -eq 0 ]
  [ "$(deleted openbao-trial-restore)" -eq 0 ]
}

@test "a failed check: exit 1, its line names it and the step, the others still run, both clusters are deleted" {
  STUB_PIPE=never run --separate-stderr "${S}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ audit-blocked: pipe: blocked=never sealed=false, want blocked=hang sealed=false"* ]]
  [[ "${stderr}" == *"✓ snapshot"* && "${stderr}" == *"1 of 8 checks failed"* ]]
  [ "$(deleted openbao-trial)" -eq 1 ]
  [ "$(deleted openbao-trial-restore)" -eq 1 ]
}

@test "config-job: a role the server allows and should not is named" {
  STUB_CONFIG_ALLOWS=role/app-x run --separate-stderr "${S}" config-job
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ config-job: role for another account: allowed, want refused"* ]]
}

@test "a token in a log fails first-start; the others are not run and the cluster is deleted" {
  STUB_LEAK_LOG=1 run --separate-stderr "${S}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ first-start: openbao-0 logged a token or a key"* ]]
  [[ "${stderr}" == *"snapshot: not run, first-start failed"* ]]
  [ "$(deleted openbao-trial)" -eq 1 ]
  [ "$(created openbao-trial-restore)" -eq 0 ]
}

@test "a command that fails: the step is the reason, exit 1, the cluster is deleted" {
  STUB_FAIL="delete pod -l component=server" run --separate-stderr "${S}" restart-all
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ restart-all: delete all three Pods"* ]]
  [ "$(deleted openbao-trial)" -eq 1 ]
}

@test "no token, key or value on the screen or in the stubs' argv log" {
  run "${S}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  local all="${output}" shop pay
  shop=$(cat "${STUB_STORE}/apps_shop_dev_db-password")
  pay=$(cat "${STUB_STORE}/apps_pay_dev_db-password")
  [ "${#shop}" -eq 24 ] && [ "${#pay}" -eq 24 ]
  for s in STUBTOKEN s.STUB STUBRECOVERYKEY "${shop}" "${pay}"; do
    [[ "${all}" != *"${s}"* ]]
    [ "$(grep -cF -- "${s}" "${CALLS}" || true)" -eq 0 ]
  done
}

@test "INT: exit 130, the cluster the run made is deleted, the private directory is gone" {
  env --default-signal=INT true 2>/dev/null || skip "env --default-signal is missing"
  STUB_PAUSE="create namespace openbao" env --default-signal=INT "${S}" >"${BATS_TEST_TMPDIR}/out" 2>"${BATS_TEST_TMPDIR}/err" &
  local pid=$! i rc=0
  for ((i = 0; i < 100; i++)); do
    [[ -e "${M}" ]] && break
    /usr/bin/sleep 0.1
  done
  [ -e "${M}" ]
  kill -INT "${pid}"
  wait "${pid}" || rc=$?
  [ "${rc}" -eq 130 ]
  grep -q 'stopped by SIGINT' "${BATS_TEST_TMPDIR}/err"
  [ "$(deleted openbao-trial)" -eq 1 ]
  [ -z "$(ls -A "${XDG_RUNTIME_DIR}")" ]
}

@test "DRY_RUN makes no cluster" {
  DRY_RUN=1 run --separate-stderr "${S}"
  [ "${status}" -eq 0 ]
  [ "$(cat "${CALLS}")" = "kind get clusters" ]
}

@test "kind is pinned with its version, url and sha256" {
  run awk -F'\t' '$1=="kind" && $2=="v0.33.0" && $3=="linux-amd64" && $4=="https://github.com/kubernetes-sigs/kind/releases/download/v0.33.0/kind-linux-amd64" && $5=="aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d" {n++} END {exit n==1 ? 0 : 1}' "${ROOT}/tools/pins.tsv"
  [ "${status}" -eq 0 ]
}
