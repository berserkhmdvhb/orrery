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
# docker: stop and start of a node; a stopped node moves the active replica from openbao-0 to openbao-1. With --lab the first look at a
# node finds it NotReady (the operator stopped it), the next ones Ready. STUB_LOSE: the value of this number is gone at the read back.
# STUB_PREFIX: the nodes' names; STUB_READY: how many Ready nodes; STUB_NS: the namespace is there before the run.
# STUB_VOTERS: how many replicas have a vote. STUB_GAP: the seconds without an acknowledged write. STUB_BINDING: the namespace the
# ClusterRoleBinding points at after the cleanup. STUB_HELM: helm install runs on for this many seconds.
# STUB_CUT: the copy of the snapshot in this namespace is another file.
# A replica says 2.7.3 until its Pod is deleted, then 2.7.4; STUB_STUCK: this one stays at 2.7.3. STUB_ACTIVE: the replica that is active
# at the start; deleting the active one moves it. STUB_RESTARTS: openbao-2 gets a new UID with the upgrade itself.
# STUB_FAIL: a kubectl call that holds this text fails. STUB_PAUSE: a kubectl call that holds this text makes the marker and takes 1 s.
stubs() {
  cat >"${BATS_TEST_TMPDIR}/bin/kind" <<'EOS'
#!/bin/bash
printf 'kind %s\n' "$*" >>"${BATS_TEST_TMPDIR}/calls"
[[ "$*" != "get clusters" ]] || printf '%s\n' ${STUB_CLUSTERS:-}
EOS
  cat >"${BATS_TEST_TMPDIR}/bin/helm" <<'EOS'
#!/bin/bash
printf 'helm %s\n' "$*" >>"${BATS_TEST_TMPDIR}/calls"
# the chart values of each install, kept: the script's own copy goes with its private directory
prev=''
for a in "$@"; do
  [[ "${prev}" != --values ]] || cp "$a" "${BATS_TEST_TMPDIR}/${a##*/}"
  prev=$a
done
[[ " $* " != *" upgrade "* ]] || : >"${STUB_STORE}/upgraded"
if [[ -n "${STUB_HELM:-}" && " $* " == *" install "* ]]; then
  : >"${BATS_TEST_TMPDIR}/marker"
  /usr/bin/sleep "${STUB_HELM}"
  echo "helm made its last object" >>"${BATS_TEST_TMPDIR}/calls"
fi
EOS
  printf '#!/bin/bash\nprintf "curl %%s\\n" "$*" >>"${BATS_TEST_TMPDIR}/calls"\nprintf 200\n' >"${BATS_TEST_TMPDIR}/bin/curl"
  cat >"${BATS_TEST_TMPDIR}/bin/docker" <<'EOS'
#!/bin/bash
printf 'docker %s\n' "$*" >>"${BATS_TEST_TMPDIR}/calls"
[[ "$1" != stop ]] || : >"${STUB_STORE}/down"
[[ "$1" != start ]] || rm -f "${STUB_STORE}/down"
EOS
  # a short real pause: a loop that waits must not spin
  printf '#!/bin/bash\nexec /usr/bin/sleep 0.05\n' >"${BATS_TEST_TMPDIR}/bin/sleep"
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
active=openbao-0
[[ ! -e "${STUB_STORE}/down" ]] || active=openbao-1
[[ -z "${STUB_ACTIVE:-}" ]] || active=${STUB_ACTIVE}
[[ ! -e "${STUB_STORE}/active" ]] || active=$(<"${STUB_STORE}/active")
case "${all}" in
  *"get nodes -o json"*)
    node='{"spec":{},"status":{"conditions":[{"type":"Ready","status":"True"}]}}'
    tainted='{"spec":{"taints":[{"effect":"NoSchedule"}]},"status":{"conditions":[{"type":"Ready","status":"True"}]}}'
    list=$tainted
    for ((i = 0; i < ${STUB_READY:-3}; i++)); do list+=",$node"; done
    printf '{"items":[%s]}' "$list" ;;
  *"get namespace openbao-trial"*"-o name"*) [[ -z "${STUB_NS:-}" ]] || echo namespace/openbao-trial ;;
  *"get namespace openbao-trial"*jsonpath*) cat "${STUB_STORE}/label" 2>/dev/null || true ;;
  *"create -f -"*) sed -n 's/.*orrery-run: "\([^"]*\)".*/\1/p' | tr -d '\n' >"${STUB_STORE}/label" ;;
  *"get pv -o json"*)
    if [[ -n "${STUB_PV_LEFT:-}" ]]; then
      echo '{"items":[{"metadata":{"name":"pv-stub"},"spec":{"claimRef":{"namespace":"openbao-trial"}}}]}'
    else
      echo '{"items":[]}'
    fi ;;
  *"get pod openbao-"*nodeName*)
    i=${all#*get pod openbao-}; i=${i%% *}
    printf '%s-worker%s' "${STUB_PREFIX:-openbao-trial}" "${i/#0/}" ;;
  *"get node "*)
    if [[ -e "${STUB_STORE}/seen-down" ]]; then printf True; else : >"${STUB_STORE}/seen-down"; : >"${STUB_STORE}/down"; printf Unknown; fi ;;
  *": >/tmp/acked"*) cat >/dev/null; echo 0 >"${STUB_STORE}/acks" ;;
  *"-- cat /tmp/acked"*)
    # five more numbers at each look, a second apart; STUB_GAP: so many seconds between the 7th and the 8th
    acks=$(($(<"${STUB_STORE}/acks") + 5)); echo "${acks}" >"${STUB_STORE}/acks"
    for ((i = 1; i <= acks; i++)); do echo "$i $((1000 + i + (i > 7 ? ${STUB_GAP:-1} - 1 : 0)))"; done ;;
  *"get clusterrolebinding openbao-server-binding"*) printf '%s' "${STUB_BINDING:-}" ;;
  *"apps/loss/n\$n"*)
    cat >/dev/null
    while [[ "$1" != sh || "$2" != -c ]]; do shift; done
    shift 4
    for n in "$@"; do [[ "$n" == "${STUB_LOSE:-}" ]] || printf '%s %s\n' "$n" "$n"; done ;;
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
      "operator raft list-peers"*)
        voters=''
        for i in 0 1 2; do voters+="${voters:+,}{\"node_id\":\"openbao-$i\",\"voter\":$([[ $i -lt ${STUB_VOTERS:-3} ]] && echo true || echo false)}"; done
        printf '{"data":{"config":{"servers":[%s]}}}' "$voters" ;;
      "operator raft snapshot restore"*) [[ "${ns}" != other ]] || refused ;;
      "policy write "*) cat >/dev/null ;;
    esac
    ;;
  *"bao status -format=json"*)
    pod=${all#* exec }; pod=${pod%% *} version=2.7.3
    [[ ! -e "${STUB_STORE}/new-${pod}" || "${pod}" == "${STUB_STUCK:-}" ]] || version=2.7.4
    printf '{"initialized":true,"sealed":false,"cluster_id":"c1","version":"%s","raft_committed_index":10,"raft_applied_index":10}\n' "${version}" ;;
  *"delete pod openbao-"*)
    pod=${all#*delete pod }; pod=${pod%% *}
    : >"${STUB_STORE}/new-${pod}"
    if [[ "${pod}" == "${active}" ]]; then
      if [[ "${pod}" == openbao-0 ]]; then echo openbao-1; else echo openbao-0; fi >"${STUB_STORE}/active"
    fi ;;
  *"get pods -l component=server -o jsonpath"*)
    two=u2
    [[ -z "${STUB_RESTARTS:-}" || ! -e "${STUB_STORE}/upgraded" ]] || two=u9
    printf 'openbao-0=u0 openbao-1=u1 openbao-2=%s ' "${two}" ;;
  *"exec ${active} -- bao status"*) echo "HA Mode    active" ;;
  *"bao status"*) printf 'HA Mode    standby\nActive Node Address    http://192.0.2.1:8200\n' ;;
  *"get pods -l component=server"*) printf 'openbao-%s   1/1   Running\n' 0 1 2 ;;
  *"logs openbao-"*) echo '{"type":"response"}'; [[ -z "${STUB_LEAK_LOG:-}" ]] || echo "Root Token: s.STUBLEAK" ;;
  *"get secrets -o name"*) printf 'secret/openbao-unseal\nsecret/sh.helm.release.v1.openbao.v1\n' ;;
  *"-- cat /tmp/trial.snap"*) echo snapshot-bytes ;;
  *"-- sha256sum /tmp/trial.snap"*)
    if [[ -n "${STUB_CUT:-}" && "${all}" == *"-n ${STUB_CUT} "* ]]; then echo cut; else echo snapshot-bytes; fi | sha256sum ;;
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
  for c in first-start recovery-keys restart-all snapshot config-job external-secrets port-forward node-loss audit-blocked update; do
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
  [ "$(grep -cxE '✓ node-loss \([0-9]+ s without an acknowledged write\)' <<<"${stderr}")" -eq 1 ] || { echo "${stderr}"; false; }
  for c in openbao-trial openbao-trial-restore; do
    [ "$(created "${c}")" -eq 1 ]
    [ "$(deleted "${c}")" -eq 1 ]
  done
  [ -z "$(grep -E '^(kubectl|helm) ' "${CALLS}" | grep -v -- "--kubeconfig ${XDG_RUNTIME_DIR}/" || true)" ]
  grep -q -- '--version 0.30.9 ' "${CALLS}"
  grep -q -- '--version 2.15.0 ' "${CALLS}"
  # update is not among them: it starts from the older release
  run ! grep -qE ' upgrade |0\.30\.8' "${CALLS}"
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
  [[ "${stderr}" == *"✓ snapshot"* && "${stderr}" == *"1 of 9 checks failed"* ]]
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

# --- node-loss -----------------------------------------------------------------------------------------------------------------------

@test "node-loss: a cluster with three workers, one replica per node, the active replica's node stopped and started again" {
  run --separate-stderr "${S}" node-loss
  [ "${status}" -eq 0 ] || { echo "${stderr}"; false; }
  grep -q "^kind create cluster --name openbao-trial .* --config ${XDG_RUNTIME_DIR}/" "${CALLS}"
  [ "$(grep '^docker ' "${CALLS}")" = "$(printf 'docker stop openbao-trial-worker\ndocker start openbao-trial-worker')" ]
  # written through a replica on another node, and read back there
  grep -q 'exec -i openbao-1 -- sh -c .* bao kv put "apps/loss/n$n"' "${CALLS}"
  grep -q 'exec openbao-1 -- cat /tmp/acked' "${CALLS}"
  [[ "${stderr}" == *"✓ node-loss ("*" s without an acknowledged write)"* ]]
}

@test "node-loss: without it the cluster has one node" {
  run --separate-stderr "${S}" config-job
  [ "${status}" -eq 0 ] || { echo "${stderr}"; false; }
  [ "$(grep -c -- '--config' "${CALLS}" || true)" -eq 0 ]
  [ "$(grep -c '^docker ' "${CALLS}" || true)" -eq 0 ]
}

@test "node-loss: the replicas are kept apart, one per node, only when it is wanted" {
  run "${S}" node-loss
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  grep -q 'requiredDuringSchedulingIgnoredDuringExecution' "${BATS_TEST_TMPDIR}/values-openbao.yaml"
  grep -q 'topologyKey: kubernetes.io/hostname' "${BATS_TEST_TMPDIR}/values-openbao.yaml"
  rm -f "${BATS_TEST_TMPDIR}/values-openbao.yaml"
  run "${S}" config-job
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  grep -qx '  affinity: ""' "${BATS_TEST_TMPDIR}/values-openbao.yaml"
}

@test "node-loss: an acknowledged value that is gone fails the check, and the node is started again" {
  STUB_LOSE=2 run --separate-stderr "${S}" node-loss
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ node-loss: acknowledged writes are lost: number 2"* ]] || { echo "${stderr}"; false; }
  grep -qx 'docker start openbao-trial-worker' "${CALLS}"
}

@test "node-loss: a node outside the trial's cluster is never stopped" {
  STUB_PREFIX=lab run --separate-stderr "${S}" node-loss
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ node-loss: the node lab-worker is not a worker of the cluster openbao-trial; it was not stopped"* ]] || { echo "${stderr}"; false; }
  [ "$(grep -c '^docker ' "${CALLS}" || true)" -eq 0 ]
}

# --- update --------------------------------------------------------------------------------------------------------------------------

deleted_pods() { grep -o 'delete pod openbao-[0-9]' "${CALLS}" | cut -d' ' -f3 | tr '\n' ' '; }

@test "update: the old release, then the upgrade, then the standbys and the active one last, with writes all the time" {
  STUB_ACTIVE=openbao-1 run --separate-stderr "${S}" update
  [ "${status}" -eq 0 ] || { echo "${stderr}"; false; }
  grep -q '^helm .* install openbao .* --version 0.30.8 ' "${CALLS}"
  grep -q '^helm .* upgrade openbao .* --version 0.30.9 ' "${CALLS}"
  grep -q 'tag: "2.7.3@sha256:ba4b133e' "${BATS_TEST_TMPDIR}/values-openbao.yaml"
  grep -q 'tag: "2.7.4@sha256:6e7c059d' "${BATS_TEST_TMPDIR}/values-update.yaml"
  [ "$(deleted_pods)" = "openbao-0 openbao-2 openbao-1 " ] || { deleted_pods; false; }
  grep -q 'exec -i writer -- sh -c .* bao kv put "apps/loss/n$n"' "${CALLS}"
  [ "$(grep -n ' exec -i writer .* bao kv put' "${CALLS}" | cut -d: -f1)" -lt "$(grep -n ' upgrade openbao ' "${CALLS}" | cut -d: -f1)" ]
  [[ "${stderr}" == *"update: openbao-0 (standby) replaced: 2.7.3 -> 2.7.4"* ]]
  [[ "${stderr}" == *"update: openbao-1 (the active one) replaced: 2.7.3 -> 2.7.4"* ]]
  [[ "${stderr}" == *"✓ update ("*" s at most between two acknowledged writes)"* && "${stderr}" == *"2 checks passed"* ]]
  [ "$(created openbao-trial-restore)" -eq 0 ]
  [ "$(deleted openbao-trial)" -eq 1 ]
}

@test "update runs alone: with another check it is exit 2 and nothing is called" {
  run --separate-stderr "${S}" update config-job
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"update runs alone"* ]] || { echo "${stderr}"; false; }
  run --separate-stderr "${S}" --lab update
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"unknown check: update"* ]]
  [ ! -s "${CALLS}" ]
}

@test "update: a Pod that the upgrade replaces by itself is named, and none is deleted" {
  STUB_RESTARTS=1 run --separate-stderr "${S}" update
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ update: openbao-2 was replaced by the upgrade itself"* ]] || { echo "${stderr}"; false; }
  [ -z "$(deleted_pods)" ]
}

@test "update: a Pod that comes back with the old version is named with the step, and the next one is not deleted" {
  STUB_STUCK=openbao-1 run --separate-stderr "${S}" update
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ update: openbao-1: unsealed and says 2.7.4"* ]] || { echo "${stderr}"; false; }
  [ "$(deleted_pods)" = "openbao-1 " ]
}

@test "update: an acknowledged value that is gone fails the check" {
  STUB_LOSE=2 run --separate-stderr "${S}" update
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ update: acknowledged writes are lost: number 2"* ]] || { echo "${stderr}"; false; }
}

# --- --lab ---------------------------------------------------------------------------------------------------------------------------

# lab_env: the environment's kubeconfig, under the test's HOME.
lab_env() {
  mkdir -p "${HOME}/.local/state/orrery/local"
  : >"${HOME}/.local/state/orrery/local/kubeconfig"
}
# only_reads: nothing was made or deleted.
only_reads() { [ -z "$(grep -vE ' get (--raw /readyz|nodes|namespace) ?' "${CALLS}" || true)" ]; }

@test "--lab with another check is a usage error, exit 2, and nothing is called" {
  run --separate-stderr "${S}" --lab snapshot
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"unknown check: snapshot (the checks with --lab: first-start restart-all node-loss)"* ]]
  [ ! -s "${CALLS}" ]
}

@test "--lab: a namespace that exists is exit 2 and nothing is touched" {
  lab_env
  STUB_NS=1 ORRERY_YES=1 run --separate-stderr "${S}" --lab
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"the namespace openbao-trial exists already; nothing was touched"* ]] || { echo "${stderr}"; false; }
  only_reads
}

@test "--lab: two Ready nodes that accept Pods are exit 2 and nothing is touched" {
  lab_env
  STUB_READY=2 ORRERY_YES=1 run --separate-stderr "${S}" --lab
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"needs three Ready nodes that accept Pods, found 2; nothing was touched"* ]] || { echo "${stderr}"; false; }
  only_reads
}

@test "--lab: not confirmed (no terminal, no ORRERY_YES) makes and deletes nothing" {
  lab_env
  run --separate-stderr "${S}" --lab
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"it creates the namespace openbao-trial"* && "${stderr}" == *"Refusing without a terminal"* ]] || { echo "${stderr}"; false; }
  only_reads
}

@test "--lab: DRY_RUN makes nothing" {
  lab_env
  DRY_RUN=1 run --separate-stderr "${S}" --lab
  [ "${status}" -eq 0 ] || { echo "${stderr}"; false; }
  only_reads
}

@test "--lab: the three checks in one namespace of the environment's cluster, no kind and no docker, then release, namespace and volumes deleted" {
  lab_env
  ORRERY_YES=1 run --separate-stderr "${S}" --lab
  [ "${status}" -eq 0 ] || { echo "${stderr}"; false; }
  [[ "${stderr}" == *"✓ first-start"* && "${stderr}" == *"✓ restart-all"* && "${stderr}" == *"✓ node-loss ("* && "${stderr}" == *"3 checks passed"* ]]
  [[ "${stderr}" == *"stop the machine openbao-trial-worker now"* && "${stderr}" == *"start the machine openbao-trial-worker again now"* ]]
  [ "$(grep -cE '^(kind|docker) ' "${CALLS}" || true)" -eq 0 ]
  [ -z "$(grep -E '^(kubectl|helm) ' "${CALLS}" | grep -v -- "--kubeconfig ${HOME}/.local/state/orrery/local/kubeconfig " || true)" ]
  [ "$(grep -c -- 'create namespace' "${CALLS}" || true)" -eq 0 ]
  [ -z "$(grep -E -- ' -n (openbao|eso) ' "${CALLS}" || true)" ]
  local uninstall delete
  uninstall=$(grep -n '^helm .* uninstall openbao --namespace openbao-trial ' "${CALLS}" | cut -d: -f1)
  delete=$(grep -n ' delete namespace openbao-trial ' "${CALLS}" | cut -d: -f1)
  [ "${uninstall}" -lt "${delete}" ]
  grep -q ' get pv -o json' "${CALLS}"
}

@test "--lab: a namespace this run did not make is not deleted" {
  lab_env
  STUB_FAIL="create -f -" ORRERY_YES=1 run --separate-stderr "${S}" --lab
  [ "${status}" -ne 0 ]
  [ "$(grep -cE 'uninstall| delete ' "${CALLS}" || true)" -eq 0 ]
}

@test "--lab: a failed check still deletes what the run made" {
  lab_env
  STUB_FAIL="delete pod -l component=server" ORRERY_YES=1 run --separate-stderr "${S}" --lab restart-all
  [ "${status}" -eq 1 ]
  grep -q ' delete namespace openbao-trial ' "${CALLS}"
}

@test "--lab: volumes that stay are named, with the way to look" {
  lab_env
  STUB_PV_LEFT=1 ORRERY_YES=1 run --separate-stderr "${S}" --lab first-start
  [ "${status}" -eq 0 ] || { echo "${stderr}"; false; }
  [[ "${stderr}" == *"these volumes are left: pv-stub"* && "${stderr}" == *"look with: kubectl --kubeconfig ~/.local/state/orrery/local/kubeconfig"* ]] || { echo "${stderr}"; false; }
}

@test "--lab: INT while the namespace is in use deletes it" {
  env --default-signal=INT true 2>/dev/null || skip "env --default-signal is missing"
  lab_env
  ORRERY_YES=1 STUB_PAUSE="create serviceaccount bao-admin" env --default-signal=INT "${S}" --lab >"${BATS_TEST_TMPDIR}/out" 2>"${BATS_TEST_TMPDIR}/err" &
  local pid=$! i rc=0
  for ((i = 0; i < 100; i++)); do
    [[ -e "${M}" ]] && break
    /usr/bin/sleep 0.1
  done
  [ -e "${M}" ]
  kill -INT "${pid}"
  wait "${pid}" || rc=$?
  [ "${rc}" -eq 130 ]
  grep -q ' delete namespace openbao-trial ' "${CALLS}"
}

@test "a replica without a vote fails first-start, and the Pods' state is shown before the cleanup" {
  STUB_VOTERS=2 run "${S}" node-loss
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"first-start: each of the three replicas has a vote"* ]]
  [[ "${output}" == *"node-loss: not run, first-start failed"* ]]
  grep -q 'get events --field-selector=type=Warning' "${CALLS}"
  run ! grep -q '^docker stop' "${CALLS}"
}

@test "a snapshot cut short on its way is named, and is not restored" {
  STUB_CUT=other run "${S}" snapshot
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"snapshot: the snapshot was cut short on its way into other"* ]]
  run ! grep -q 'raft snapshot restore' "${CALLS}"
}

@test "node-loss: more than 60 s without an acknowledged write fails, however soon a new replica is active" {
  STUB_GAP=61 run --separate-stderr "${S}" node-loss
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"✗ node-loss: no write was acknowledged for 61 s, want 60 at most"* ]] || { echo "${stderr}"; false; }
  STUB_GAP=60 run --separate-stderr "${S}" node-loss
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"✓ node-loss (60 s without an acknowledged write)"* ]]
}

@test "--lab: a cluster-wide binding that is left is named" {
  lab_env
  STUB_BINDING=openbao-trial ORRERY_YES=1 run "${S}" --lab first-start
  [[ "${output}" == *"the ClusterRoleBinding openbao-server-binding may be left"* ]]
  STUB_BINDING=openbao ORRERY_YES=1 run "${S}" --lab first-start
  [[ "${output}" != *"may be left"* ]]
}

@test "--lab: an API that does not answer at the cleanup is asked again, and what may be left is named" {
  lab_env
  STUB_FAIL="ignore-not-found -o jsonpath={.metadata" ORRERY_YES=1 run "${S}" --lab first-start
  [ "$(grep -c 'get namespace openbao-trial --ignore-not-found -o jsonpath' "${CALLS}")" -gt 5 ]
  [[ "${output}" == *"cannot read the namespace openbao-trial"* ]]
  run ! grep -q ' delete namespace ' "${CALLS}"
}

@test "--lab: TERM during the install ends helm before the cleanup" {
  lab_env
  ORRERY_YES=1 STUB_HELM=3 "${S}" --lab first-start >"${BATS_TEST_TMPDIR}/out" 2>"${BATS_TEST_TMPDIR}/err" &
  local pid=$! i rc=0
  for ((i = 0; i < 100; i++)); do
    [[ -e "${M}" ]] && break
    /usr/bin/sleep 0.1
  done
  [ -e "${M}" ]
  kill -TERM "${pid}"
  wait "${pid}" || rc=$?
  [ "${rc}" -eq 143 ]
  grep -q ' delete namespace openbao-trial ' "${CALLS}"
  /usr/bin/sleep 3
  run ! grep -q 'helm made its last object' "${CALLS}"
}
