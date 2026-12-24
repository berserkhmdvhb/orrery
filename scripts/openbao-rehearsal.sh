#!/usr/bin/env bash
# The restore rehearsal of OpenBao: a canary value in the environment's store, then the newest off-site snapshot restored into a
# throwaway kind cluster, where the canary must come back with the same SHA-256.
# Usage: scripts/openbao-rehearsal.sh [-q] [-n] [-y] canary | run [--build-id ID] [--snapshot-name NAME] [--keep]
# Environment: ORRERY_ENV, ORRERY_KUBECONFIG_FILE (canary), ORRERY_OPENBAO_RESTORE_S3_FILE, ORRERY_YES
# Exit codes: 0 done, 1 failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
set +x +a
export -n SHELLOPTS BASHOPTS

usage() {
  cat <<'EOS'
openbao-rehearsal.sh: prove that a snapshot of OpenBao gives the values back (a lab script: it refuses to run in CI).

Usage: scripts/openbao-rehearsal.sh [-q] [-y] canary
       scripts/openbao-rehearsal.sh [-q] [-y] run [--build-id ID] [--snapshot-name NAME] [--keep]
       scripts/openbao-rehearsal.sh -h

canary   write a new random value to platform/rehearsal/canary of the environment's OpenBao (scripts/openbao.sh put), and keep only its
         SHA-256 in ~/.local/state/orrery/<env>/openbao-canary.sha256 (mode 600). It asks before it replaces a value. A snapshot taken
         afterwards holds it.
run      make the kind cluster openbao-rehearsal, install the repository's OpenBao with the kept unseal key, restore the newest
         off-site snapshot (or NAME) with scripts/openbao-restore.sh, and compare the SHA-256 of the canary. The cluster is deleted at
         the end, also after a failure or Ctrl-C; --keep leaves it. It never uses the environment's cluster or ~/.kube/config, and
         nothing is uploaded. It needs docker, 3 GiB of free memory and the network (the chart and the images).

It reads backup-age.key, <env>/openbao-unseal.key.age and openbao-restore-s3.env of ~/.config/orrery, and the canary's hash; each
must have mode 600.

Environment:
  ORRERY_ENV                      whose unseal key and canary (local)
  ORRERY_KUBECONFIG_FILE          canary: the kubeconfig of the environment (default ~/.local/state/orrery/<env>/kubeconfig)
  ORRERY_OPENBAO_RESTORE_S3_FILE  another file of the bucket and the read-only key
  ORRERY_YES=1                    do not ask (-y)
Examples:
  make openbao-canary
  make openbao-rehearsal
  make openbao-rehearsal BUILD_ID=0a1b2c3d
EOS
  help_common
}

parse_args "$@"
set -- "${args[@]}"
cmd=${1:-}
[[ $# -eq 0 ]] || shift

readonly CLUSTER=openbao-rehearsal CANARY=platform/rehearsal/canary NEEDED_GIB=3

# --- the two halves that run inside `scripts/openbao.sh login`: the administrator's token is in BAO_TOKEN ------------------
# bao_read PATH: one read; the token goes in a header from a pipe, the answer to stdout (for a pipe, never a file).
bao_read() {
  # not wrapped: the token is in a header from a pipe
  curl -q -sS -f --noproxy '*' --proto '=https' --cacert "${BAO_CACERT}" --connect-timeout 10 --max-time 30 \
    -H @<(printf 'X-Vault-Token: %s\n' "${BAO_TOKEN}") "${BAO_ADDR}/v1/$1"
}
voters() {
  local i n=0
  for ((i = 0; i < 90; i++)); do
    n=$(bao_read sys/storage/raft/configuration | jq '[.data.config.servers[] | select(.voter)] | length') || n=0
    [[ "${n}" != 3 ]] || break
    sleep 2
  done
  [[ "${n}" == 3 ]] || die "the new store has ${n} voters, not 3"
  pass "three voters in the new store"
}
# compare FILE: the canary of the restored store against the kept SHA-256.
compare() {
  local got want
  want=$(<"$1")
  got=$(bao_read "${CANARY%%/*}/data/${CANARY#*/}" | jq -j '.data.data.value // error("no value")' | sha256sum) ||
    die "cannot read ${CANARY} from the restored store: was the snapshot taken after make openbao-canary?"
  [[ "${got%% *}" == "${want}" ]] ||
    die "${G_FAIL} ${CANARY} of the restored store has another SHA-256 than the kept one: the snapshot is older than the last make openbao-canary (take a snapshot and run again), or the restore did not bring the data back"
  pass "${CANARY} came back: its SHA-256 is the kept one"
}

case "${cmd}" in
  __voters | __compare)
    [[ -n "${BAO_TOKEN:-}" && -n "${BAO_ADDR:-}" && -n "${BAO_CACERT:-}" ]] || usage_error "${cmd} is run by run only"
    need_cmd curl jq sha256sum
    if [[ "${cmd}" == __voters ]]; then voters; else compare "$1"; fi
    summary
    exit 0
    ;;
  canary) [[ $# -eq 0 ]] || usage_error "canary takes no argument" ;;
  run) ;;
  '') usage_error "a subcommand is required: canary or run" ;;
  *) usage_error "unknown subcommand (canary or run)" ;;
esac

keep_cluster=''
pick=()
while [[ $# -gt 0 ]]; do
  case $1 in
    --keep) keep_cluster=1 ;;
    --build-id | --snapshot-name)
      [[ -n "${2:-}" ]] || usage_error "$1 needs a value"
      pick+=("$1" "$2")
      shift
      ;;
    *) usage_error "unknown option or argument: $1" ;;
  esac
  shift
done

need_lab cluster
hash_file="$(orrery_openbao_canary_file)"

# --- canary ----------------------------------------------------------------------------------------------------------------
if [[ "${cmd}" == canary ]]; then
  need_cmd base64 sha256sum
  run_banner "openbao canary"
  banner "openbao canary" "the value a rehearsal looks for"
  if dry; then
    summary "DRY_RUN: would write ${CANARY} and keep its SHA-256: nothing was called"
    exit 0
  fi
  yes=()
  # it only says whether there is one; if this fails for another reason, the put below still replaces nothing without a yes
  if "${here}/openbao.sh" -q list "${CANARY}" >/dev/null 2>&1; then
    confirm "${CANARY} holds a value. Replace it with a new random one?"
    yes=(-y)
  fi
  # printf is a builtin: the value goes through pipes, into no argument list and no file
  value=$(head -c 32 /dev/urandom | base64 -w0)
  redaction::add "${value}"
  # shellcheck disable=SC2329 # write_private calls it
  hash_of() { printf '%s' "${value}" | sha256sum | cut -d ' ' -f 1; }
  printf '%s' "${value}" | "${here}/openbao.sh" "${yes[@]}" put "${CANARY}" ||
    die "writing the canary failed (above): the store may or may not hold the new value, and the kept SHA-256 is the old one; run make openbao-canary again"
  (umask 077 && mkdir -p "$(dirname "${hash_file}")")
  write_private "${hash_file}" hash_of || die "cannot write $(display_path "${hash_file}"): run make openbao-canary again"
  value=''
  pass "kept the SHA-256 of ${CANARY} in $(display_path "${hash_file}")"
  summary
  exit 0
fi

# --- run: everything is checked before anything is made -----------------------------------------------------------------------
need_cmd docker kind kubectl helm s5cmd age jq yq curl openssl sha256sum gzip tar free
run_banner "openbao rehearsal"
banner "openbao rehearsal" "a snapshot from off site into a throwaway cluster"
need_secret_file "$(orrery_config_dir)/backup-age.key" "your copy from the password manager"
need_secret_file "$(orrery_openbao_key_file)" "your copy of the unseal key of the store"
need_secret_file "$(orrery_openbao_restore_s3_file)" "the bucket and the read-only key: docs/operations/openbao.md, \"Snapshots\""
need_secret_file "${hash_file}" "make openbao-canary, then a snapshot"
if dry; then
  summary "DRY_RUN: would make the kind cluster ${CLUSTER}, restore a snapshot into it and delete it: nothing was called"
  exit 0
fi
env_lock openbao-rehearsal
# the cluster's name is the same for every environment, and the lock above is not: this one is shared by all of them
name_lock="$(dirname "$(orrery_state_dir)")/openbao-rehearsal.lock"
(umask 077 && : >>"${name_lock}") || die "cannot write $(display_path "${name_lock}")" 2
exec {name_fd}>>"${name_lock}"
flock -n "${name_fd}" || die "${G_FAIL} another rehearsal is running (it holds $(display_path "${name_lock}")); nothing was touched" 2
# no_cluster: stop when a cluster of that name exists: this run deletes only what it made.
no_cluster() {
  local existing
  existing=$(run_read kind get clusters) || die "kind could not list its clusters (is docker running?)"
  ! grep -qxF "${CLUSTER}" <<<"${existing}" ||
    die "${G_FAIL} a kind cluster named ${CLUSTER} exists already; nothing was touched (delete it with: kind delete cluster --name ${CLUSTER})" 2
}
no_cluster
available=$(free -b | awk '/^Mem:/ { print $7 }')
[[ "${available}" -ge $((NEEDED_GIB << 30)) ]] ||
  die "${G_FAIL} the rehearsal needs ${NEEDED_GIB} GiB of available memory, there are $((available >> 20)) MiB; nothing was made" 2

step "fetch the snapshot and check it"
rc=0
fetched=$("${here}/openbao-restore.sh" fetch "${pick[@]}" 2>&1) || rc=$?
printf '%s\n' "${fetched}" >&2
[[ "${rc}" -eq 0 ]] || die "the snapshot cannot be fetched (above); nothing was made" "${rc}"
[[ "${fetched}" =~ snapshot\ ([0-9a-f]+)/([0-9]{8}T[0-9]{6}Z\.snap\.age)\ \( ]] || die "openbao-restore.sh fetch named no snapshot; nothing was made"
build=${BASH_REMATCH[1]} name=${BASH_REMATCH[2]}
confirm "Restore the snapshot ${build}/${name} into a new throwaway kind cluster ${CLUSTER}$([[ -n "${keep_cluster}" ]] || echo ", deleted at the end")?"

# --- the throwaway cluster ----------------------------------------------------------------------------------------------------
work=$(make_private_dir)
[[ -n "${keep_cluster}" ]] || cleanup_add "${work}"
kubeconfig="${work}/kubeconfig"
export KUBECONFIG="${kubeconfig}" ORRERY_KUBECONFIG_FILE="${kubeconfig}"
made=''
# remove_cluster: what this run made; --keep says how to do it instead. 1 when the cluster is still there: made stays set until it is
# gone, so the exit hook tries again after a failure or a Ctrl-C during the deletion.
remove_cluster() {
  [[ -n "${made}" ]] || return 0
  if [[ -n "${keep_cluster}" ]]; then
    made=''
    alert "kept the cluster ${CLUSTER}; its kubeconfig: ${kubeconfig}. It holds the unseal key and the restored values. Delete it with: kind delete cluster --name ${CLUSTER} && rm -rf ${work}"
  elif run kind delete cluster --name "${CLUSTER}" --kubeconfig "${kubeconfig}"; then
    made=''
    rm -rf "${work}"
    info "deleted the cluster ${CLUSTER} and its private directory"
  else
    alert "the cluster ${CLUSTER} was not deleted, and it holds the unseal key and the restored values; run: kind delete cluster --name ${CLUSTER}"
    return 1
  fi
}
exit_hook_add remove_cluster

step "new kind cluster ${CLUSTER}"
no_cluster # again: the question above may have waited for a long time
made=1
run kind create cluster --name "${CLUSTER}" --kubeconfig "${kubeconfig}" --wait 90s
need_cluster "${kubeconfig}"
use_kubeconfig "${kubeconfig}"

step "install OpenBao as the repository has it"
"${here}/openbao-key.sh" restore
# the certificate: cert-manager's is not here, so openssl makes one with the names of gitops/openbao/certificate.yaml
sans=$(yq -r '([.spec.dnsNames[] | "DNS:" + .] + [.spec.ipAddresses[] | "IP:" + .]) | join(",")' "${REPO_ROOT}/gitops/openbao/certificate.yaml")
(
  umask 077
  cd "${work}"
  ec=(-newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes)
  openssl req -x509 "${ec[@]}" -days 2 -subj /CN=openbao-rehearsal-ca -keyout ca.key -out ca.crt 2>/dev/null
  openssl req "${ec[@]}" -subj /CN=openbao.openbao.svc -keyout tls.key -out tls.csr 2>/dev/null
  printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth\n' "${sans}" >tls.ext
  openssl x509 -req -in tls.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -extfile tls.ext -out tls.crt 2>/dev/null
) || die "openssl made no certificate"
run "${KC[@]}" -n openbao create secret generic openbao-tls "--from-file=ca.crt=${work}/ca.crt" "--from-file=tls.crt=${work}/tls.crt" "--from-file=tls.key=${work}/tls.key"
run "${KC[@]}" -n openbao create configmap openbao-ca "--from-file=ca.crt=${work}/ca.crt"
# every plain manifest, without what a kind cluster lacks (cert-manager, Cilium, Prometheus). Every CronJob is suspended: nothing of
# this cluster may run by itself, and the snapshot job must never upload (it has no upload Secret either).
for f in "${REPO_ROOT}"/gitops/openbao/*.yaml "${REPO_ROOT}"/gitops/openbao/generated/*.yaml; do
  case ${f##*/} in certificate.yaml | monitor.yaml | projects.yaml | config-job.yaml) continue ;; esac
  yq 'select(.kind != "CiliumNetworkPolicy") | (select(.kind == "CronJob") | .spec.suspend) = true' "${f}" | run "${KC[@]}" apply -f -
done
# Cilium's policy covers the API server on the lab; here a NetworkPolicy does
run "${KC[@]}" apply -f - <<'EOS'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: rehearsal-apiserver, namespace: openbao}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: openbao}}
  policyTypes: [Egress]
  egress: [{ports: [{protocol: TCP, port: 6443}, {protocol: TCP, port: 443}]}]
EOS
# one node: no anti-affinity, and kind's own storage class
printf 'server:\n  affinity: ""\n  dataStorage: {storageClass: standard}\n' >"${work}/override.yaml"
version=$(awk '/chart: openbao$/ { f = 1 } f && /targetRevision:/ { print $2; exit }' "${REPO_ROOT}/gitops/apps/templates/openbao.yaml")
[[ -n "${version}" ]] || die "no chart version in gitops/apps/templates/openbao.yaml"
values=(--values "${REPO_ROOT}/gitops/values/openbao.yaml")
[[ ! -f "${REPO_ROOT}/gitops/values/${ORRERY_ENV}/openbao.yaml" ]] || values+=(--values "${REPO_ROOT}/gitops/values/${ORRERY_ENV}/openbao.yaml")
run helm --kubeconfig "${kubeconfig}" install openbao openbao --repo https://openbao.github.io/openbao-helm --version "${version}" \
  --namespace openbao "${values[@]}" --values "${work}/override.yaml"

# ready: all three replicas are unsealed and one of them is active and Ready.
ready() {
  local i out
  for i in 0 1 2; do
    # not wrapped: polled; the step line says what it waits for
    out=$("${KCW[@]}" -n openbao exec "openbao-${i}" -c openbao -- bao status -format=json 2>/dev/null) || return 1
    [[ "$(jq -r '.initialized and (.sealed | not)' <<<"${out}")" == true ]] || return 1
  done
  [[ "$(run_read "${KC[@]}" -n openbao get pods -l openbao-active=true -o 'jsonpath={.items[*].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" == True ]]
}
step "waiting for the three replicas"
for ((i = 0; ; i++)); do
  ! ready || break
  [[ "${i}" -lt 150 ]] || die "the three replicas were not up after 5 minutes (keep the cluster with --keep to look)"
  sleep 2
done
# the configuration Job, as after a sync of openbao
yq '(select(.kind == "CronJob") | .spec.suspend) = true' "${REPO_ROOT}/gitops/openbao/config-job.yaml" | run "${KC[@]}" apply -f -
run "${KCW[@]}" -n openbao wait --for=condition=complete --timeout=300s job/openbao-config
"${here}/openbao.sh" login -- "${here}/openbao-rehearsal.sh" __voters || die "the new store is not ready for a restore (above)"

# --- the restore and the proof ------------------------------------------------------------------------------------------------
step "restore ${build}/${name}"
"${here}/openbao-restore.sh" -y restore --kubeconfig-file "${kubeconfig}" --build-id "${build}" --snapshot-name "${name}" ||
  die "the restore failed (above)"
step "compare the canary"
"${here}/openbao.sh" login -- "${here}/openbao-rehearsal.sh" __compare "${hash_file}" || die "the rehearsal failed: the canary (above)"
pass "rehearsed ${build}/${name}"
step "delete the throwaway cluster"
left=''
remove_cluster || left=1
printf 'openbao rehearsal %s: snapshot %s/%s restored, canary equal, %s s\n' "$(date -u +%F)" "${build}" "${name}" "$((SECONDS - _T0))"
[[ -z "${left}" ]] || die "the restore is proven, but the throwaway cluster was not deleted at the first try (above)"
summary
