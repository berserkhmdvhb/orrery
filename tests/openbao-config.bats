#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# OpenBao's policies and login roles as files: scripts/openbao-render.sh (projects.yaml to gitops/openbao/generated/), scripts/openbao-apply.sh
# (what the config job runs, against a bao stub) and the job's manifests. What OpenBao itself refuses was measured on kind
# (records/findings.md, "bao-config can give itself everything"): a stub cannot show it.

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  stub_path "${BATS_TEST_DIRNAME}/stubs/bao"
  unset CI GITHUB_ACTIONS NO_COLOR DRY_RUN BAO_TOKEN
  R="${ROOT}/scripts/openbao-render.sh"
  A="${ROOT}/scripts/openbao-apply.sh"
  J="${ROOT}/gitops/openbao/config-job.yaml"
  export HOME="${BATS_TEST_TMPDIR}/home" TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  export STUB_BAO_DIR="${BATS_TEST_TMPDIR}/bao" STUB_BAO_TOKEN=s.stub-secret-token
  mkdir -p "${HOME}" "${TMPDIR}" "${STUB_BAO_DIR}/policies" "${STUB_BAO_DIR}/roles"
  # what a first start leaves
  for n in bao-admin bao-config bao-config-check default root; do echo "# ${n}" >"${STUB_BAO_DIR}/policies/${n}"; done
  for n in bao-admin bao-config bao-config-check; do echo '{}' >"${STUB_BAO_DIR}/roles/${n}"; done
  echo stub-jwt >"${BATS_TEST_TMPDIR}/jwt"
  : >"${BATS_TEST_TMPDIR}/calls"
}

# files PROJECTS_FILE: render it and lay the ConfigMap's keys out as the kubelet mounts them, in ${F}.
files() {
  local k
  "${R}" -q "$1" "${BATS_TEST_TMPDIR}/gen"
  F="${BATS_TEST_TMPDIR}/files"
  rm -rf "${F:?}"
  mkdir -p "${F}"
  while IFS= read -r k; do
    yq -o=json "${BATS_TEST_TMPDIR}/gen/config-files.yaml" | jq -j --arg k "${k}" '.data[$k]' >"${F}/${k}"
  done < <(yq -r '.data | keys | .[]' "${BATS_TEST_TMPDIR}/gen/config-files.yaml")
}
# names DIR [PATTERN]: the file names in DIR, one line, sorted.
names() { find "$1" -mindepth 1 -name "${2:-*}" -printf '%f\n' | LC_ALL=C sort | tr '\n' ' '; }
two() { files "${BATS_TEST_DIRNAME}/fixtures/openbao-config/two-projects.yaml"; }
# projects LINE...: a projects file from the lines, in ${P}.
projects() {
  P="${BATS_TEST_TMPDIR}/projects.yaml"
  printf '%s\n' "$@" >"${P}"
}
# apply [--check]: as the Job does it; --check as the CronJob does it, with the role that only reads.
apply() {
  local role=bao-config
  [[ "${1:-}" != --check ]] || role=bao-config-check
  run --separate-stderr sh "${A}" "$@" "${F}" "${BATS_TEST_TMPDIR}/jwt" "${role}"
}
state() { (cd "${STUB_BAO_DIR}" && find . -type f | LC_ALL=C sort | xargs sha256sum); }
changes() { grep -E '^(policy (write|delete)|write auth/kubernetes/role|delete )' "${BATS_TEST_TMPDIR}/calls" || true; }

@test "two projects with two environments each give eight policies (app and database), and each names one path" {
  local n
  two
  [ "$(head -n 1 "${F}/index")" = "count 8" ]
  [ "$(names "${F}" '*.hcl' | wc -w)" -eq 8 ]
  for n in shop pay-api; do
    for e in dev prod; do
      [ "$(cat "${F}/app-${n}-${e}.hcl")" = "path \"apps/data/${n}/${e}/*\" { capabilities = [\"read\"] }" ]
      [ "$(cat "${F}/app-${n}-${e}-db.hcl")" = "path \"apps/data/${n}/${e}/db-password\" { capabilities = [\"read\"] }" ]
      [ "$(jq -cS . "${F}/app-${n}-${e}.role.json")" = "{\"audience\":\"openbao\",\"bound_service_account_names\":[\"external-secrets\"],\"bound_service_account_namespaces\":[\"${n}-${e}\"],\"token_max_ttl\":\"10m\",\"token_policies\":[\"app-${n}-${e}\"],\"token_ttl\":\"10m\"}" ]
      [ "$(jq -r '.bound_service_account_namespaces | join(",")' "${F}/app-${n}-${e}-db.role.json")" = "${n}-${e}-db" ]
    done
  done
}

@test "a service without a database gets no database role" {
  projects 'services:' '  - {name: shop, environments: [dev], database: false}'
  files "${P}"
  [ "$(cat "${F}/index")" = "count 1"$'\n'"app-shop-dev" ]
}

@test "an empty list renders an index with count 0, which marks the set as complete" {
  projects 'services: []'
  files "${P}"
  [ "$(cat "${F}/index")" = "count 0" ]
}

@test "a service name with a slash, a star or a plus is refused" {
  local bad
  for bad in 'sh/op' 'sh*' 'sh+' 'Shop' '-shop' 'shop-' 'a b' 'a.b' '' "$(printf 'a%.0s' {1..41})"; do
    projects 'services:' "  - {name: \"${bad}\", environments: [dev], database: false}"
    run "${R}" "${P}" "${BATS_TEST_TMPDIR}/gen"
    [ "${status}" -eq 2 ] || { echo "${bad}: ${status} ${output}"; false; }
    [[ "${output}" == *"entry 1"* ]] || { echo "${bad}: ${output}"; false; }
    projects 'services:' "  - {name: shop, environments: [\"${bad}\"], database: false}"
    run "${R}" "${P}" "${BATS_TEST_TMPDIR}/gen"
    [ "${status}" -eq 2 ] || { echo "env ${bad}: ${status} ${output}"; false; }
    [[ "${output}" == *"service shop"* ]]
  done
  [ ! -e "${BATS_TEST_TMPDIR}/gen" ]
}

@test "a wrong shape is refused: no list, an unknown or missing key, database not a boolean, a name that is not a string" {
  local bad
  for bad in '' 'services:' 'service: []' 'services: {}' 'services: [{name: a, environments: [d]}]' \
    'services: [{name: a, environments: [d], database: false, extra: 1}]' 'services: [{name: a, environments: [d], database: "yes"}]' \
    'services: [{name: a, environments: [], database: false}]' 'services: [{name: 7, environments: [d], database: false}]' 'services: ['; do
    projects "${bad}"
    run "${R}" "${P}" "${BATS_TEST_TMPDIR}/gen"
    [ "${status}" -eq 2 ] || { echo "${bad}: ${status} ${output}"; false; }
  done
  [ ! -e "${BATS_TEST_TMPDIR}/gen" ]
}

@test "two entries that give the same name are refused" {
  projects 'services:' '  - {name: a-b, environments: [c], database: false}' '  - {name: a, environments: [b-c], database: false}'
  run "${R}" "${P}" "${BATS_TEST_TMPDIR}/gen"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"app-a-b-c"* && "${output}" == *"service a-b"* && "${output}" == *"service a,"* ]]
  projects 'services:' '  - {name: a, environments: [b, b-db], database: true}'
  run "${R}" "${P}" "${BATS_TEST_TMPDIR}/gen"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"app-a-b-db"* ]]
}

@test "a namespace over 63 characters is refused" {
  local n
  n="$(printf 'a%.0s' {1..40})"
  projects 'services:' "  - {name: ${n}, environments: [$(printf 'b%.0s' {1..23})], database: false}"
  run "${R}" "${P}" "${BATS_TEST_TMPDIR}/gen"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"63"* ]]
}

@test "the generated files are up to date" {
  run "${R}" --check
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "--check of the render fails on a stale file and writes nothing" {
  projects 'services:' '  - {name: shop, environments: [dev], database: false}'
  run "${R}" "${P}" "${BATS_TEST_TMPDIR}/gen"
  [ "${status}" -eq 0 ]
  echo '# by hand' >>"${BATS_TEST_TMPDIR}/gen/config-files.yaml"
  run "${R}" --check "${P}" "${BATS_TEST_TMPDIR}/gen"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"# by hand"* ]]
  [ "$(tail -n 1 "${BATS_TEST_TMPDIR}/gen/config-files.yaml")" = '# by hand' ]
}

@test "the script ConfigMap holds scripts/openbao-apply.sh as it is" {
  [ -s "${A}" ]
  [ "$(yq -r '.data["openbao-apply.sh"]' "${ROOT}/gitops/openbao/generated/config-script.yaml")" = "$(cat "${A}")" ]
}

@test "the job writes each policy and role once, and a second run changes nothing" {
  two
  apply
  [ "${status}" -eq 0 ] || { echo "${output} ${stderr}"; false; }
  [ "$(names "${STUB_BAO_DIR}/policies" 'app-*' | wc -w)" -eq 8 ]
  [ "$(names "${STUB_BAO_DIR}/roles" 'app-*' | wc -w)" -eq 8 ]
  : >"${BATS_TEST_TMPDIR}/calls"
  apply
  [ "${status}" -eq 0 ]
  [ -z "$(changes)" ]
  apply --check
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "the job removes an app- policy that has no file any more, and leaves every other policy alone" {
  two
  apply
  echo '# hand made' >"${STUB_BAO_DIR}/policies/other"
  echo '{}' >"${STUB_BAO_DIR}/roles/other"
  echo '# app without the hyphen' >"${STUB_BAO_DIR}/policies/apple"
  projects 'services:' '  - {name: shop, environments: [dev, prod], database: true}'
  files "${P}"
  apply
  [ "${status}" -eq 0 ] || { echo "${output} ${stderr}"; false; }
  [ "$(names "${STUB_BAO_DIR}/policies")" = "app-shop-dev app-shop-dev-db app-shop-prod app-shop-prod-db apple bao-admin bao-config bao-config-check bao-snapshot default other root " ]
  [ "$(names "${STUB_BAO_DIR}/roles")" = "app-shop-dev app-shop-dev-db app-shop-prod app-shop-prod-db bao-admin bao-config bao-config-check bao-snapshot other " ]
  [ "$(cat "${STUB_BAO_DIR}/policies/other")" = '# hand made' ]
  projects 'services: []'
  files "${P}"
  apply
  [ "${status}" -eq 0 ]
  [ "$(names "${STUB_BAO_DIR}/policies")" = "apple bao-admin bao-config bao-config-check bao-snapshot default other root " ]
}

@test "it never deletes a value" {
  two
  apply
  projects 'services: []'
  files "${P}"
  apply
  [ "${status}" -eq 0 ]
  run grep -E 'apps/|platform/|(^| )kv ' "${BATS_TEST_TMPDIR}/calls"
  [ "${status}" -eq 1 ]
  run grep -E '(apps|platform)/(data|metadata)|bao kv' <(grep -v '^ *#' "${A}" | grep -v '^  ')
  [ "${status}" -eq 1 ]
}

@test "it stops without a change when a file can't be read" {
  two
  apply
  local before
  before="$(state)"
  projects 'services: []'
  files "${P}"
  two
  chmod 000 "${F}/app-shop-prod.role.json"
  : >"${BATS_TEST_TMPDIR}/calls"
  apply
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *app-shop-prod.role.json*"nothing was changed"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
  [ "$(state)" = "${before}" ]
}

@test "a missing folder, a missing index or a count that differs stops without a change" {
  two
  apply
  local before how
  before="$(state)"
  for how in 'rm -r "${F}"' 'rm "${F}/index"' 'echo "count 3" >"${F}/index"' ': >"${F}/index"' 'sed -i 1d "${F}/index"' \
    'sed -i "\$d" "${F}/index"' 'echo "count 0" >"${F}/index"' 'rm "${F}/app-shop-dev.hcl"' ': >"${F}/app-shop-dev.hcl"' \
    'printf "count 1\nbao-admin\n" >"${F}/index"'; do
    two
    eval "${how}"
    : >"${BATS_TEST_TMPDIR}/calls"
    apply
    [ "${status}" -eq 2 ] || { echo "${how}: ${status} ${output} ${stderr}"; false; }
    [ ! -s "${BATS_TEST_TMPDIR}/calls" ] || { echo "${how}"; false; }
  done
  [ "$(state)" = "${before}" ]
}

@test "it stops when a list cannot be read or does not show its own role" {
  two
  STUB_BAO_FAIL='list -format=json auth' apply
  [ "${status}" -eq 2 ]
  [ -z "$(changes)" ]
  rm "${STUB_BAO_DIR}/roles/bao-config"
  apply
  [ "${status}" -eq 2 ]
  [ -z "$(changes)" ]
}

@test "--check prints each difference, exits 1 and changes nothing" {
  two
  apply
  echo 'path "*" { capabilities = ["read"] }' >"${STUB_BAO_DIR}/policies/app-shop-dev"
  jq '.token_policies = ["bao-admin"]' "${STUB_BAO_DIR}/roles/app-shop-prod" >"${BATS_TEST_TMPDIR}/r"
  cp "${BATS_TEST_TMPDIR}/r" "${STUB_BAO_DIR}/roles/app-shop-prod"
  jq '.bound_service_account_namespace_selector = "{}"' "${STUB_BAO_DIR}/roles/app-pay-api-dev" >"${BATS_TEST_TMPDIR}/r"
  cp "${BATS_TEST_TMPDIR}/r" "${STUB_BAO_DIR}/roles/app-pay-api-dev"
  rm "${STUB_BAO_DIR}/policies/app-pay-api-prod"
  echo x >"${STUB_BAO_DIR}/policies/app-stray"
  echo '{}' >"${STUB_BAO_DIR}/roles/app-stray"
  local before
  before="$(state)"
  : >"${BATS_TEST_TMPDIR}/calls"
  apply --check
  [ "${status}" -eq 1 ]
  [ "$(LC_ALL=C sort <<<"${output}")" = "policy app-pay-api-prod: missing
policy app-shop-dev: differs
policy app-stray: has no file
role app-pay-api-dev: differs
role app-shop-prod: differs
role app-stray: has no file" ]
  [ -z "$(changes)" ]
  [ "$(state)" = "${before}" ]
  apply
  [ "${status}" -eq 0 ]
  apply --check
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "no token in any output, also with the shell's trace on failure" {
  two
  local fail want
  for fail in '' 'policy write' 'list -format=json sys' 'write auth/kubernetes/role/' 'token revoke'; do
    case "${fail}" in '') want=0 ;; 'token revoke') want=0 ;; 'policy write') want=1 ;; list*) want=2 ;; *) want=1 ;; esac
    rm "${STUB_BAO_DIR}"/policies/app-* "${STUB_BAO_DIR}"/roles/app-* 2>/dev/null || true
    : >"${BATS_TEST_TMPDIR}/calls"
    STUB_BAO_FAIL="${fail}" run sh -x "${A}" "${F}" "${BATS_TEST_TMPDIR}/jwt" bao-config
    [ "${status}" -eq "${want}" ] || { echo "${fail}: ${status} ${output}"; false; }
    [[ "${output}" != *stub-secret-token* && "${output}" != *stub-jwt* ]] || { echo "${fail}: ${output}"; false; }
    grep -q '^write -field=token auth/kubernetes/login role=bao-config jwt=@' "${BATS_TEST_TMPDIR}/calls"
    grep -qx 'token revoke -self' "${BATS_TEST_TMPDIR}/calls" || { echo "${fail}: no revoke"; false; }
  done
  run grep -E 'stub-secret-token|stub-jwt' "${BATS_TEST_TMPDIR}/calls"
  [ "${status}" -eq 1 ]
  [ -z "$(ls "${TMPDIR}")" ]
}

@test "a written role that reads back differently stops the job before the next role" {
  two
  STUB_BAO_EXTRA_FIELD=1 apply
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"the role app-pay-api-dev reads back differently: update expect_role in scripts/openbao-render.sh"* ]]
  [ "$(grep -c '^write auth/kubernetes/role/' "${BATS_TEST_TMPDIR}/calls")" -eq 1 ]
}

@test "the script logs in with the role it is given" {
  two
  apply
  : >"${BATS_TEST_TMPDIR}/calls"
  apply --check
  [ "${status}" -eq 0 ] || { echo "${output} ${stderr}"; false; }
  grep -q '^write -field=token auth/kubernetes/login role=bao-config-check ' "${BATS_TEST_TMPDIR}/calls"
}

@test "Argo CD always calls a CronJob Healthy, so a failed comparison never blocks the sync that repairs it" {
  local lua
  lua="$(yq '.configs.cm["resource.customizations.health.batch_CronJob"]' "${ROOT}/gitops/values/argocd.yaml")"
  [[ "${lua}" == *'hs.status = "Healthy"'* && "${lua}" == *'return hs'* ]]
  [ "$(grep -c 'hs.status' <<<"${lua}")" -eq 1 ]
  grep -q 'KubeJobFailed' "${ROOT}/gitops/values/argocd.yaml"
}

# job QUERY: from each of the two Pod specs of config-job.yaml (the Job's and the CronJob's).
pods() { yq -N "(select(.kind == \"Job\") | .spec.template, select(.kind == \"CronJob\") | .spec.jobTemplate.spec.template) | $1" "${J}"; }

@test "the job runs after each sync and the comparison weekly, with --check" {
  [ "$(yq -N 'select(.kind == "Job") | .metadata.annotations["argocd.argoproj.io/hook"] + " " + .metadata.annotations["argocd.argoproj.io/hook-delete-policy"]' "${J}")" = "PostSync BeforeHookCreation" ]
  [[ "$(yq -N 'select(.kind == "CronJob") | .spec.schedule' "${J}")" =~ ^[0-9]+\ [0-9]+\ \*\ \*\ [0-6]$ ]]
  [ "$(yq -N 'select(.kind == "Job") | .spec.template.spec.containers[0].command | join(" ")' "${J}")" = "sh /script/openbao-apply.sh /files /var/run/secrets/openbao/token bao-config" ]
  [ "$(yq -N 'select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.containers[0].command | join(" ")' "${J}")" = "sh /script/openbao-apply.sh --check /files /var/run/secrets/openbao/token bao-config-check" ]
}

@test "both Pods: their own ServiceAccount, a 10-minute token of audience openbao, the CA only, restricted, the pinned image, no CPU limit" {
  local image q
  image="ghcr.io/openbao/openbao:$(yq '.server.image.tag' "${ROOT}/gitops/values/openbao.yaml")"
  [ "$(pods '.spec.serviceAccountName' | tr '\n' ' ')" = "bao-config bao-config-check " ]
  for q in '.metadata.labels["app.kubernetes.io/name"] == "bao-config"' '.spec.serviceAccountName | test("^bao-config(-check)?$")' \
    '.spec.automountServiceAccountToken == false' '.spec.securityContext.runAsNonRoot == true' \
    '.spec.securityContext.seccompProfile.type == "RuntimeDefault"' '.spec.containers[0].securityContext.allowPrivilegeEscalation == false' \
    '.spec.containers[0].securityContext.readOnlyRootFilesystem == true' '.spec.containers[0].securityContext.capabilities.drop[0] == "ALL"' \
    ".spec.containers[0].image == \"${image}\"" '.spec.containers[0].resources.limits.memory != null' '.spec.containers[0].resources.limits.cpu == null' \
    '.spec.containers[0].resources.requests.cpu != null' '.spec.containers[0].resources.requests.memory != null' \
    '(.spec.volumes[] | select(.projected) | .projected.sources[0].serviceAccountToken | .audience + " " + .expirationSeconds) == "openbao 600"' \
    '(.spec.volumes[] | select(.secret) | .secret.secretName + " " + (.secret.items | map(.key) | join(","))) == "openbao-tls ca.crt"' \
    '(.spec.containers[0].env[] | select(.name == "BAO_ADDR") | .value) == "https://openbao-active.openbao.svc:8200"'; do
    [ "$(pods "${q}" | tr '\n' ' ')" = "true true " ] || { echo "${q}"; false; }
  done
}

@test "the job's Pods may send to DNS and to OpenBao only, and receive nothing" {
  local p='select(.kind == "NetworkPolicy")'
  [ "$(yq -N "${p} | .spec.podSelector.matchLabels[\"app.kubernetes.io/name\"]" "${J}")" = bao-config ]
  [ "$(yq -N "${p} | .spec.policyTypes | join(\",\")" "${J}")" = "Ingress,Egress" ]
  [ "$(yq -N "${p} | .spec.ingress // \"none\"" "${J}")" = none ]
  [ "$(yq -o=json -I=0 "${p} | .spec.egress" "${J}" | grep .)" = '[{"to":[{"namespaceSelector":{"matchLabels":{"kubernetes.io/metadata.name":"kube-system"}},"podSelector":{"matchLabels":{"k8s-app":"kube-dns"}}}],"ports":[{"protocol":"UDP","port":53},{"protocol":"TCP","port":53}]},{"to":[{"podSelector":{"matchLabels":{"app.kubernetes.io/name":"openbao"}}}],"ports":[{"protocol":"TCP","port":8200}]}]' ]
}

@test "the Application applies gitops/openbao and generated/, and not projects.yaml" {
  local a="${ROOT}/gitops/apps/templates/openbao.yaml"
  [ "$(yq '.spec.sources[] | select(.path) | (.directory.recurse | tostring) + " " + .directory.exclude' "${a}")" = "true projects.yaml" ]
}

# init NAME: the data of the request NAME in the first-start block.
init() {
  yq 'select(.kind == "ConfigMap") | .data["initialize.hcl"]' "${ROOT}/gitops/openbao/initialize.yaml" |
    awk -v n="$1" '$1 == "request" { on = ($2 == "\"" n "\"") } on'
}

# policy_of REQUEST: the policy text of the first-start request.
policy_of() { printf '%b' "$(init "$1" | sed -n 's/^ *data = { policy = "\(.*\)" }$/\1/p' | sed 's/\\"/"/g')"; }
# paths_of POLICY: each path with its capabilities, one per line.
paths_of() { awk '/^path /{ p = $2 } /capabilities/ { match($0, /\[[^]]*\]/); print p, substr($0, RSTART, RLENGTH) }' <<<"$1" | tr -d '"'; }
# allowed_of POLICY: each line of each allowed_parameters block, after its path.
allowed_of() { awk '/^path /{ p = $2; on = 0 } on && /^ *}/{ on = 0 } on { sub(/^ */, ""); print p, $0 } /allowed_parameters/{ on = 1 }' <<<"$1" | tr -d '"'; }

@test "the first start makes bao-config and bao-config-check, each for its own account only" {
  local r n
  for n in config check; do
    r="$(init "${n}-role")"
    local name=bao-config
    [[ "${n}" == config ]] || name=bao-config-check
    grep -q "path = \"auth/kubernetes/role/${name}\"" <<<"${r}"
    for l in "bound_service_account_names = [\"${name}\"]" 'bound_service_account_namespaces = ["openbao"]' 'audience = "openbao"' \
      "token_policies = [\"${name}\"]" 'token_ttl = "10m"' 'token_max_ttl = "10m"'; do
      grep -qF "${l}" <<<"${r}" || { echo "${name}: ${l}"; false; }
    done
  done
}

@test "bao-config's policy names app- paths only, and bao-config-check's can only read and list them" {
  [ "$(paths_of "$(policy_of config-policy)")" = 'sys/policies/acl [list]
sys/policies/acl/app-* [create,read,update,delete]
auth/kubernetes/role [list]
auth/kubernetes/role/app-* [create,read,update,delete]
sys/policies/acl/bao-snapshot [create,read,update,delete]
auth/kubernetes/role/bao-snapshot [create,read,update,delete]' ]
  [ "$(paths_of "$(policy_of check-policy)")" = 'sys/policies/acl [list]
sys/policies/acl/app-* [read]
auth/kubernetes/role [list]
auth/kubernetes/role/app-* [read]
sys/policies/acl/bao-snapshot [read]
auth/kubernetes/role/bao-snapshot [read]' ]
  [[ "$(policy_of config-policy)$(policy_of check-policy)" != *sudo* ]]
  # what bao-config's two role paths may give a role
  [ "$(allowed_of "$(policy_of config-policy)")" = 'auth/kubernetes/role/app-* bound_service_account_names = [[external-secrets]]
auth/kubernetes/role/app-* bound_service_account_namespaces = []
auth/kubernetes/role/app-* audience = [openbao]
auth/kubernetes/role/app-* token_policies = []
auth/kubernetes/role/app-* token_ttl = [600]
auth/kubernetes/role/app-* token_max_ttl = [600]
auth/kubernetes/role/bao-snapshot bound_service_account_names = [[bao-snapshot]]
auth/kubernetes/role/bao-snapshot bound_service_account_namespaces = [[openbao]]
auth/kubernetes/role/bao-snapshot audience = [openbao]
auth/kubernetes/role/bao-snapshot token_policies = [[bao-snapshot]]
auth/kubernetes/role/bao-snapshot token_ttl = [600]
auth/kubernetes/role/bao-snapshot token_max_ttl = [600]' ]
}

@test "the runbook reads the audit log of all three replicas, and removes a failed comparison after the repair" {
  local d="${ROOT}/docs/operations/openbao.md"
  grep -q 'for i in 0 1 2; do kubectl -n openbao logs openbao-$i -c openbao' "${d}"
  grep -q 'kubectl -n openbao delete job' "${d}"
}

@test "an add-on gets one role, for its ServiceAccount and namespace, that reads only its own path under platform/" {
  projects 'services:' '  - {name: app, environments: [local], database: false, namespace: app}' 'addons:' \
    '  - {name: monitoring, namespace: monitoring, serviceAccount: external-secrets}' \
    '  - {name: velero, namespace: velero, serviceAccount: external-secrets}'
  files "${P}"
  [ "$(cat "${F}/index")" = "count 3"$'\n'"app-app-local"$'\n'"app-monitoring"$'\n'"app-velero" ]
  for n in monitoring velero; do
    [ "$(cat "${F}/app-${n}.hcl")" = "path \"platform/data/${n}/*\" { capabilities = [\"read\"] }" ]
    [ "$(jq -cS . "${F}/app-${n}.role.json")" = "{\"audience\":\"openbao\",\"bound_service_account_names\":[\"external-secrets\"],\"bound_service_account_namespaces\":[\"${n}\"],\"token_max_ttl\":\"10m\",\"token_policies\":[\"app-${n}\"],\"token_ttl\":\"10m\"}" ]
  done
  [ "$(cat "${F}/app-app-local.hcl")" = 'path "apps/data/app/local/*" { capabilities = ["read"] }' ]
  [ "$(jq -r '.bound_service_account_namespaces | join(",")' "${F}/app-app-local.role.json")" = app ]
}

@test "the repository's readers are the app and the add-ons monitoring and velero, each with its account, namespace and path" {
  local name ns path
  files "${ROOT}/gitops/openbao/projects.yaml"
  [ "$(cat "${F}/index")" = "count 3"$'\n'"app-app-local"$'\n'"app-monitoring"$'\n'"app-velero" ]
  while read -r name ns path; do
    [ "$(jq -r '[.bound_service_account_names, .bound_service_account_namespaces] | map(join(",")) | join(" ")' "${F}/${name}.role.json")" = "external-secrets ${ns}" ] || { echo "${name}: role"; false; }
    [ "$(cat "${F}/${name}.hcl")" = "path \"${path}\" { capabilities = [\"read\"] }" ] || { echo "${name}: path"; false; }
  done <<'EOS'
app-app-local app apps/data/app/local/*
app-monitoring monitoring platform/data/monitoring/*
app-velero velero platform/data/velero/*
EOS
}

@test "an add-on entry is refused: wildcard, another ServiceAccount, unknown or missing key, a name or a namespace used twice" {
  local bad a='{name: m, namespace: m, serviceAccount: external-secrets}'
  for bad in '{name: "m*", namespace: m, serviceAccount: external-secrets}' '{name: m, namespace: "*", serviceAccount: external-secrets}' \
    '{name: m, namespace: m, serviceAccount: "*"}' '{name: m, namespace: m, serviceAccount: default}' '{name: m, namespace: m}' \
    '{name: m, namespace: m, serviceAccount: external-secrets, extra: 1}' \
    "${a}, ${a}" "${a}, {name: m, namespace: n, serviceAccount: external-secrets}" "${a}, {name: n, namespace: m, serviceAccount: external-secrets}"; do
    projects 'services: []' "addons: [${bad}]"
    run "${R}" "${P}" "${BATS_TEST_TMPDIR}/gen"
    [ "${status}" -eq 2 ] || { echo "${bad}: ${status} ${output}"; false; }
  done
  projects 'services: []' 'addons: {}'
  run "${R}" "${P}" "${BATS_TEST_TMPDIR}/gen"
  [ "${status}" -eq 2 ]
  [ ! -e "${BATS_TEST_TMPDIR}/gen" ]
}

@test "a service with an add-on's name in the same namespace is refused, and so is a namespace given to two environments" {
  local bad
  projects 'services: [{name: m, environments: [local], database: false, namespace: m}]' 'addons: [{name: m, namespace: m, serviceAccount: external-secrets}]'
  run "${R}" "${P}" "${BATS_TEST_TMPDIR}/gen"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"service m"* && "${output}" == *"add-on m"* ]]
  for bad in '{name: a, environments: [b, c], database: false, namespace: a}' '{name: a, environments: [b], database: true, namespace: a}' \
    '{name: a, environments: [b], database: false, namespace: "*"}'; do
    projects "services: [${bad}]"
    run "${R}" "${P}" "${BATS_TEST_TMPDIR}/gen"
    [ "${status}" -eq 2 ] || { echo "${bad}: ${status} ${output}"; false; }
  done
}
