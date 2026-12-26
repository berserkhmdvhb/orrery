#!/usr/bin/env bash
# A trial of OpenBao with made-up values: one line per check, and what the run made is deleted at the end, also after a failure or Ctrl-C.
# It makes a throwaway kind cluster; with --lab it uses one namespace of the environment's cluster instead. It never touches ~/.kube/config
# or the current context (docs/operations/operate.md, "Try OpenBao").
# Usage: scripts/openbao-trial.sh [-q] [-v] [-n] [-y] [--lab] [CHECK...]
# Environment: ORRERY_ENV (with --lab: whose cluster; DRY_RUN, ORRERY_YES and NO_COLOR are shared)
# Exit codes: 0 done, 1 a check failed, 2 misuse or a guard refused, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOS'
openbao-trial.sh: try OpenBao on a throwaway kind cluster with made-up values. It needs docker and the network (the charts and images).
The cluster openbao-trial (and openbao-trial-restore, for snapshot) is made for the run and deleted at its end. If one of them
exists already, nothing is touched (exit 2). Its kubeconfig is in a private directory; yours is not read or written.

Usage: scripts/openbao-trial.sh [-q] [-v] [-n] [CHECK...]
       scripts/openbao-trial.sh [-q] [-v] [-n] update
       scripts/openbao-trial.sh --lab [-y] [first-start] [restart-all] [node-loss]
       scripts/openbao-trial.sh -h

With --lab there is no kind cluster: the trial runs in the namespace openbao-trial of the environment's cluster (ORRERY_ENV), with
1Gi volumes of the default storage class. It asks first, stops if the namespace exists, and deletes the namespace at the end.
It never stops or starts a machine: for node-loss it asks you to.

Checks (none named means all but update; first-start always runs, the others need it):
  first-start       three replicas start and set themselves up; no token or key in a log or a Secret
  recovery-keys     the start makes no recovery key; the admin asks for one once
  restart-all       all three Pods deleted: they come back and the value is still there
  snapshot          a snapshot restores into a new cluster with the same key and is refused with another key
  config-job        the narrow role writes app- policies and roles, and nothing else
  external-secrets  two namespaces read their own value and not each other's
  port-forward      the network policy blocks a Pod in default, admits External Secrets, and a port-forward answers
  node-loss         the active replica's node goes away: a new one takes over, and no acknowledged write is lost
  audit-blocked     a full audit file fails requests, a blocked standard output hangs them; status still says unsealed
  update            named alone: the release before is updated to the current one, the active replica last; no write is lost
Examples:
  make openbao-trial
  scripts/openbao-trial.sh config-job
  make openbao-trial-lab
EOS
  help_common
}
lab=''
script_opt() { [[ "$1" == --lab ]] && lab=1; }
parse_args "$@"

CHECKS=(first-start recovery-keys restart-all snapshot config-job external-secrets port-forward node-loss audit-blocked)
[[ -z "${lab}" ]] || CHECKS=(first-start restart-all node-loss)
declare -A wanted=() pids=()
[[ ${#args[@]} -gt 0 ]] || args=("${CHECKS[@]}")
# update is not among the default ones: it installs the older release, the others test the current one
[[ -n "${lab}" ]] || CHECKS+=(update)
for name in "${args[@]}"; do
  [[ " ${CHECKS[*]} " == *" ${name} "* ]] || usage_error "unknown check: ${name} (the checks${lab:+ with --lab}: ${CHECKS[*]})"
  wanted["${name}"]=1
done
wanted["first-start"]=1
if [[ -n "${wanted["update"]:-}" ]]; then
  for name in "${!wanted[@]}"; do
    [[ "${name}" == update || "${name}" == first-start ]] || usage_error "update runs alone: it starts from the older release"
  done
fi

CLUSTER=openbao-trial
RESTORE_CLUSTER=openbao-trial-restore
OPENBAO_CHART_VERSION=0.30.9
OPENBAO_IMAGE_TAG=2.7.4@sha256:6e7c059d654591ae0bc342e9d86d7f8e8c63ecc3353d1b7ea9087da302969908
# The release before, which update starts from. To move on: put the two current lines here, then write the new release into them,
# from addons/charts.lock (the chart) and gitops/values/openbao.yaml (the image).
OPENBAO_OLD_CHART_VERSION=0.30.8
OPENBAO_OLD_IMAGE_TAG=2.7.3@sha256:ba4b133eb9586630024e71a617e66f37f29cc3534cdd46a6233e098ceded8dc9
ESO_CHART_VERSION=2.15.0
# the namespace of the store the checks use; spread: one replica per node, for the losing of a node
ns=openbao spread=''
[[ -z "${lab}" ]] || ns=openbao-trial
[[ -z "${lab}" && -z "${wanted["node-loss"]:-}" ]] || spread=1
readonly CHECKS CLUSTER RESTORE_CLUSTER OPENBAO_CHART_VERSION OPENBAO_IMAGE_TAG OPENBAO_OLD_CHART_VERSION OPENBAO_OLD_IMAGE_TAG
readonly ESO_CHART_VERSION ns spread
# what install_store installs; with no image_tag the chart's own image
chart=${OPENBAO_CHART_VERSION} image_tag=''
[[ -z "${wanted["update"]:-}" ]] || chart=${OPENBAO_OLD_CHART_VERSION} image_tag=${OPENBAO_OLD_IMAGE_TAG}

# --- the cluster calls: KC and KCW hold the trial's own kubeconfig; a check in the second cluster calls use_kubeconfig again ----------
kc() { run_read "${KC[@]}" "$@"; }
kc_write() { run "${KC[@]}" "$@"; }
kcw() { run_read "${KCW[@]}" "$@"; }
# bao_run NAMESPACE TOKEN_FILE ARGS...: bao in openbao-0 (BAO_POD names another replica); the token goes in on stdin, never in argv.
bao_run() {
  local namespace=$1 token_file=$2
  shift 2
  kcw -n "${namespace}" exec -i "${BAO_POD:-openbao-0}" -- sh -c 'read -r BAO_TOKEN; export BAO_TOKEN; exec bao "$@"' sh "$@" <"${token_file}"
}
# bao_in NAMESPACE TOKEN_FILE ARGS...: the same, and our stdin follows the token (for an argument "-" or "value=-").
bao_in() {
  local namespace=$1 token_file=$2
  shift 2
  {
    cat "${token_file}"
    cat
  } | kcw -n "${namespace}" exec -i openbao-0 -- sh -c 'read -r BAO_TOKEN; export BAO_TOKEN; exec bao "$@"' sh "$@"
}
# login NAMESPACE ACCOUNT ROLE FILE: a token for the store in NAMESPACE, written to FILE (the account lives in the same namespace).
login() {
  # shellcheck disable=SC2016 # \$1 and \$j are the shell's inside the Pod
  kc -n "$1" create token "$2" --audience=openbao --duration=10m |
    kcw -n "$1" exec -i "${BAO_POD:-openbao-0}" -- sh -c 'read -r j; bao write -field=token auth/kubernetes/login role="$1" jwt="$j"' sh "$3" >"$4" || return 1
  echo >>"$4"
}
# until_ok TRIES CMD...: CMD every 2 s until it succeeds.
until_ok() {
  local tries=$1 i
  shift
  for ((i = 0; i < tries; i++)); do
    "$@" && return 0
    sleep 2
  done
  return 1
}
# The active node, not Pod readiness: right after a start the Pods are ready before a leader is chosen, and a login then fails.
is_active() {
  local out
  out=$(kcw -n "$1" exec openbao-0 -- bao status 2>/dev/null) || true
  grep -qE 'HA Mode +active|Active Node Address +http' <<<"${out}"
}
all_ready() {
  local out
  out=$(kc -n "${ns}" get pods -l component=server --no-headers) || return 1
  [[ "$(grep -c ' 1/1 ' <<<"${out}")" == 3 ]]
}
# one_cluster: all three replicas are initialized and unsealed, with one cluster ID.
one_cluster() {
  local i out id first=''
  for i in 0 1 2; do
    out=$(kcw -n "${ns}" exec "openbao-${i}" -- bao status -format=json 2>/dev/null) || return 1
    id=$(jq -r 'select(.initialized and (.sealed | not)) | .cluster_id // empty' <<<"${out}") || return 1
    [[ -n "${id}" && (-z "${first}" || "${id}" == "${first}") ]] || return 1
    first=${id}
  done
}
# three_voters TOKEN_FILE: each replica has a vote. A new one joins without a vote and gets it after some 10 s, while its Pod is Ready
# already; a node lost before that can leave too few votes for a leader.
three_voters() {
  local out
  out=$(bao_run "${ns}" "$1" operator raft list-peers -format=json 2>/dev/null) || return 1
  [[ "$(jq '[.data.config.servers[] | select(.voter)] | length' <<<"${out}")" == 3 ]]
}
# same_file NAMESPACE FILE POD_FILE: the copy in openbao-0 is the file here (a stream through kubectl exec can end early without an error).
same_file() {
  local there
  there=$(kcw -n "$1" exec openbao-0 -- sha256sum "$3") || return 1
  [[ "${there%% *}" == "$(sha256sum <"$2" | cut -d' ' -f1)" ]]
}
random_value() { od -An -N12 -tx1 /dev/urandom | tr -d ' \n'; }
value_is() { # NAMESPACE TOKEN_FILE PATH WANT
  [[ "$(bao_run "$1" "$2" kv get -field=value "$3")" == "$4" ]]
}

# This shape gives every replica the initialize block and can make a second cluster: see gitops/values/openbao.yaml.
# values_file NAMESPACE REPLICAS: the chart values: a static seal from a Secret, and a self-initialization of the store.
values_file() {
  local namespace=$1 replicas=$2 i join=''
  if [[ "${replicas}" -gt 1 ]]; then
    for ((i = 0; i < replicas; i++)); do
      join+="          retry_join { leader_api_addr = \"http://openbao-${i}.openbao-internal:8200\" }"$'\n'
    done
  fi
  local affinity='  affinity: ""'
  if [[ "${replicas}" -gt 1 && -n "${spread}" ]]; then
    affinity='  affinity: |
    podAntiAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        - topologyKey: kubernetes.io/hostname
          labelSelector:
            matchLabels: {app.kubernetes.io/name: openbao, app.kubernetes.io/instance: openbao, component: server}'
  fi
  local image=''
  [[ -z "${image_tag}" ]] || image="  image: {tag: \"${image_tag}\"}"$'\n'
  cat <<EOS
injector: {enabled: false}
server:
${image}${affinity}
  networkPolicy: {enabled: false}
  dataStorage: {size: 1Gi}
  extraVolumes: [{type: secret, name: openbao-unseal, path: /openbao/userconfig}]
  ha:
    enabled: true
    replicas: ${replicas}
    raft:
      enabled: true
      setNodeId: true
      config: |
        ui = false
        listener "tcp" {
          tls_disable = 1
          address = "[::]:8200"
          cluster_address = "[::]:8201"
        }
        storage "raft" {
          path = "/openbao/data"
${join}        }
        service_registration "kubernetes" {}
        seal "static" {
          current_key_id = "trial-1"
          current_key = "file:///openbao/userconfig/openbao-unseal/key"
        }
        audit "file" "stdout" {
          options { file_path = "stdout" }
        }
        initialize "setup" {
          request "engine" {
            operation = "update"
            path = "sys/mounts/apps"
            data = { type = "kv", options = { version = "2" } }
          }
          request "auth" {
            operation = "update"
            path = "sys/auth/kubernetes"
            data = { type = "kubernetes" }
          }
          request "auth-config" {
            operation = "update"
            path = "auth/kubernetes/config"
            data = { kubernetes_host = "https://kubernetes.default.svc" }
          }
          request "admin-policy" {
            operation = "update"
            path = "sys/policies/acl/bao-admin"
            data = { policy = "path \"*\" { capabilities = [\"create\",\"read\",\"update\",\"delete\",\"list\",\"sudo\"] }" }
          }
          request "admin-role" {
            operation = "update"
            path = "auth/kubernetes/role/bao-admin"
            data = {
              bound_service_account_names = ["bao-admin"]
              bound_service_account_namespaces = ["${namespace}"]
              audience = "openbao"
              token_policies = ["bao-admin"]
              token_ttl = "1h"
            }
          }
        }
EOS
}
# install_store NAMESPACE REPLICAS KEY_FILE: the namespace, the seal key, the admin's account and the chart.
install_store() {
  local namespace=$1
  values_file "${namespace}" "$2" >"${work}/values-${namespace}.yaml"
  # with --lab the namespace is made before the checks, with this run's label
  [[ -n "${lab}" ]] || kc_write create namespace "${namespace}"
  kc_write -n "${namespace}" create secret generic openbao-unseal "--from-file=key=$3"
  kc_write -n "${namespace}" create serviceaccount bao-admin
  run helm --kubeconfig "${kubeconfig}" install openbao openbao --repo https://openbao.github.io/openbao-helm \
    --version "${chart}" --namespace "${namespace}" --values "${work}/values-${namespace}.yaml"
}

# --- the checks: each runs in its own subshell; at TEXT names what it is doing, and that is the line's reason when it fails ------------
at() { printf '%s\n' "$*" >"${work}/${current}.why"; }
wrong() {
  at "$@"
  exit 1
}

check_first_start() {
  local i out names
  at "install the chart"
  install_store "${ns}" 3 "${work}/key"
  [[ -n "${lab}" ]] || kc_write create namespace eso
  at "three replicas, unsealed, one cluster ID"
  until_ok 90 one_cluster
  until_ok 60 all_ready
  at "an active node"
  until_ok 60 is_active "${ns}"
  at "no token or key in a replica's log"
  for i in 0 1 2; do
    out=$(kcw -n "${ns}" logs "openbao-${i}")
    ! grep -qE '"[a-z_]*token":"s\.|Root Token|Recovery Key [0-9]' <<<"${out}" || wrong "openbao-${i} logged a token or a key"
  done
  at "no token or key in a Secret"
  names=$(kc -n "${ns}" get secrets -o name)
  ! grep -vE '^secret/(openbao-unseal|sh\.helm\.release\..*)$' <<<"${names}" | grep -q . || wrong "a Secret the trial did not make: ${names//$'\n'/ }"
  at "log in as the admin"
  login "${ns}" bao-admin bao-admin "${work}/admin.first"
  at "each of the three replicas has a vote"
  until_ok 60 three_voters "${work}/admin.first"
  at "write the made-up values"
  printf '%s' "${shop_value}" | bao_in "${ns}" "${work}/admin.first" kv put apps/shop/dev/db-password value=- >/dev/null
  printf '%s' "${pay_value}" | bao_in "${ns}" "${work}/admin.first" kv put apps/pay/dev/db-password value=- >/dev/null
}

check_recovery_keys() {
  at "the admin asks for one recovery key"
  login openbao bao-admin bao-admin "${work}/admin.recovery"
  # the answer holds the key: it goes to a private file, never to the screen
  bao_run openbao "${work}/admin.recovery" write -format=json sys/rotate/recovery/init secret_shares=1 secret_threshold=1 >"${work}/recovery.json"
  jq -e '(.data // .) | (.keys // .keys_base64 // []) | length == 1' "${work}/recovery.json" >/dev/null || wrong "the answer holds no recovery key"
  rm -f "${work}/recovery.json"
}

check_restart_all() {
  at "delete all three Pods"
  run "${KCW[@]}" -n "${ns}" delete pod -l component=server --wait=true
  at "three Pods ready again"
  until_ok 90 all_ready
  at "an active node"
  until_ok 60 is_active "${ns}"
  at "the value is still there"
  login "${ns}" bao-admin bao-admin "${work}/admin.restart"
  value_is "${ns}" "${work}/admin.restart" apps/shop/dev/db-password "${shop_value}" || wrong "the value is not the one written before the restart"
}

check_snapshot() {
  local namespace out
  at "take a snapshot"
  login openbao bao-admin bao-admin "${work}/admin.snapshot"
  bao_run openbao "${work}/admin.snapshot" operator raft snapshot save /tmp/trial.snap >/dev/null
  kcw -n openbao exec openbao-0 -- cat /tmp/trial.snap >"${work}/trial.snap"
  [[ -s "${work}/trial.snap" ]] || wrong "the snapshot is empty"
  same_file openbao "${work}/trial.snap" /tmp/trial.snap || wrong "the snapshot was cut short on its way out of the Pod"
  kubeconfig="${work}/kubeconfig-restore"
  use_kubeconfig "${kubeconfig}"
  # the namespace openbao has the same key (a login role is bound to a namespace, so the name must match), other has another key
  head -c 32 /dev/urandom >"${work}/other-key"
  at "start the stores of the second cluster"
  install_store openbao 1 "${work}/key"
  install_store other 1 "${work}/other-key"
  for namespace in openbao other; do
    until_ok 90 is_active "${namespace}" || wrong "no active node in ${namespace} of the second cluster"
    login "${namespace}" bao-admin bao-admin "${work}/admin.${namespace}"
    kcw -n "${namespace}" exec -i openbao-0 -- sh -c 'cat > /tmp/trial.snap' <"${work}/trial.snap"
    same_file "${namespace}" "${work}/trial.snap" /tmp/trial.snap || wrong "the snapshot was cut short on its way into ${namespace}"
  done
  at "restore with the same key"
  bao_run openbao "${work}/admin.openbao" operator raft snapshot restore /tmp/trial.snap
  # shellcheck disable=SC2329 # until_ok calls it
  restored() {
    login openbao bao-admin bao-admin "${work}/admin.restored" 2>/dev/null &&
      value_is openbao "${work}/admin.restored" apps/shop/dev/db-password "${shop_value}"
  }
  until_ok 30 restored || wrong "restored with the same key, and the value is not back"
  at "restore with another key is refused"
  if out=$(bao_run other "${work}/admin.other" operator raft snapshot restore /tmp/trial.snap 2>&1); then
    wrong "restore with another key was allowed, want refused"
  fi
  grep -qE 'Code: [45][0-9][0-9]' <<<"${out}" || wrong "restore with another key failed without a refusal from the server"
}

# expect WANT WHAT ARGS...: bao with the config role's token; WANT is allowed or refused (by the server, not by a broken call).
expect() {
  local want=$1 what=$2 out got=allowed
  shift 2
  at "${what}"
  out=$(bao_run openbao "${work}/config.token" "$@" 2>&1) || got=refused
  [[ "${got}" == "${want}" ]] || wrong "${what}: ${got}, want ${want}"
  [[ "${got}" == allowed ]] || grep -qE 'Code: 4[0-9][0-9]|permission denied| 403' <<<"${out}" || wrong "${what}: failed without a refusal from the server"
}

check_config_job() {
  local policy='path "apps/data/shop/dev/*" { capabilities = ["read"] }'
  local role=(bound_service_account_namespaces=shop-dev token_policies=app-cfg audience=openbao token_ttl=10m)
  at "set up the config role"
  login openbao bao-admin bao-admin "${work}/admin.config"
  # the limit on account names is a list in a list; the plain list refuses the good role too
  bao_in openbao "${work}/admin.config" policy write config - >/dev/null <<'EOS'
path "sys/policies/acl" { capabilities = ["list"] }
path "sys/policies/acl/app-*" { capabilities = ["create","read","update","delete"] }
path "auth/kubernetes/role" { capabilities = ["list"] }
path "auth/kubernetes/role/app-*" {
  capabilities = ["create","read","update","delete"]
  allowed_parameters = { "bound_service_account_names" = [["external-secrets"]]
    "*" = [] }
}
EOS
  kc_write -n openbao create serviceaccount config
  bao_run openbao "${work}/admin.config" write auth/kubernetes/role/config bound_service_account_names=config \
    bound_service_account_namespaces=openbao audience=openbao token_policies=config token_ttl=10m >/dev/null
  login openbao config config "${work}/config.token"
  at "policy app-cfg"
  printf '%s\n' "${policy}" | bao_in openbao "${work}/config.token" policy write app-cfg - >/dev/null || wrong "policy app-cfg: refused, want allowed"
  expect allowed "role for external-secrets" write auth/kubernetes/role/app-cfg bound_service_account_names=external-secrets "${role[@]}"
  expect refused "role for another account" write auth/kubernetes/role/app-x bound_service_account_names=default "${role[@]}"
  expect refused "role for two accounts" write auth/kubernetes/role/app-x bound_service_account_names=external-secrets,default "${role[@]}"
  expect refused "role for every account" write auth/kubernetes/role/app-x 'bound_service_account_names=*' "${role[@]}"
  expect refused "role without an account" write auth/kubernetes/role/app-x "${role[@]}"
  expect refused "read a secret" kv get apps/shop/dev/db-password
  expect refused "write its own policy" write sys/policies/acl/config "policy=${policy}"
  expect refused "write its own role" write auth/kubernetes/role/config bound_service_account_names=external-secrets "${role[@]}"
  expect refused "policy without the prefix" write sys/policies/acl/other "policy=${policy}"
}

# external_secret NAMESPACE NAME ROLE PATH: a SecretStore that logs in with ROLE and an ExternalSecret that reads PATH.
external_secret() {
  kc_write apply -f - <<EOS
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata: {name: $2, namespace: $1}
spec: {provider: {vault: {server: "http://openbao-active.openbao.svc:8200", path: apps, version: v2, auth: {kubernetes: {mountPath: kubernetes, role: $3, serviceAccountRef: {name: external-secrets, audiences: [openbao]}}}}}}
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: {name: $2, namespace: $1}
spec: {refreshInterval: 1h, secretStoreRef: {name: $2, kind: SecretStore}, target: {name: $2}, data: [{secretKey: v, remoteRef: {key: $4, property: value}}]}
EOS
}
# reason NAMESPACE NAME: the ExternalSecret's condition reason, empty before the first sync.
reason() { kc -n "$1" get externalsecret "$2" -o 'jsonpath={.status.conditions[0].reason}'; }
# settled: both own secrets are synced and both foreign ones are in error. The first report can be an error of a store that is not
# connected yet, so one report alone says nothing.
settled() {
  [[ "$(reason shop-dev own)" == SecretSynced && "$(reason pay-dev own)" == SecretSynced ]] &&
    [[ "$(reason pay-dev foreign-role)" == SecretSyncedError && "$(reason pay-dev foreign-path)" == SecretSyncedError ]]
}
synced_value() { kc -n "$1" get secret own -o 'jsonpath={.data.v}' | base64 -d; }

check_external_secrets() {
  local app x
  at "install External Secrets"
  # some 90 s without any fault: its webhook waits until the kubelet shows it the new certificate, which takes up to a minute or so
  run helm --kubeconfig "${kubeconfig}" install eso external-secrets --repo https://charts.external-secrets.io \
    --version "${ESO_CHART_VERSION}" --namespace eso --wait --timeout 300s
  at "a policy and a role for each namespace"
  login openbao bao-admin bao-admin "${work}/admin.eso"
  for app in shop pay; do
    printf 'path "apps/data/%s/dev/*" { capabilities = ["read"] }\n' "${app}" |
      bao_in openbao "${work}/admin.eso" policy write "app-${app}-dev" - >/dev/null
    bao_run openbao "${work}/admin.eso" write "auth/kubernetes/role/app-${app}-dev" bound_service_account_names=external-secrets \
      "bound_service_account_namespaces=${app}-dev" audience=openbao "token_policies=app-${app}-dev" token_ttl=10m >/dev/null
    kc_write create namespace "${app}-dev"
    kc_write -n "${app}-dev" create serviceaccount external-secrets
  done
  external_secret shop-dev own app-shop-dev shop/dev/db-password
  external_secret pay-dev own app-pay-dev pay/dev/db-password
  external_secret pay-dev foreign-role app-shop-dev shop/dev/db-password
  external_secret pay-dev foreign-path app-pay-dev shop/dev/db-password
  # the checks below say which one is not as it should be
  until_ok 60 settled || true
  at "each namespace reads its own value"
  [[ "$(reason shop-dev own)" == SecretSynced && "$(synced_value shop-dev)" == "${shop_value}" ]] || wrong "shop-dev did not get its own value"
  [[ "$(reason pay-dev own)" == SecretSynced && "$(synced_value pay-dev)" == "${pay_value}" ]] || wrong "pay-dev did not get its own value"
  for x in foreign-role foreign-path; do
    at "pay-dev with the ${x#foreign-} of shop-dev is refused"
    [[ "$(reason pay-dev "${x}")" == SecretSyncedError ]] || wrong "pay-dev ${x}: $(reason pay-dev "${x}"), want SecretSyncedError"
    [[ -z "$(kc -n pay-dev get secret "${x}" --ignore-not-found -o name)" ]] || wrong "pay-dev ${x}: a Secret was made"
  done
}

pod_done() {
  local phase
  phase=$(kc -n "$1" get pod "$2" -o 'jsonpath={.status.phase}')
  [[ "${phase}" == Succeeded || "${phase}" == Failed ]]
}
openbao_image() { kc -n openbao get pod openbao-0 -o 'jsonpath={.spec.containers[0].image}'; }

check_port_forward() {
  local image namespace want got pf port code
  at "apply the network policy"
  kc_write apply -f - <<'EOS'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: openbao, namespace: openbao}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: openbao}}
  policyTypes: [Ingress]
  ingress:
  - from: [{podSelector: {matchLabels: {app.kubernetes.io/name: openbao}}}, {namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: eso}}}]
EOS
  sleep 5
  image=$(openbao_image)
  for namespace in default eso; do
    want=blocked
    [[ "${namespace}" != eso ]] || want=reached
    at "from ${namespace}: ${want}"
    kc_write -n "${namespace}" run probe "--image=${image}" --restart=Never --command -- sh -c \
      'timeout 6 wget -qO- http://openbao-active.openbao.svc:8200/v1/sys/health >/dev/null 2>&1 && echo reached || echo blocked'
    until_ok 45 pod_done "${namespace}" probe
    got=$(kcw -n "${namespace}" logs probe)
    [[ "${got}" == "${want}" ]] || wrong "from ${namespace}: ${got}, want ${want}"
  done
  at "a port-forward answers"
  # not wrapped: it stays in the background, and its pid is what stops it
  "${KCW[@]}" -n openbao port-forward svc/openbao-active :8200 >"${work}/port-forward.log" 2>&1 &
  pf=$!
  printf '%s\n' "${pf}" >"${work}/port-forward.pid"
  until_ok 15 grep -q '^Forwarding from 127' "${work}/port-forward.log"
  port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "${work}/port-forward.log" | head -n 1)
  code=$(run_read curl -s --max-time 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/v1/sys/health") || true
  kill "${pf}" 2>/dev/null || true
  rm -f "${work}/port-forward.pid"
  [[ "${code}" == 200 ]] || wrong "the port-forward answered ${code}, want 200"
}

# audit_pod KIND FILE_PATH COMMAND: a single server whose only audit device writes to FILE_PATH; /audit is a 64 KiB disk.
audit_pod() {
  kc_write apply -f - <<EOS
apiVersion: v1
kind: ConfigMap
metadata: {name: audit-$1, namespace: default}
data:
  c.hcl: |
    listener "tcp" { tls_disable = 1
      address = "127.0.0.1:8200" }
    storage "raft" { path = "/data"
      node_id = "a" }
    api_addr = "http://127.0.0.1:8200"
    cluster_addr = "http://127.0.0.1:8201"
    seal "static" { current_key_id = "a"
      current_key = "file:///data/key" }
    audit "file" "only" { options { file_path = "$2" } }
    initialize "x" { request "m" { operation = "update"
      path = "sys/mounts/apps"
      data = { type = "kv" } } }
---
apiVersion: v1
kind: Pod
metadata: {name: audit-$1, namespace: default}
spec:
  volumes: [{name: c, configMap: {name: audit-$1}}, {name: d, emptyDir: {}}, {name: a, emptyDir: {medium: Memory, sizeLimit: 64Ki}}]
  containers:
  - name: openbao
    image: $(openbao_image)
    securityContext: {runAsUser: 0}
    volumeMounts: [{name: c, mountPath: /c}, {name: d, mountPath: /data}, {name: a, mountPath: /audit}]
    command: [sh, -c, "head -c 32 /dev/urandom > /data/key; $3"]
EOS
}

check_audit_blocked() {
  local kind want out probe
  at "start the two servers"
  audit_pod full /audit/a.log 'exec bao server -config=/c/c.hcl'
  audit_pod pipe stdout 'bao server -config=/c/c.hcl 2>/tmp/err | sleep 3600'
  # requests with a made-up token are refused (403) and audited; the first other answer is the blocked audit device.
  # One request without an answer can be a stall of the computer, so only a second one in a row counts as a hang.
  # shellcheck disable=SC2016 # it expands in the Pod's shell
  probe='export BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN=x BAO_MAX_RETRIES=0
i=0 late=0
while [ $i -lt 400 ]; do
  o=$(timeout 6 bao read sys/mounts 2>&1); r=$?
  case "$o" in *"permission denied"*|*"invalid token"*) i=$((i+1)) late=0; continue ;; esac
  case "$r$late" in 1240|1430) late=1 ;; *) break ;; esac
done
if [ $i = 400 ]; then echo blocked=never
elif [ $r = 124 ] || [ $r = 143 ]; then echo blocked=hang
else case "$o" in *"Code: 500"*) echo blocked=error ;; *) echo blocked=other ;; esac; fi
timeout 6 bao status 2>/dev/null | grep -qE "Sealed +false" && echo sealed=false || echo sealed=unknown'
  for kind in full pipe; do
    want=error
    [[ "${kind}" != pipe ]] || want=hang
    at "${kind}: a blocked audit device gives ${want}"
    run "${KCW[@]}" -n default wait "pod/audit-${kind}" --for=condition=Ready --timeout=60s
    sleep 4
    out=$(kcw -n default exec "audit-${kind}" -- sh -c "${probe}")
    [[ "${out}" == "blocked=${want}"$'\n'sealed=false ]] || wrong "${kind}: ${out//$'\n'/ }, want blocked=${want} sealed=false"
  done
}

# --- node-loss ----------------------------------------------------------------------------------------------------------------------
# to_operator TEXT: a line for the operator, on the script's own stderr (a check's output goes to its log).
to_operator() { printf '%s\n' "$*" >&"${operator_fd}"; }
# active_pod [SKIP]: the replica whose bao status says it is active; SKIP is not asked.
active_pod() {
  local i out
  for i in 0 1 2; do
    [[ "openbao-${i}" != "${1:-}" ]] || continue
    out=$(run_read timeout 10 "${KCW[@]}" -n "${ns}" exec "openbao-${i}" -- bao status 2>/dev/null) || true
    if grep -qE 'HA Mode +active' <<<"${out}"; then
      printf 'openbao-%s\n' "${i}"
      return 0
    fi
  done
  return 1
}
find_active() { active=$(active_pod "${1:-}"); }
pod_node() { kc -n "${ns}" get pod "$1" -o 'jsonpath={.spec.nodeName}'; }
node_ready() { kc get node "$1" -o 'jsonpath={.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null; }
node_is_ready() { [[ "$(node_ready "$1")" == True ]]; }
node_is_not_ready() {
  local status
  status=$(node_ready "$1") || return 1
  [[ "${status}" == False || "${status}" == Unknown ]]
}
# start_writes POD TOKEN_FILE: a loop inside POD writes one numbered made-up value a second and notes each acknowledged number with
# the time in /tmp/acked. It runs in the Pod so that a Kubernetes API that is away for a while does not count as the store being away.
start_writes() {
  # shellcheck disable=SC2016 # it expands in the Pod's shell
  kcw -n "${ns}" exec -i "$1" -- sh -c 'read -r BAO_TOKEN; export BAO_TOKEN; : >/tmp/acked
end=$(($(date +%s) + 3000)) n=0
while [ "$(date +%s)" -lt "$end" ]; do
  n=$((n + 1))
  timeout 5 bao kv put "apps/loss/n$n" "value=$n" && echo "$n $(date +%s)" >>/tmp/acked
  sleep 1
done >/dev/null 2>&1 </dev/null &' <"$2"
}
# acked POD: the acknowledged numbers so far, each with its time.
acked() { kcw -n "${ns}" exec "$1" -- cat /tmp/acked; }
# acked_at_least POD COUNT
acked_at_least() {
  local out
  out=$(acked "$1" 2>/dev/null) || return 1
  [[ "$(grep -c . <<<"${out}")" -ge "$2" ]]
}

# longest_gap: the longest time between two acknowledged writes in the copy ${work}/acked.
longest_gap() { awk 'NR > 1 && $2 - last > gap { gap = $2 - last } { last = $2 } END { print gap + 0 }' "${work}/acked"; }
# read_back POD TOKEN_FILE: every number in ${work}/acked reads back through POD.
read_back() {
  local numbers out n lost=''
  at "every acknowledged number reads back"
  mapfile -t numbers < <(cut -d' ' -f1 "${work}/acked")
  # shellcheck disable=SC2016 # it expands in the Pod's shell
  out=$(kcw -n "${ns}" exec -i "$1" -- sh -c 'read -r BAO_TOKEN; export BAO_TOKEN
for n in "$@"; do printf "%s %s\n" "$n" "$(bao kv get -field=value "apps/loss/n$n")"; done' sh "${numbers[@]}" <"$2")
  for n in "${numbers[@]}"; do
    grep -qx "${n} ${n}" <<<"${out}" || lost+=" ${n}"
  done
  [[ -z "${lost}" ]] || wrong "acknowledged writes are lost: number${lost}"
}

check_node_loss() {
  local active old node via='' i count gap
  at "find the active replica and its node"
  until_ok 30 find_active || wrong "no replica says it is active"
  old=${active}
  node=$(pod_node "${old}")
  for i in 0 1 2; do
    [[ "openbao-${i}" != "${old}" && "$(pod_node "openbao-${i}")" != "${node}" ]] || continue
    via="openbao-${i}"
    break
  done
  [[ -n "${via}" ]] || wrong "no replica runs on another node than ${node}"
  # only a worker of the trial's own kind cluster is ever stopped
  [[ -n "${lab}" || "${node}" =~ ^${CLUSTER}-worker[0-9]*$ ]] || wrong "the node ${node} is not a worker of the cluster ${CLUSTER}; it was not stopped"
  BAO_POD=${via} login "${ns}" bao-admin bao-admin "${work}/admin.loss"

  at "five writes are acknowledged through ${via}"
  start_writes "${via}" "${work}/admin.loss"
  until_ok 30 acked_at_least "${via}" 5

  printf '%s\n' "${node}" >"${work}/lost-node"
  if [[ -n "${lab}" ]]; then
    to_operator "node-loss: stop the machine ${node} now (docs/operations/operate.md, \"Try OpenBao on the lab\"). Waiting up to 10 minutes for NotReady."
    at "the node ${node} is NotReady within 10 minutes"
    until_ok 300 node_is_not_ready "${node}"
  else
    at "stop the node ${node}"
    run docker stop "${node}"
  fi

  # the Kubernetes API can be away for a minute too when a control-plane node is lost, so these wait longer than the 60 s below
  at "a new active replica"
  until_ok 90 find_active "${old}"
  at "writes are acknowledged again"
  until_ok 60 acked_at_least "${via}" 1
  count=$(acked "${via}" | grep -c .)
  until_ok 60 acked_at_least "${via}" $((count + 1))
  acked "${via}" >"${work}/acked"
  gap=$(longest_gap)
  ((gap <= 60)) || wrong "no write was acknowledged for ${gap} s, want 60 at most"

  read_back "${via}" "${work}/admin.loss"
  printf ' (%s s without an acknowledged write)' "${gap}" >"${work}/node-loss.note"
}

# --- update --------------------------------------------------------------------------------------------------------------------------
status_json() { kcw -n "${ns}" exec "$1" -- bao status -format=json 2>/dev/null; }
# says POD VERSION: the replica is unsealed and runs VERSION.
says() {
  local out
  out=$(status_json "$1") || return 1
  jq -e --arg v "$2" '.initialized and (.sealed | not) and .version == $v' <<<"${out}" >/dev/null
}
# caught_up POD: the replica has applied all that the active one had committed just before.
caught_up() {
  local active want have
  find_active || return 1
  want=$(status_json "${active}" | jq -r .raft_committed_index) || return 1
  have=$(status_json "$1" | jq -r .raft_applied_index) || return 1
  [[ "${want}" =~ ^[0-9]+$ && "${have}" =~ ^[0-9]+$ ]] && ((have >= want))
}
pod_uids() { kc -n "${ns}" get pods -l component=server -o 'jsonpath={range .items[*]}{.metadata.name}={.metadata.uid} {end}'; }

check_update() {
  local from=${OPENBAO_OLD_IMAGE_TAG%%@*} to=${OPENBAO_IMAGE_TAG%%@*} token="${work}/admin.update"
  local left=(openbao-0 openbao-1 openbao-2) rest pod role active uids now entry count gap out
  at "log in as the admin"
  login "${ns}" bao-admin bao-admin "${token}"
  for pod in "${left[@]}"; do
    at "${pod}: says ${from} before the update"
    until_ok 30 says "${pod}" "${from}"
  done
  at "three voters before the update"
  until_ok 60 three_voters "${token}"
  # in a Pod of its own: every replica is replaced
  at "start a Pod that writes"
  kc_write -n "${ns}" run writer "--image=$(openbao_image)" --restart=Never \
    --env=BAO_ADDR=http://openbao-active.openbao.svc:8200 --command -- sleep 3600
  run "${KCW[@]}" -n "${ns}" wait pod/writer --for=condition=Ready --timeout=120s
  start_writes writer "${token}"
  until_ok 30 acked_at_least writer 5

  at "upgrade the release from ${from} to ${to}"
  uids=$(pod_uids)
  image_tag=${OPENBAO_IMAGE_TAG}
  values_file "${ns}" 3 >"${work}/values-update.yaml"
  run helm --kubeconfig "${kubeconfig}" upgrade openbao openbao --repo https://openbao.github.io/openbao-helm \
    --version "${OPENBAO_CHART_VERSION}" --namespace "${ns}" --values "${work}/values-update.yaml"
  to_operator "update: the release is upgraded from ${from} to ${to}; waiting 20 s to see that no Pod restarts by itself"
  at "no Pod restarts by itself after the upgrade"
  sleep 20
  now=$(pod_uids)
  for entry in ${uids}; do
    [[ " ${now} " == *" ${entry} "* ]] || wrong "${entry%%=*} was replaced by the upgrade itself"
  done

  while ((${#left[@]})); do
    at "find the active replica"
    until_ok 30 find_active
    pod='' role=standby
    for entry in "${left[@]}"; do
      [[ "${entry}" == "${active}" ]] || { pod=${entry} && break; }
    done
    [[ -n "${pod}" ]] || pod=${active} role='the active one'
    at "${pod}: delete it (${role})"
    kc_write -n "${ns}" delete pod "${pod}" --wait=true
    at "${pod}: Ready again"
    until_ok 90 all_ready
    at "${pod}: unsealed and says ${to}"
    until_ok 60 says "${pod}" "${to}"
    at "${pod}: a voter in one cluster"
    until_ok 60 three_voters "${token}"
    until_ok 60 one_cluster
    at "${pod}: caught up with the active replica"
    until_ok 60 caught_up "${pod}"
    to_operator "update: ${pod} (${role}) replaced: ${from} -> ${to}"
    rest=()
    for entry in "${left[@]}"; do [[ "${entry}" == "${pod}" ]] || rest+=("${entry}"); done
    left=(${rest[@]+"${rest[@]}"})
  done

  at "writes are acknowledged after the update"
  count=$(acked writer | grep -c .)
  until_ok 60 acked_at_least writer $((count + 1))
  acked writer >"${work}/acked"
  gap=$(longest_gap)
  read_back writer "${token}"
  count=0
  for pod in openbao-0 openbao-1 openbao-2; do
    at "${pod}: says ${to} at the end"
    says "${pod}" "${to}"
    out=$(kcw -n "${ns}" exec "${pod}" -- bao status 2>/dev/null) || true
    ! grep -qE 'HA Mode +active' <<<"${out}" || count=$((count + 1))
  done
  at "one replica is active"
  [[ "${count}" == 1 ]] || wrong "${count} replicas say they are active, want one"
  at "the first value is still there"
  value_is "${ns}" "${token}" apps/shop/dev/db-password "${shop_value}" || wrong "the value written before the update is not there"
  printf ' (%s s at most between two acknowledged writes)' "${gap}" >"${work}/update.note"
}

# node_back RC: the node of node-loss comes back, also after a failure (RC). With RC 0 the three replicas must be one cluster again.
# It runs in the main shell, so it checks each step itself.
node_back() {
  local rc=$1 node
  [[ -s "${work}/lost-node" ]] || return 0
  node=$(<"${work}/lost-node")
  if [[ -n "${lab}" ]]; then
    to_operator "node-loss: start the machine ${node} again now. Waiting up to 10 minutes for Ready."
    if ! until_ok 300 node_is_ready "${node}"; then
      [[ "${rc}" != 0 ]] || at "the node ${node} was not Ready within 10 minutes"
      return 1
    fi
  elif ! run docker start "${node}"; then
    [[ "${rc}" != 0 ]] || at "start the node ${node}"
    return 1
  fi
  rm -f "${work}/lost-node"
  [[ "${rc}" == 0 ]] || return 0
  until_ok 150 one_cluster && return 0
  at "three replicas, unsealed, one cluster ID within 5 minutes of the node's return"
  return 1
}

# --- the run -----------------------------------------------------------------------------------------------------------------------
start_check() {
  current=$1
  : >"${work}/$1.why"
  "check_${1//-/_}" >"${work}/$1.log" 2>&1 &
  pids["$1"]=$!
}
finish_check() {
  local rc=0
  wait "${pids["$1"]}" || rc=$?
  unset "pids[$1]"
  [[ "$1" != node-loss ]] || node_back "${rc}" || rc=1
  if [[ "${rc}" == 0 ]]; then
    pass "$1$(cat "${work}/$1.note" 2>/dev/null || true)"
  else
    fail "$1: $(<"${work}/$1.why")"
    # without the empty lines: a server's answer has some, and its reason comes after them
    grep -v '^[[:space:]]*$' "${work}/$1.log" | tail -n 8 | redaction::stream | sed 's/^/    /' >&2
  fi
  return "${rc}"
}

volumes_left() {
  local out
  out=$(kc get pv -o json) || return 1
  jq -r --arg ns "${ns}" '.items[] | select(.spec.claimRef.namespace == $ns) | .metadata.name' <<<"${out}"
}
volumes_gone() {
  local left
  left=$(volumes_left) && [[ -z "${left}" ]]
}
# left_over WHAT: what the cleanup could not delete, and how to look at it.
left_over() {
  local k
  k="kubectl --kubeconfig $(display_path "${kubeconfig}")"
  alert "$1"
  alert "look with: ${k} get all,pvc -n ${ns}; ${k} get namespace ${ns} -o yaml; ${k} get pv | grep ${ns}/; ${k} get clusterrolebinding openbao-server-binding"
}
# remove_namespace: delete the namespace only when its label says this run made it: the release first (the chart has cluster-wide objects).
remove_namespace() {
  local owner volumes i since=${SECONDS} read_it='' bound
  # the API can be away for a minute when the lost machine held its address: ask again for two minutes
  for ((i = 0; i < 60 && SECONDS - since < 120; i++)); do
    if owner=$(kc get namespace "${ns}" --ignore-not-found -o 'jsonpath={.metadata.labels.orrery-run}'); then
      read_it=1
      break
    fi
    sleep 2
  done
  if [[ -z "${read_it}" ]]; then
    left_over "cannot read the namespace ${ns}; it may be left, with its Helm release openbao"
    return 0
  fi
  [[ "${owner}" == "${ORRERY_RUN_ID}" ]] || return 0
  run helm --kubeconfig "${kubeconfig}" uninstall openbao --namespace "${ns}" --ignore-not-found --wait --timeout 120s ||
    left_over "the Helm release openbao in ${ns} was not uninstalled; cluster-wide objects of it may be left"
  if run "${KCW[@]}" delete namespace "${ns}" --wait=true --timeout=300s; then
    # a helm that was stopped in its install can have made this one after the uninstall
    bound=$(kc get clusterrolebinding openbao-server-binding --ignore-not-found -o 'jsonpath={.subjects[*].namespace}') || bound=${ns}
    [[ " ${bound} " != *" ${ns} "* ]] || left_over "the ClusterRoleBinding openbao-server-binding may be left"
    until_ok 150 volumes_gone && return 0
    volumes=$(volumes_left) || volumes="(could not be listed)"
    left_over "the namespace ${ns} is deleted, but these volumes are left: ${volumes//$'\n'/ }"
  else
    left_over "the namespace ${ns} was not deleted, and its volumes may be left"
  fi
}

# stop_tree PID: end a background job of this script and everything it started, and wait until all are gone (a helm that lives on would
# make objects after the cleanup).
stop_tree() {
  local pid i tree=("$1") next=("$1") found
  while ((${#next[@]})); do
    mapfile -t found < <(for pid in "${next[@]}"; do pgrep -P "${pid}" || true; done)
    next=(${found[@]+"${found[@]}"})
    tree+=(${found[@]+"${found[@]}"})
  done
  for pid in "${tree[@]}"; do kill "${pid}" 2>/dev/null || true; done
  wait "$1" 2>/dev/null || true
  for pid in "${tree[@]:1}"; do
    for ((i = 0; i < 100; i++)); do
      kill -0 "${pid}" 2>/dev/null || break
      sleep 0.2
    done
    kill -KILL "${pid}" 2>/dev/null || true
  done
}

# The exit hook: stop what runs in the background, then delete what this run made: the clusters (a marker file each), or the namespace.
stop_trial() {
  local pid cluster
  for pid in ${pids[@]+"${pids[@]}"} ${restore_pid:-} $(cat "${work}/port-forward.pid" 2>/dev/null); do
    [[ "${pid}" =~ ^[0-9]+$ && "${pid}" -gt 1 ]] || continue
    stop_tree "${pid}"
  done
  if [[ -n "${lab}" ]]; then
    [[ ! -s "${work}/lost-node" ]] || alert "the machine $(<"${work}/lost-node") may still be stopped: start it"
    remove_namespace
    return 0
  fi
  for cluster in "${CLUSTER}" "${RESTORE_CLUSTER}"; do
    [[ -e "${work}/made-${cluster}" ]] || continue
    run kind delete cluster --name "${cluster}" --kubeconfig "${work}/kubeconfig-delete" ||
      alert "the cluster ${cluster} was not deleted; run: kind delete cluster --name ${cluster}"
  done
}

# lab_start: the guards of --lab, the question, and the namespace of the run. Nothing is made before the answer.
lab_start() {
  local nodes found
  kubeconfig="$(orrery_state_dir)/kubeconfig"
  need_cluster "${kubeconfig}"
  use_kubeconfig "${kubeconfig}"
  nodes=$(kc get nodes -o json)
  nodes=$(jq '[.items[] | select(.spec.unschedulable != true)
    | select(any(.spec.taints[]?; .effect == "NoSchedule" or .effect == "NoExecute") | not)
    | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | length' <<<"${nodes}")
  [[ "${nodes}" -ge 3 ]] ||
    die "${G_FAIL} the trial needs three Ready nodes that accept Pods, found ${nodes}; nothing was touched" 2
  found=$(kc get namespace "${ns}" --ignore-not-found -o name)
  [[ -z "${found}" ]] ||
    die "${G_FAIL} the namespace ${ns} exists already; nothing was touched (look: kubectl --kubeconfig $(display_path "${kubeconfig}") get all,pvc -n ${ns})" 2
  info "it creates the namespace ${ns} on the ${ORRERY_ENV} cluster, with the Helm release openbao (3 replicas, 1Gi volume each, one ClusterRoleBinding) and made-up values"
  info "at the end it deletes that release, the namespace and its volumes"
  [[ -z "${wanted["node-loss"]:-}" ]] || info "node-loss asks you to stop one machine and to start it again; the script stops none"
  if dry; then
    summary "dry-run: nothing was made and no check ran"
    exit 0
  fi
  confirm "Run the OpenBao trial on the ${ORRERY_ENV} cluster?"
  work=$(make_private_dir)
  cleanup_add "${work}"
  exit_hook_add stop_trial
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n  labels: {orrery-run: "%s"}\n' "${ns}" "${ORRERY_RUN_ID}" |
    kc_write create -f -
}

# kind_start: the trial's own cluster; node-loss needs three workers.
kind_start() {
  local cluster existing create
  existing=$(run_read kind get clusters) || die "kind could not list its clusters (is docker running?)"
  for cluster in "${CLUSTER}" "${RESTORE_CLUSTER}"; do
    ! grep -qxF "${cluster}" <<<"${existing}" ||
      die "${G_FAIL} a kind cluster named ${cluster} exists already; nothing was touched (delete it with: kind delete cluster --name ${cluster})" 2
  done

  work=$(make_private_dir)
  cleanup_add "${work}"
  kubeconfig="${work}/kubeconfig"
  restore_create=(kind create cluster --name "${RESTORE_CLUSTER}" --kubeconfig "${work}/kubeconfig-restore" --wait 60s)
  create=(kind create cluster --name "${CLUSTER}" --kubeconfig "${kubeconfig}" --wait 60s)
  if [[ -n "${wanted["node-loss"]:-}" ]]; then
    printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes: [{role: control-plane}, {role: worker}, {role: worker}, {role: worker}]\n' >"${work}/kind.yaml"
    create+=(--config "${work}/kind.yaml")
  fi
  if dry; then
    run "${create[@]}"
    [[ -z "${wanted["snapshot"]:-}" ]] || run "${restore_create[@]}"
    summary "dry-run: no cluster was made and no check ran"
    exit 0
  fi
  exit_hook_add stop_trial
  : >"${work}/made-${CLUSTER}"
  run "${create[@]}"
  use_kubeconfig "${kubeconfig}"
  need_cluster "${kubeconfig}"
}

refuse_root
if [[ -n "${lab}" ]]; then
  need_cmd kubectl helm jq pgrep
else
  need_cmd kind kubectl helm jq curl pgrep
  [[ -z "${wanted["node-loss"]:-}" ]] || need_cmd docker
fi
run_banner "openbao-trial"
env_lock openbao-trial
exec {operator_fd}>&2
restore_pid=''
if [[ -n "${lab}" ]]; then lab_start; else kind_start; fi

head -c 32 /dev/urandom >"${work}/key"
shop_value=$(random_value)
pay_value=$(random_value)
redaction::add "${shop_value}" "${pay_value}"

start_check first-start
if ! finish_check first-start; then
  # the cleanup takes the Pods away, so their state is shown now
  {
    kc -n "${ns}" get pods -o wide || true
    kc -n "${ns}" get events --field-selector=type=Warning --sort-by=.lastTimestamp | tail -n 6 || true
  } 2>&1 | redaction::stream | sed 's/^/    /' >&2
  for name in "${CHECKS[@]:1}"; do
    [[ -z "${wanted["${name}"]:-}" ]] || alert "${name}: not run, first-start failed"
  done
  summary
fi
# node-loss takes a node away, so it runs alone, and audit-blocked (which else starts early: it takes long) after it
[[ -z "${wanted["audit-blocked"]:-}" || -n "${wanted["node-loss"]:-}" ]] || start_check audit-blocked
if [[ -n "${wanted["snapshot"]:-}" ]]; then
  : >"${work}/made-${RESTORE_CLUSTER}"
  _print_cmd "${restore_create[@]}"
  # not through run: the pid must be kind's own, so that the exit hook can stop it
  "${restore_create[@]}" >"${work}/restore-cluster.log" 2>&1 &
  restore_pid=$!
fi
# these two change the store all the others use, so each runs alone
for name in recovery-keys restart-all; do
  [[ -n "${wanted["${name}"]:-}" ]] || continue
  start_check "${name}"
  finish_check "${name}" || true
done
for name in config-job external-secrets port-forward; do
  [[ -z "${wanted["${name}"]:-}" ]] || start_check "${name}"
done
if [[ -n "${wanted["snapshot"]:-}" ]]; then
  rc=0
  wait "${restore_pid}" || rc=$?
  restore_pid=''
  if [[ "${rc}" == 0 ]]; then
    start_check snapshot
  else
    fail "snapshot: the second cluster was not made"
    tail -n 4 "${work}/restore-cluster.log" >&2
  fi
fi
for name in snapshot config-job external-secrets port-forward; do
  [[ -z "${pids["${name}"]:-}" ]] || finish_check "${name}" || true
done
if [[ -n "${wanted["update"]:-}" ]]; then
  start_check update
  finish_check update || true
fi
if [[ -n "${wanted["node-loss"]:-}" ]]; then
  start_check node-loss
  finish_check node-loss || true
  [[ -z "${wanted["audit-blocked"]:-}" ]] || start_check audit-blocked
fi
[[ -z "${pids["audit-blocked"]:-}" ]] || finish_check audit-blocked || true
summary
