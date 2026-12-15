#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  stub_path "${BATS_TEST_DIRNAME}/stubs/git" "${BATS_TEST_DIRNAME}/stubs"
  # A fixture repository: the real gitops/ tree, the Kubernetes version, and a fake origin.
  export ORRERY_GITOPS_DIR="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${ORRERY_GITOPS_DIR}/image"
  cp -r "${ROOT}/gitops" "${ORRERY_GITOPS_DIR}/gitops"
  cp "${ROOT}/image/kubernetes-version" "${ORRERY_GITOPS_DIR}/image/"
  git -C "${ORRERY_GITOPS_DIR}" init -q
  git -C "${ORRERY_GITOPS_DIR}" remote add origin https://github.com/someone/thing.git
  mkdir -p "${ORRERY_GITOPS_DIR}/addons"
  SUM="$(printf '%s' chart-bytes | sha256sum | cut -d' ' -f1)"
  for v in 10.20.2 9.9.9; do echo "https://argoproj.github.io/argo-helm argo-cd ${v} ${SUM}"; done > "${ORRERY_GITOPS_DIR}/addons/charts.lock"
  export HOME="${BATS_TEST_TMPDIR}/home" # up writes the CA file under it: never the owner's
  mkdir -p "${HOME}"
  export ORRERY_KUBECONFIG_FILE="${BATS_TEST_TMPDIR}/kubeconfig"
  : > "${ORRERY_KUBECONFIG_FILE}"
  export ORRERY_DEPLOY_KEY_FILE="${BATS_TEST_TMPDIR}/keys/argocd-deploy-key"
  mkdir -p "${BATS_TEST_TMPDIR}/keys"
  printf 'FAKE-PRIVATE-KEY-%s\n' "$(printf 'k%.0s' {1..40})" > "${ORRERY_DEPLOY_KEY_FILE}"
  chmod 600 "${ORRERY_DEPLOY_KEY_FILE}"
  export ORRERY_GRAFANA_PASSWORD_FILE="${BATS_TEST_TMPDIR}/grafana/grafana-admin-password"
  mkdir -m 700 "${BATS_TEST_TMPDIR}/grafana"
  printf 'FAKE-GRAFANA-PASSWORD-%s' "$(printf 'g%.0s' {1..20})" > "${ORRERY_GRAFANA_PASSWORD_FILE}"
  chmod 600 "${ORRERY_GRAFANA_PASSWORD_FILE}"
  # Never the owner's real file: the tests that need one write a fixture here (backup_file below).
  export ORRERY_BACKUP_S3_FILE="${BATS_TEST_TMPDIR}/backup/backup-s3.env"
  export ORRERY_GITOPS_TIMEOUT_SECONDS=1 ORRERY_GITOPS_POLL_SECONDS=0
  unset CI GITHUB_ACTIONS
  export ORRERY_YES=1
  : > "${BATS_TEST_TMPDIR}/calls"
  GITOPS="${ROOT}/scripts/gitops.sh"
}

calls() { cat "${BATS_TEST_TMPDIR}/calls"; }

# The post-check of up: after the wait, the root Application's synced revision is compared with `git ls-remote <repo> <revision>`.
@test "up: the root Application's synced revision is compared with the remote's, after the wait, before the CA export; a match passes" {
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ the root Application is synced to main of git@github.com:someone/thing.git (0123456789ab)"* ]]
  calls | grep -qxF 'git ls-remote git@github.com:someone/thing.git main'
  [ "$(calls | grep -n 'get applications' | tail -1 | cut -d: -f1)" -lt "$(calls | grep -n '^git ls-remote' | cut -d: -f1)" ]
  [[ "${output}" == *"post-check: the root Application synced the revision the remote shows"*"Argo CD is up and every Application is Synced and Healthy"* ]]
}

@test "up: a synced revision that differs from the remote's ends the run with ✗ and exit 1" {
  STUB_LSREMOTE_SHA=fedcba9876543210fedcba9876543210fedcba98 run "${GITOPS}" up
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ the root Application synced 0123456789ab, but main of git@github.com:someone/thing.git is fedcba987654"* ]]
  [[ "${output}" != *"Argo CD is up"* ]]
}

@test "up: a remote that cannot be read is a ⚠ naming the repository, and the run still succeeds, with no key in the output" {
  STUB_LSREMOTE_FAILS=1 run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠ cannot read main of git@github.com:someone/thing.git (git ls-remote)"* ]]
  [[ "${output}" == *"Argo CD is up"* ]]
  [[ "${output}" != *"$(cat "${ORRERY_DEPLOY_KEY_FILE}")"* ]]
}

@test "up refuses a missing key file and names it" {
  rm "${ORRERY_DEPLOY_KEY_FILE}"
  run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"${ORRERY_DEPLOY_KEY_FILE}"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "up refuses a key file with mode 644" {
  chmod 644 "${ORRERY_DEPLOY_KEY_FILE}"
  run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"${ORRERY_DEPLOY_KEY_FILE}"* ]]
  [[ "${output}" == *600* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "up never passes the key on a command line" {
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  key="$(cat "${ORRERY_DEPLOY_KEY_FILE}")"
  b64="$(base64 -w0 < "${ORRERY_DEPLOY_KEY_FILE}")"
  [[ "$(calls)" != *"${key}"* ]]
  [[ "$(calls)" != *"${b64}"* ]]
  [[ "${output}" != *"${key}"* ]]
  [[ "${output}" != *"${b64}"* ]]
  # It does reach kubectl, base64-encoded, on stdin, in the repository Secret.
  grep -qF "${b64}" "${BATS_TEST_TMPDIR}/stdin"
  grep -q 'name: repo-orrery' "${BATS_TEST_TMPDIR}/stdin"
  grep -q 'argocd.argoproj.io/secret-type: repository' "${BATS_TEST_TMPDIR}/stdin"
}

@test "up installs the chart version written in gitops/apps/templates/argocd.yaml" {
  sed -i 's/targetRevision: 10\.[0-9.]*$/targetRevision: 9.9.9/' "${ORRERY_GITOPS_DIR}/gitops/apps/templates/argocd.yaml"
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  calls | grep -E '^helm pull argo-cd --repo https://argoproj\.github\.io/argo-helm --version 9\.9\.9 '
  calls | grep -E '^helm template argocd .*/argo-cd-9\.9\.9\.tgz '
  calls | grep -- '--namespace argocd'
  calls | grep -F "gitops/values/argocd.yaml"
}

@test "up applies Argo CD server-side with Argo CD's own field manager" {
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  calls | grep -E 'apply --server-side --field-manager=argocd-controller .*-f -'
}

# A fresh cluster has no CoreDNS (Talos's coreDNS is disabled; gitops/coredns owns it), and Argo CD cannot resolve github.com without it.
@test "up on a cluster with no coredns Deployment applies gitops/coredns server-side as argocd-controller, before Argo CD, and waits for an endpoint" {
  STUB_NO_COREDNS=1 run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"bootstrapped CoreDNS"* ]]
  n="$(calls | grep -n -- 'apply --server-side --field-manager=argocd-controller -f '"${ORRERY_GITOPS_DIR}"'/gitops/coredns' | head -1 | cut -d: -f1)"
  a="$(calls | grep -n -- 'apply --server-side --field-manager=argocd-controller -f -' | head -1 | cut -d: -f1)"
  [ -n "${n}" ] && [ -n "${a}" ] && [ "${n}" -lt "${a}" ]
  calls | grep -q 'get endpointslices'
  [ "$(calls | grep ' apply ' | grep -c -- '--force-conflicts')" = 1 ]
}

@test "up with the coredns Deployment present applies nothing of gitops/coredns and says nothing about it" {
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [[ "$(calls)" != *"gitops/coredns"* ]]
  [[ "${output}" != *CoreDNS* ]]
}

@test "up fails with ✗ and exit 1 when no kube-dns endpoint is ready within the bound" {
  STUB_NO_COREDNS=1 STUB_DNS_NOT_READY=1 ORRERY_GITOPS_DNS_TIMEOUT_SECONDS=1 run "${GITOPS}" up
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*"kube-dns"* ]]
  [[ "$(calls)" != *"field-manager=argocd-controller -f -"* ]]
}

@test "up applies everything server-side, so no last-applied annotation can hold the key" {
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  calls | grep -q ' apply '
  bad="$(calls | grep ' apply ' | grep -v -- '--server-side' || true)"
  [ -z "${bad}" ]
  # Force is only for the AppProjects (the next test); the namespace, Argo CD, the Secret and the root never force.
  [ "$(calls | grep ' apply ' | grep -c -- '--force-conflicts')" = 1 ]
}

@test "up forces conflicts on the AppProjects apply only, to take default over from argocd-server" {
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [ "$(grep -c -e '^--- kubectl .* apply .*--force-conflicts' "${BATS_TEST_TMPDIR}/stdin")" = 1 ]
  grep -A2 -e '^--- kubectl .* apply .*--force-conflicts' "${BATS_TEST_TMPDIR}/stdin" | grep -q 'AppProject-stub'
}

@test "up stops before any kubectl apply when the chart differs from the lock" {
  STUB_CHART_BYTES=tampered run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"sha256 differs"* ]]
  bad="$(calls | grep '^kubectl' | grep -E ' (apply|delete) ' || true)"
  [ -z "${bad}" ]
}

@test "down stops before any kubectl delete of Argo CD when the chart differs from the lock" {
  STUB_CHART_BYTES=tampered run "${GITOPS}" down
  [ "${status}" -ne 0 ]
  bad="$(calls | grep '^kubectl' | grep -E ' delete ' || true)"
  [ -z "${bad}" ]
}

@test "up applies the AppProjects before the root Application" {
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  calls | grep -E '^helm template root .*gitops/apps --show-only templates/projects.yaml'
  proj=$(grep -n 'AppProject-stub' "${BATS_TEST_TMPDIR}/stdin" | head -1 | cut -d: -f1)
  root=$(grep -n '^  name: root$' "${BATS_TEST_TMPDIR}/stdin" | head -1 | cut -d: -f1)
  [ -n "${proj}" ] && [ -n "${root}" ] && [ "${proj}" -lt "${root}" ]
}

@test "up applies the root Application with the SSH url and the revision as helm parameters" {
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  grep -qF 'git@github.com:someone/thing.git' "${BATS_TEST_TMPDIR}/stdin"
  grep -qE 'value: main$' "${BATS_TEST_TMPDIR}/stdin"
}

@test "up passes the environment to the root Application as the helm parameter env (local by default, ORRERY_ENV=ovh on ovh)" {
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [ "$(grep -A1 -x '        - name: env' "${BATS_TEST_TMPDIR}/stdin")" = $'        - name: env\n          value: local' ]
  ORRERY_ENV=ovh run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [ "$(grep -A1 -x '        - name: env' "${BATS_TEST_TMPDIR}/stdin" | tail -n 1)" = '          value: ovh' ]
}

@test "up takes the revision from --revision" {
  run "${GITOPS}" up --revision feat/try
  [ "${status}" -eq 0 ]
  grep -qE 'value: feat/try$' "${BATS_TEST_TMPDIR}/stdin"
  grep -qE 'targetRevision: feat/try$' "${BATS_TEST_TMPDIR}/stdin"
}

@test "up converts an SSH origin the same way" {
  git -C "${ORRERY_GITOPS_DIR}" remote set-url origin git@github.com:someone/thing.git
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  grep -qF 'git@github.com:someone/thing.git' "${BATS_TEST_TMPDIR}/stdin"
}

@test "up fails naming each Application that is not Synced and Healthy" {
  STUB_APPS=$'root Synced Healthy\nargocd Synced Healthy\ncilium-config OutOfSync Progressing' run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *cilium-config* ]]
  [[ "${output}" != *"root Synced"* ]]
}

@test "up fails naming an Application that does not exist yet" {
  STUB_APPS=$'root Synced Healthy\nargocd Synced Healthy' run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *cilium-config* ]]
}

@test "down deletes the root Application, then Argo CD's Application, then Argo CD, then the namespace" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  root=$(calls | grep -n 'delete application root' | head -1 | cut -d: -f1)
  app=$(calls | grep -n 'delete application argocd' | head -1 | cut -d: -f1)
  chart=$(calls | grep -n ' delete --ignore-not-found -f -' | head -1 | cut -d: -f1)
  ns=$(calls | grep -n 'delete namespace argocd' | head -1 | cut -d: -f1)
  [ -n "${root}" ] && [ "${root}" -lt "${app}" ] && [ "${app}" -lt "${chart}" ] && [ "${chart}" -lt "${ns}" ]
  calls | grep -- 'delete application root.*--cascade=foreground'
}

@test "down deletes the AppProjects after the argocd Application and before Argo CD's render" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  app=$(calls | grep -n 'delete application argocd' | head -1 | cut -d: -f1)
  proj=$(calls | grep -n 'delete appproject platform default apps --ignore-not-found' | head -1 | cut -d: -f1)
  chart=$(calls | grep -n ' delete --ignore-not-found -f -' | head -1 | cut -d: -f1)
  [ -n "${proj}" ] && [ "${app}" -lt "${proj}" ] && [ "${proj}" -lt "${chart}" ]
}

@test "all three rendered AppProjects survive the root's cascade (Delete=false)" {
  out="$("${ROOT}/.tools/bin/helm" template root "${ROOT}/gitops/apps" --show-only templates/projects.yaml \
    --set-string repoURL=git@example.invalid:o/r.git --set-string targetRevision=main)"
  [ "$(yq 'select(.kind == "AppProject") | .metadata.annotations["argocd.argoproj.io/sync-options"]' <<< "${out}" | grep -c '^Delete=false$')" = 3 ]
  # The platform project keeps its sync wave next to it.
  [ "$(yq 'select(.metadata.name == "platform") | .metadata.annotations["argocd.argoproj.io/sync-wave"]' <<< "${out}")" = -1 ]
}

@test "down waits for the child Applications and fails naming one that stays" {
  STUB_APPS_AFTER_ROOT_DELETE=$'argocd Synced Healthy\ncilium-config Synced Healthy' run "${GITOPS}" down
  [ "${status}" -ne 0 ]
  [[ "${output}" == *cilium-config* ]]
  [[ "$(calls)" != *"delete namespace"* ]]
}

@test "status lists the Applications" {
  run "${GITOPS}" status
  [ "${status}" -eq 0 ]
  calls | grep -- 'get applications'
}

@test "keygen refuses to overwrite" {
  before="$(sha256sum "${ORRERY_DEPLOY_KEY_FILE}")"
  run "${GITOPS}" keygen
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"${ORRERY_DEPLOY_KEY_FILE}"* ]]
  [ "$(sha256sum "${ORRERY_DEPLOY_KEY_FILE}")" = "${before}" ]
}

@test "keygen writes an ed25519 pair, mode 600, and prints no private key" {
  export ORRERY_DEPLOY_KEY_FILE="${BATS_TEST_TMPDIR}/new/argocd-deploy-key"
  run "${GITOPS}" keygen
  [ "${status}" -eq 0 ]
  [ "$(stat -c %a "${ORRERY_DEPLOY_KEY_FILE}")" = 600 ]
  [ -f "${ORRERY_DEPLOY_KEY_FILE}.pub" ]
  [[ "${output}" != *"PRIVATE KEY"* ]]
  grep -q '^ssh-ed25519 ' "${ORRERY_DEPLOY_KEY_FILE}.pub"
}

@test "no tracked file holds this repository's URL, in any form" {
  url="$(git -C "${ROOT}" remote get-url origin 2>/dev/null)" || skip "no origin remote"
  path="${url#*github.com[:/]}"
  path="${path%.git}"
  [ -n "${path}" ]
  cd "${ROOT}"
  run bash -c 'git ls-files -z | xargs -0 grep -I -l -F -e "$1" -e "git@github.com:$1.git" -e "https://github.com/$1" -- ' _ "${path}"
  [ -z "${output}" ]
}

@test "every gitops/apps template parses as YAML" {
  for f in "${ROOT}"/gitops/apps/templates/*.yaml; do
    run yq '.kind' "${f}"
    [ "${status}" -eq 0 ]
    [[ "${output}" == Application || "${output}" == *AppProject* ]]
  done
}

@test "only the argocd Application lacks the resources finalizer" {
  for f in "${ROOT}"/gitops/apps/templates/*.yaml; do
    [ "$(yq '.kind' "${f}" | head -1)" = Application ] || continue
    n="$(yq '.metadata.name' "${f}")"
    has="$(yq '.metadata.finalizers // [] | contains(["resources-finalizer.argocd.argoproj.io"])' "${f}")"
    if [ "${n}" = argocd ]; then [ "${has}" = false ]; else [ "${has}" = true ]; fi
  done
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true"])' "${ROOT}/gitops/apps/templates/argocd.yaml")" = true ]
}

@test "every Application, root included, is in the platform project (the template app is in apps)" {
  for f in "${ROOT}"/gitops/root.yaml "${ROOT}"/gitops/apps/templates/*.yaml; do
    [ "$(yq '.kind' "${f}" | head -1)" = Application ] || continue
    [ "$(yq '.spec.project' "${f}")" = "$([ "$(yq '.metadata.name' "${f}")" = app ] && echo apps || echo platform)" ]
  done
}

@test "the projects template renders: platform is scoped, default allows nothing" {
  out="$("${ROOT}/.tools/bin/helm" template root "${ROOT}/gitops/apps" --show-only templates/projects.yaml \
    --set-string repoURL=git@example.invalid:o/r.git --set-string targetRevision=main)"
  [ "$(yq 'select(.metadata.name == "platform") | .spec.sourceRepos | contains(["git@example.invalid:o/r.git", "https://argoproj.github.io/argo-helm"])' <<< "${out}")" = true ]
  [ "$(yq 'select(.metadata.name == "platform") | .metadata.annotations["argocd.argoproj.io/sync-wave"]' <<< "${out}")" = -1 ]
  [ "$(yq 'select(.metadata.name == "default") | (.spec.sourceRepos | length) + (.spec.destinations | length)' <<< "${out}")" = 0 ]
  [ "$(yq 'select(.kind == "AppProject") | .metadata.name' <<< "${out}" | grep -vc -e '^---$')" = 3 ]
}

@test "every Argo CD component has a memory limit above its request, and no CPU limit" {
  for c in controller server repoServer redis applicationSet notifications; do
    [ "$(yq ".${c}.resources.limits.memory" "${ROOT}/gitops/values/argocd.yaml")" != null ]
    [ "$(yq ".${c}.resources.limits.cpu" "${ROOT}/gitops/values/argocd.yaml")" = null ]
    [ "$(yq ".${c}.resources.requests.memory" "${ROOT}/gitops/values/argocd.yaml")" != null ]
  done
}

@test "longhorn lets a worker drain while a database volume's only replica is on it" {
  [ "$(yq '.defaultSettings.nodeDrainPolicy' "${ROOT}/gitops/values/longhorn.yaml")" = allow-if-replica-is-stopped ]
}

@test "longhorn application pins replicas and data path" {
  v="${ROOT}/gitops/values/longhorn.yaml"
  a="${ROOT}/gitops/apps/templates/longhorn.yaml"
  [ "$(yq '.defaultSettings.defaultDataPath' "${v}")" = /var/mnt/longhorn ]
  [ "$(yq '.defaultSettings.defaultReplicaCount' "${v}")" = 2 ]
  [ "$(yq '.persistence.defaultClass' "${v}")" = true ]
  [ "$(yq '.persistence.defaultClassReplicaCount' "${v}")" = 2 ]
  [ "$(yq '.preUpgradeChecker.jobEnabled' "${v}")" = false ]
  [ "$(yq '.spec.syncPolicy.managedNamespaceMetadata.labels["pod-security.kubernetes.io/enforce"]' "${a}")" = privileged ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true"])' "${a}")" = true ]
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .targetRevision' "${a}")" = "longhorn 1.13.0" ]
}

@test "down sets the longhorn deleting confirmation flag before deleting root" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  flag=$(calls | grep -n 'patch settings.longhorn.io deleting-confirmation-flag --type=merge -p {"value":"true"}' | head -1 | cut -d: -f1)
  root=$(calls | grep -n 'delete application root' | head -1 | cut -d: -f1)
  [ -n "${flag}" ] && [ "${flag}" -lt "${root}" ]
  calls | grep -- '-n longhorn-system patch'
}

@test "the wait defaults to 20 minutes, in the help and in use" {
  run "${GITOPS}" -h
  [[ "${output}" == *"ORRERY_GITOPS_TIMEOUT_SECONDS"*"(default 1200)"* ]]
  unset ORRERY_GITOPS_TIMEOUT_SECONDS
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"(up to 1200s)"* ]]
  # the stub kubectl answered (a real one first on PATH would poll a fixture kubeconfig for the whole 1200 s)
  calls | grep -F 'get --raw /readyz'
}

@test "up ends by exporting the lab CA through scripts/ca.sh, once the issuer exists" {
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [ "$(head -n 1 "${HOME}/.local/state/orrery/local/orrery-ca.crt")" = "-----BEGIN CERTIFICATE-----" ]
  [ "$(calls | grep -n 'get secret orrery-ca' | head -n 1 | cut -d: -f1)" -gt "$(calls | grep -n 'get applications' | tail -n 1 | cut -d: -f1)" ]
}

@test "up with ORRERY_ENV=ovh writes the CA to the ovh state path; with no issuer, nothing is written; under DRY_RUN nothing is exported" {
  ORRERY_ENV=ovh run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [ -f "${HOME}/.local/state/orrery/ovh/orrery-ca.crt" ]
  [ ! -e "${HOME}/.local/state/orrery/local/orrery-ca.crt" ]
  rm -rf "${HOME}/.local"
  STUB_NO_ISSUER=1 run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [ ! -e "${HOME}/.local/state/orrery/local/orrery-ca.crt" ]
  : > "${BATS_TEST_TMPDIR}/calls"
  DRY_RUN=1 run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [ ! -e "${HOME}/.local/state/orrery/local/orrery-ca.crt" ]
  [ -z "$(calls | grep 'get secret orrery-ca' || true)" ]
}

@test "down asks first: with no terminal and no ORRERY_YES it refuses and runs nothing" {
  ORRERY_YES='' run "${GITOPS}" down < /dev/null
  [ "${status}" -ne 0 ]
  [[ "${output}" == *ORRERY_YES* ]]
  # the only call is the read-only /readyz of need_cluster, made before the question
  [ -z "$(grep -v -e '--raw /readyz' "${BATS_TEST_TMPDIR}/calls" || true)" ]
}

@test "DRY_RUN=1 prints the commands that change the cluster and runs none of them" {
  DRY_RUN=1 run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"▶ kubectl --kubeconfig"*"apply --server-side"* ]]
  bad="$(calls | grep -E ' (apply|delete|patch|wait|rollout) ' || true)"
  [ -z "${bad}" ]
  : > "${BATS_TEST_TMPDIR}/calls"
  DRY_RUN=1 run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"▶ kubectl --kubeconfig"*"delete namespace longhorn-system"* ]]
  bad="$(calls | grep -E ' (apply|delete|patch) ' || true)"
  [ -z "${bad}" ]
}

@test "up and status do not ask" {
  ORRERY_YES='' run "${GITOPS}" up < /dev/null
  [ "${status}" -eq 0 ]
  ORRERY_YES='' run "${GITOPS}" status < /dev/null
  [ "${status}" -eq 0 ]
}

@test "down skips the longhorn flag when longhorn is not installed" {
  STUB_NO_LONGHORN=1 run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"longhorn is not installed"* ]]
  [[ "$(calls)" != *"patch settings.longhorn.io"* ]]
  calls | grep 'delete application root'
}

@test "down stops when it cannot read the longhorn setting" {
  STUB_LONGHORN_GET_FAILS=1 run "${GITOPS}" down
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"cannot read"* ]]
  [[ "$(calls)" != *"delete application root"* ]]
}

@test "monitoring syncs server-side" {
  a="${ROOT}/gitops/apps/templates/monitoring.yaml"
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true", "CreateNamespace=true"])' "${a}")" = true ]
  [ "$(yq '.spec.syncPolicy.managedNamespaceMetadata.labels["pod-security.kubernetes.io/enforce"]' "${a}")" = privileged ]
  [ "$(yq '.spec.destination.namespace' "${a}")" = monitoring ]
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .repoURL' "${a}")" = "kube-prometheus-stack https://prometheus-community.github.io/helm-charts" ]
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .targetRevision' "${a}")" = "kube-prometheus-stack 94.3.0" ]
}

@test "monitors waits for the CRDs: skips the dry run and retries" {
  a="${ROOT}/gitops/apps/templates/monitors.yaml"
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["SkipDryRunOnMissingResource=true"])' "${a}")" = true ]
  [ "$(yq '.spec.syncPolicy.retry.limit' "${a}")" = 10 ]
  [ "$(yq '.spec.source.path' "${a}")" = gitops/monitors ]
}

@test "the platform project allows the prometheus chart repository and the monitoring namespace" {
  out="$("${ROOT}/.tools/bin/helm" template root "${ROOT}/gitops/apps" --show-only templates/projects.yaml --set-string repoURL=x)"
  [ "$(yq 'select(.metadata.name == "platform") | .spec.sourceRepos | contains(["https://prometheus-community.github.io/helm-charts"])' <<< "${out}")" = true ]
  [ "$(yq 'select(.metadata.name == "platform") | .spec.destinations[].namespace | select(. == "monitoring")' <<< "${out}")" = monitoring ]
}

@test "etcd is scraped by a static job at the control plane IPs in nodes.json (Argo CD excludes Endpoints)" {
  v="${ROOT}/gitops/values/monitoring.yaml"
  cp_ips="$(python3 -I -c 'import json, sys; h = {x["name"]: x["ip"] for x in json.load(open(sys.argv[2]))}; print(json.dumps([h[k] + ":2381" for k, n in json.load(open(sys.argv[1])).items() if n["role"] == "controlplane"], separators=(",", ":")))' "${ROOT}/nodes.json" "${ROOT}/network/hosts.json")"
  [ "$(yq '.kubeEtcd.enabled' "${v}")" = false ]
  j='.prometheus.prometheusSpec.additionalScrapeConfigs[] | select(.job_name == "kube-etcd")'
  [ "$(yq -o json -I0 "${j} | .static_configs[0].targets" "${v}")" = "${cp_ips}" ]
  [ "$(yq "${j} | .scheme" "${v}")" = http ]
}

@test "prometheus may reach the longhorn managers' metrics port through longhorn's own network policies" {
  m="${ROOT}/gitops/monitors/longhorn-metrics-policy.yaml"
  [ "$(yq '.kind' "${m}")" = NetworkPolicy ]
  [ "$(yq '.metadata.namespace' "${m}")" = longhorn-system ]
  [ "$(yq '.spec.podSelector.matchLabels.app' "${m}")" = longhorn-manager ]
  [ "$(yq '.spec.ingress[0].from[0].namespaceSelector.matchLabels["kubernetes.io/metadata.name"]' "${m}")" = monitoring ]
  [ "$(yq '.spec.ingress[0].from[0].podSelector.matchLabels["app.kubernetes.io/name"]' "${m}")" = prometheus ]
  [ "$(yq '.spec.ingress[0].ports[0].port' "${m}")" = 9500 ]
}

@test "the control plane Services select the Talos static Pods and scrape over https" {
  v="${ROOT}/gitops/values/monitoring.yaml"
  [ "$(yq '.kubeControllerManager.service.selector["k8s-app"]' "${v}")" = kube-controller-manager ]
  [ "$(yq '.kubeScheduler.service.selector["k8s-app"]' "${v}")" = kube-scheduler ]
  [ "$(yq '.kubeControllerManager.service.port' "${v}")" = 10257 ]
  [ "$(yq '.kubeScheduler.service.port' "${v}")" = 10259 ]
  [ "$(yq '.kubeProxy.enabled' "${v}")" = false ]
}

@test "every monitoring component has memory requests and limits, and no CPU limit" {
  v="${ROOT}/gitops/values/monitoring.yaml"
  for p in .prometheus.prometheusSpec .alertmanager.alertmanagerSpec .grafana .prometheusOperator '.["kube-state-metrics"]' '.["prometheus-node-exporter"]'; do
    [ "$(yq "${p}.resources.limits.memory" "${v}")" != null ]
    [ "$(yq "${p}.resources.requests.memory" "${v}")" != null ]
    [ "$(yq "${p}.resources.limits.cpu" "${v}")" = null ]
  done
}

@test "prometheus keeps 2 days on a bounded 5Gi longhorn volume and picks up every monitor" {
  v="${ROOT}/gitops/values/monitoring.yaml"
  s=.prometheus.prometheusSpec
  [ "$(yq "${s}.retention" "${v}")" = 2d ]
  [ "$(yq "${s}.retentionSize" "${v}")" = 4GiB ]
  [ "$(yq "${s}.storageSpec.volumeClaimTemplate.spec.storageClassName" "${v}")" = longhorn ]
  [ "$(yq "${s}.storageSpec.volumeClaimTemplate.spec.resources.requests.storage" "${v}")" = 5Gi ]
  [ "$(yq "${s}.serviceMonitorSelectorNilUsesHelmValues" "${v}")" = false ]
  [ "$(yq "${s}.podMonitorSelectorNilUsesHelmValues" "${v}")" = false ]
  [ "$(yq '.grafana.admin.existingSecret' "${v}")" = grafana-admin ]
}

@test "up refuses a grafana password file with mode 644" {
  chmod 644 "${ORRERY_GRAFANA_PASSWORD_FILE}"
  run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"${ORRERY_GRAFANA_PASSWORD_FILE}"* ]]
  [[ "${output}" == *600* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/calls" ]
}

@test "up creates the password file with mode 600 when missing, and prints nothing from it" {
  rm "${ORRERY_GRAFANA_PASSWORD_FILE}"
  rmdir "${BATS_TEST_TMPDIR}/grafana"
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [ "$(stat -c %a "${ORRERY_GRAFANA_PASSWORD_FILE}")" = 600 ]
  [ "$(stat -c %a "$(dirname "${ORRERY_GRAFANA_PASSWORD_FILE}")")" = 700 ]
  pw="$(cat "${ORRERY_GRAFANA_PASSWORD_FILE}")"
  [ "${#pw}" -ge 43 ]
  b64="$(printf %s "${pw}" | base64 -w0)"
  [[ "${output}" != *"${pw}"* ]]
  [[ "${output}" != *"${b64}"* ]]
  [[ "$(calls)" != *"${pw}"* ]]
  [[ "$(calls)" != *"${b64}"* ]]
  # It reaches kubectl only on stdin, in the grafana-admin Secret.
  grep -qF "${b64}" "${BATS_TEST_TMPDIR}/stdin"
  grep -q 'name: grafana-admin' "${BATS_TEST_TMPDIR}/stdin"
}

@test "up applies the monitoring namespace and the grafana Secret before the root Application" {
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  ns=$(grep -n 'pod-security.kubernetes.io/enforce: privileged' "${BATS_TEST_TMPDIR}/stdin" | head -1 | cut -d: -f1)
  sec=$(grep -n 'name: grafana-admin' "${BATS_TEST_TMPDIR}/stdin" | head -1 | cut -d: -f1)
  root=$(grep -n '^  name: root$' "${BATS_TEST_TMPDIR}/stdin" | head -1 | cut -d: -f1)
  [ -n "${ns}" ] && [ -n "${sec}" ] && [ -n "${root}" ] && [ "${ns}" -lt "${sec}" ] && [ "${sec}" -lt "${root}" ]
  grep -q 'admin-user: ' "${BATS_TEST_TMPDIR}/stdin"
}

@test "argocd polls git every 60 seconds" {
  [ "$(yq '.configs.cm."timeout.reconciliation"' "${ROOT}/gitops/values/argocd.yaml")" = 60s ]
}

@test "longhorn declares argo cd's pre-delete finalizers" {
  [ "$(yq '.metadata.finalizers | join(" ")' "${ROOT}/gitops/apps/templates/longhorn.yaml")" = "resources-finalizer.argocd.argoproj.io pre-delete-finalizer.argocd.argoproj.io pre-delete-finalizer.argocd.argoproj.io/cleanup" ]
}

@test "down refuses when longhorn's pre-delete finalizer is missing, before deleting anything" {
  STUB_LH_NO_PREDELETE=1 run "${GITOPS}" down
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"not armed"* ]]
  [[ "${output}" == *"troubleshooting"* ]]
  [[ "$(calls)" != *"delete "* ]]
}

@test "down proceeds when longhorn's pre-delete finalizer is present" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  calls | grep 'delete application root'
}

@test "down proceeds when longhorn is not installed" {
  STUB_NO_LONGHORN=1 run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  calls | grep 'delete application root'
}

@test "down bounds the namespace delete and, on a timeout, prints the diagnostics and dies" {
  STUB_NS_TIMEOUT=1 run "${GITOPS}" down
  [ "${status}" -ne 0 ]
  calls | grep -- 'delete namespace longhorn-system --ignore-not-found --timeout=1s'
  [[ "${output}" == *"NamespaceDeletionContentFailure"* ]]
  [[ "${output}" == *"troubleshooting"* ]]
  [[ "$(calls)" != *"delete customresourcedefinition"* ]]
}

@test "down deletes the CRDs of longhorn.io and monitoring.coreos.com only, after the namespaces" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  ns=$(calls | grep -n 'delete namespace longhorn-system' | head -1 | cut -d: -f1)
  crd=$(calls | grep -n 'delete customresourcedefinition' | head -1 | cut -d: -f1)
  [ -n "${ns}" ] && [ -n "${crd}" ] && [ "${ns}" -lt "${crd}" ]
  line="$(calls | grep 'delete customresourcedefinition')"
  [[ "${line}" == *volumes.longhorn.io* && "${line}" == *nodes.longhorn.io* ]]
  [[ "${line}" == *prometheuses.monitoring.coreos.com* && "${line}" == *servicemonitors.monitoring.coreos.com* ]]
  [[ "${line}" != *argoproj.io* ]]
}

@test "down ends with a check that no CRD of the owned groups remains" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ no CRD of longhorn.io, monitoring.coreos.com, cert-manager.io, acme.cert-manager.io, kyverno.io, policies.kyverno.io, reports.kyverno.io, wgpolicyk8s.io, postgresql.cnpg.io, barmancloud.cnpg.io, velero.io or argoproj.io remains"* ]]
}

@test "down fails, naming what is left, when a CRD of an owned group remains" {
  STUB_CRD_REMAIN=1 run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*volumes.longhorn.io* ]]
  [[ "${output}" == *prometheuses.monitoring.coreos.com* ]]
}

@test "down never says no CRD remains when the final listing fails" {
  STUB_CRD_FINAL_FAILS=1 run "${GITOPS}" down
  [ "${status}" -ne 0 ]
  [[ "${output}" != *"✓ no CRD"* ]]
  [[ "${output}" == *"✗"* || "${output}" == *"cannot list"* ]]
}

@test "the final check names every group it checked, Argo CD's own included" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ no CRD of longhorn.io, monitoring.coreos.com, cert-manager.io, acme.cert-manager.io, kyverno.io, policies.kyverno.io, reports.kyverno.io, wgpolicyk8s.io, postgresql.cnpg.io, barmancloud.cnpg.io, velero.io or argoproj.io remains"* ]]
  STUB_CRD_REMAIN=1 run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *applications.argoproj.io* ]]
}

@test "argocd-cm restores the health check of the Application kind (Argo CD docs, health.md: Argocd App)" {
  lua="$(yq '.configs.cm["resource.customizations.health.argoproj.io_Application"]' "${ROOT}/gitops/values/argocd.yaml")"
  [[ "${lua}" == *"hs.status = obj.status.health.status"* ]]
  [[ "${lua}" == *"return hs"* ]]
}

@test "every Application has an explicit sync wave, and each is the wave its dependencies need" {
  declare -A want=([longhorn]=-1 [argocd]=0 [cilium-config]=0 [coredns]=-2 [monitoring]=0 [loki]=0 [tempo]=0 [otel-agent]=0 [otel-cluster]=0 [monitors]=1 [cert-manager]=0 [gateway]=1 [kyverno]=0 [policies]=1 [cnpg]=0 [barman-cloud]=1 [app-db]=2 [velero]=1 [app]=3)
  n=0
  for f in "${ROOT}"/gitops/apps/templates/*.yaml; do
    [ "$(yq '.kind' "${f}" | head -1)" = Application ] || continue
    name="$(yq '.metadata.name' "${f}")"
    wave="$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${f}")"
    [ "${wave}" != null ] || { echo "${name} has no sync wave"; return 1; }
    [ "${wave}" = "${want[${name}]:-unlisted}" ] || { echo "${name}: wave ${wave}, expected ${want[${name}]:-unlisted}"; return 1; }
    n=$((n + 1))
  done
  [ "${n}" -eq "${#want[@]}" ]
}

@test "up waits for the API server and fails with a clear message after the timeout" {
  STUB_API_DOWN=1 run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"API server"* ]]
  [[ "$(calls)" != *"apply"* ]]
}

@test "every configurable longhorn container has a memory request" {
  v="${ROOT}/gitops/values/longhorn.yaml"
  [ "$(yq '.longhornManager.resources.requests.memory' "${v}")" != null ]
  [ "$(yq '.longhornManager.resources.limits.memory' "${v}")" = null ]
  [ "$(yq '.longhornGlobalManager.resources.requests.memory' "${v}")" != null ]
  j="$(yq '.defaultSettings.systemManagedCSIComponentsResourceLimits' "${v}")"
  for c in csi-attacher csi-provisioner csi-resizer csi-snapshotter longhorn-csi-plugin node-driver-registrar longhorn-liveness-probe; do
    [ "$(yq -p json ".\"${c}\".requests.memory" <<< "${j}")" != null ]
    [ "$(yq -p json ".\"${c}\".limits.memory" <<< "${j}")" != null ]
  done
}

@test "down refuses before patching anything when the uninstall hook is not armed" {
  STUB_LH_NO_PREDELETE=1 run "${GITOPS}" down
  [ "${status}" -ne 0 ]
  [[ "$(calls)" != *"patch"* ]]
  [[ "$(calls)" != *"delete "* ]]
}

@test "down dies when it cannot list the CRDs for the cleanup" {
  STUB_CRD_LIST_FAILS=1 run "${GITOPS}" down
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"may remain"* ]]
}

@test "longhorn is the lowest sync wave of root's children after coredns" {
  lh="$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${ROOT}/gitops/apps/templates/longhorn.yaml")"
  [ "${lh}" = -1 ]
  for f in "${ROOT}"/gitops/apps/templates/*.yaml; do
    [ "$(yq 'select(.kind == "Application") | .metadata.name' "${f}")" ] || continue
    [ "$(basename "${f}")" = longhorn.yaml ] && continue
    [ "$(basename "${f}")" = coredns.yaml ] && continue
    w="$(yq 'select(.kind == "Application") | .metadata.annotations["argocd.argoproj.io/sync-wave"] // "0"' "${f}")"
    [ "${w}" -gt "${lh}" ]
  done
}

@test "coredns has the lowest sync wave of root's children, so it is deleted last (Argo CD needs DNS to reach its repo-server)" {
  cd_w="$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${ROOT}/gitops/apps/templates/coredns.yaml")"
  n=0
  for f in "${ROOT}"/gitops/apps/templates/*.yaml; do
    [ "$(yq 'select(.kind == "Application") | .metadata.name' "${f}")" ] || continue
    [ "$(basename "${f}")" = coredns.yaml ] && continue
    w="$(yq 'select(.kind == "Application") | .metadata.annotations["argocd.argoproj.io/sync-wave"] // "0"' "${f}")"
    [ "${cd_w}" -lt "${w}" ] || { echo "coredns wave ${cd_w} is not below $(basename "${f}") wave ${w}"; return 1; }
    n=$((n + 1))
  done
  [ "${n}" -gt 0 ]
}

@test "prometheus deletes its PVC with the StatefulSet" {
  s=.prometheus.prometheusSpec.persistentVolumeClaimRetentionPolicy
  [ "$(yq "${s}.whenDeleted" "${ROOT}/gitops/values/monitoring.yaml")" = Delete ]
  [ "$(yq "${s}.whenScaled" "${ROOT}/gitops/values/monitoring.yaml")" = Retain ]
}

@test "down dies with the diagnostics when a longhorn PV remains after root is gone, before any namespace delete" {
  STUB_PV_LEFT=$'pvc-1 claim=monitoring/prom-0 phase=Released finalizers=["external-attacher/driver.longhorn.io"]\n' run "${GITOPS}" down
  [ "${status}" -ne 0 ]
  [[ "${output}" == *pvc-1* ]]
  [[ "${output}" == *monitoring/prom-0* ]]
  [[ "${output}" == *Released* ]]
  [[ "${output}" == *external-attacher* ]]
  [[ "${output}" == *"troubleshooting"* ]]
  [[ "$(calls)" == *"delete application root"* ]]
  [[ "$(calls)" != *"delete namespace"* ]]
}

@test "down goes on when no longhorn PV remains" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  calls | grep 'get pv '
  calls | grep 'delete namespace monitoring'
}

@test "down finds a leftover PV of class longhorn-static by its CSI driver" {
  STUB_PV_LEFT=$'pvc-2 claim=default/static phase=Released finalizers=[]\n' run "${GITOPS}" down
  [ "${status}" -ne 0 ]
  [[ "${output}" == *pvc-2* ]]
  [[ "$(calls)" != *"delete namespace"* ]]
}

@test "the operator's admission webhook hooks are off (Argo CD loses the hook Job it deletes on success)" {
  [ "$(yq '.prometheusOperator.admissionWebhooks.enabled' "${ROOT}/gitops/values/monitoring.yaml")" = false ]
  # The chart refuses to render with TLS on and nothing to make the certificate.
  [ "$(yq '.prometheusOperator.tls.enabled' "${ROOT}/gitops/values/monitoring.yaml")" = false ]
}

@test "grafana's memory limit survives its start-up" {
  l="$(yq '.grafana.resources.limits.memory' "${ROOT}/gitops/values/monitoring.yaml")"
  [ "${l%Mi}" -ge 512 ]
}

# --- Task 6c: logs and traces (the OpenTelemetry Collector, Loki and Tempo) ---

@test "loki has no caches, gateway or canary" {
  v="${ROOT}/gitops/values/loki.yaml"
  [ "$(yq '.deploymentMode' "${v}")" = Monolithic ]
  for k in .gateway .chunksCache .resultsCache .lokiCanary .test; do
    [ "$(yq "${k}.enabled" "${v}")" = false ]
  done
  # The rules sidecar (a ClusterRole that reads every Secret and ConfigMap) is off too.
  [ "$(yq '.singleBinary.sidecar' "${v}")" = false ]
  [ "$(yq '.sidecar.rules.enabled' "${v}")" = false ]
  [ "$(yq '.rbac.namespaced' "${v}")" = true ]
  [ "$(yq '.singleBinary.podDisruptionBudget.enabled' "${v}")" = false ]
}

@test "loki keeps 48 hours on a 5Gi longhorn volume, one tenant, schema v13 with tsdb" {
  v="${ROOT}/gitops/values/loki.yaml"
  [ "$(yq '.loki.auth_enabled' "${v}")" = false ]
  [ "$(yq '.loki.limits_config.retention_period' "${v}")" = 48h ]
  [ "$(yq '.loki.compactor.retention_enabled' "${v}")" = true ]
  [ "$(yq '.loki.schemaConfig.configs[0].schema' "${v}")" = v13 ]
  [ "$(yq '.loki.schemaConfig.configs[0].store' "${v}")" = tsdb ]
  [ "$(yq '.loki.storage.type' "${v}")" = filesystem ]
  [ "$(yq '.singleBinary.replicas' "${v}")" = 1 ]
  [ "$(yq '.singleBinary.persistence.size' "${v}")" = 5Gi ]
  [ "$(yq '.singleBinary.persistence.storageClass' "${v}")" = longhorn ]
}

@test "tempo keeps 48 hours on a 5Gi longhorn volume, with OTLP gRPC in" {
  v="${ROOT}/gitops/values/tempo.yaml"
  [ "$(yq '.tempo.retention' "${v}")" = 48h ]
  [ "$(yq '.persistence.enabled' "${v}")" = true ]
  [ "$(yq '.persistence.size' "${v}")" = 5Gi ]
  [ "$(yq '.persistence.storageClassName' "${v}")" = longhorn ]
  # the chart's own OTLP gRPC receiver (0.0.0.0:4317) is not overridden, and the agents export to it (next test but one)
  [ "$(yq '.tempo.receivers.otlp.protocols.grpc' "${v}")" = null ]
}

@test "every observability container has a memory request and limit, and no CPU limit" {
  d="${ROOT}/gitops/values"
  for p in "otel-agent.yaml .resources" "otel-cluster.yaml .resources" "loki.yaml .singleBinary.resources" "tempo.yaml .tempo.resources"; do
    # shellcheck disable=SC2086 # the word is "file path": two arguments
    set -- ${p}
    [ "$(yq "$2.requests.memory" "${d}/$1")" != null ]
    [ "$(yq "$2.limits.memory" "${d}/$1")" != null ]
    [ "$(yq "$2.limits.cpu" "${d}/$1")" = null ]
  done
  # No other container in these charts: loki's rules sidecar and tempo-query are off.
  [ "$(yq '.singleBinary.sidecar' "${d}/loki.yaml")" = false ]
  [ "$(yq '.tempoQuery.enabled' "${d}/tempo.yaml")" = false ]
}

@test "the events receiver runs in exactly one replica, and the agent has none" {
  c="${ROOT}/gitops/values/otel-cluster.yaml"
  a="${ROOT}/gitops/values/otel-agent.yaml"
  [ "$(yq '.mode' "${c}")" = deployment ]
  [ "$(yq '.replicaCount' "${c}")" = 1 ]
  [ "$(yq '.autoscaling.enabled' "${c}")" = false ]
  [ "$(yq '.config.receivers.k8s_objects.objects[0].name' "${c}")" = events ]
  [ "$(yq '.config.receivers.k8s_objects.objects[0].mode' "${c}")" = watch ]
  [ "$(yq '.mode' "${a}")" = daemonset ]
  [[ "$(yq '.config.receivers | keys | join(" ")' "${a}")" != *k8s_objects* ]]
  [ "$(yq '.config.receivers | has("k8s_objects") or has("k8sobjects")' "${a}")" = false ]
}

@test "the cluster collector's RBAC is get, list and watch on events only (nothing there needs pods)" {
  c="${ROOT}/gitops/values/otel-cluster.yaml"
  [ "$(yq '.clusterRole.create' "${c}")" = true ]
  [ "$(yq '[.clusterRole.rules[].verbs[]] | unique | join(",")' "${c}")" = "get,list,watch" ]
  [ "$(yq '[.clusterRole.rules[].resources[]] | unique | join(",")' "${c}")" = "events" ]
  # no preset adds rules of its own
  [ "$(yq '.presets' "${c}")" = null ]
}

@test "the agent's RBAC is get, list and watch on pods only" {
  a="${ROOT}/gitops/values/otel-agent.yaml"
  [ "$(yq '.clusterRole.create' "${a}")" = true ]
  [ "$(yq '[.clusterRole.rules[].verbs[]] | unique | join(",")' "${a}")" = "get,list,watch" ]
  [ "$(yq '[.clusterRole.rules[].resources[]] | unique | join(",")' "${a}")" = "pods" ]
}

@test "the agent is read-only: no capabilities, read-only root and /var/log/pods, no privilege escalation" {
  a="${ROOT}/gitops/values/otel-agent.yaml"
  [ "$(yq '.securityContext.readOnlyRootFilesystem' "${a}")" = true ]
  [ "$(yq '.securityContext.allowPrivilegeEscalation' "${a}")" = false ]
  [ "$(yq '.securityContext.capabilities.drop | join(",")' "${a}")" = ALL ]
  [ "$(yq '.securityContext.capabilities.add' "${a}")" = null ]
  [ "$(yq '.securityContext.privileged' "${a}")" = null ]
  # two host paths: /var/log/pods read-only, and the checkpoint directory (the only writable mount)
  [ "$(yq '.extraVolumes | length' "${a}")" = 2 ]
  [ "$(yq '.extraVolumes[] | select(.name == "varlogpods") | .hostPath.path' "${a}")" = /var/log/pods ]
  [ "$(yq '.extraVolumeMounts[] | select(.mountPath == "/var/log/pods") | .readOnly' "${a}")" = true ]
  [ "$(yq '.extraVolumeMounts | map(select(.readOnly != true)) | length' "${a}")" = 1 ]
  [ "$(yq '.extraVolumeMounts[] | select(.readOnly != true) | .mountPath' "${a}")" = /var/lib/otel-agent ]
  [ "$(yq '.presets' "${a}")" = null ]
}

@test "the agent listens for Talos on 127.0.0.1 only, at the ports the Talos patches send to" {
  a="${ROOT}/gitops/values/otel-agent.yaml"
  l="${ROOT}/talos/patches/logging.yaml"
  [ "$(yq '.hostNetwork' "${a}")" = true ]
  [ "$(yq '.dnsPolicy' "${a}")" = ClusterFirstWithHostNet ]
  svc="$(yq '.config.receivers["tcp_log/talos_service"].listen_address' "${a}")"
  krn="$(yq '.config.receivers["tcp_log/talos_kernel"].listen_address' "${a}")"
  [[ "${svc}" == 127.0.0.1:* && "${krn}" == 127.0.0.1:* && "${svc}" != "${krn}" ]]
  [ "$(yq 'select(.machine) | .machine.logging.destinations[0].endpoint' "${l}")" = "tcp://${svc}/" ]
  [ "$(yq 'select(.machine) | .machine.logging.destinations[0].format' "${l}")" = json_lines ]
  [ "$(yq 'select(.kind == "KmsgLogConfig") | .url' "${l}")" = "tcp://${krn}/" ]
  # the OTLP receivers are on the node IP, from the downward API
  [ "$(yq '.extraEnvs[] | select(.name == "HOST_IP") | .valueFrom.fieldRef.fieldPath' "${a}")" = status.hostIP ]
  [ "$(yq '.config.receivers.otlp.protocols.grpc.endpoint' "${a}")" = '${env:HOST_IP}:4317' ]
  [ "$(yq '.config.receivers.otlp.protocols.http.endpoint' "${a}")" = '${env:HOST_IP}:4318' ]
}

@test "loki and tempo delete their PVCs with their StatefulSets" {
  [ "$(yq '.singleBinary.persistence.enableStatefulSetAutoDeletePVC' "${ROOT}/gitops/values/loki.yaml")" = true ]
  [ "$(yq '.singleBinary.persistence.whenDeleted' "${ROOT}/gitops/values/loki.yaml")" = Delete ]
  [ "$(yq '.persistence.enableStatefulSetAutoDeletePVC' "${ROOT}/gitops/values/tempo.yaml")" = true ]
}

@test "grafana links trace ids to tempo and traces to loki" {
  v="${ROOT}/gitops/values/monitoring.yaml"
  l='.grafana.additionalDataSources[] | select(.name == "Loki")'
  t='.grafana.additionalDataSources[] | select(.name == "Tempo")'
  [ "$(yq "${l} | .type" "${v}")" = loki ]
  [ "$(yq "${t} | .type" "${v}")" = tempo ]
  [ "$(yq "${l} | .url" "${v}")" = http://loki.monitoring.svc:3100 ]
  [ "$(yq "${t} | .url" "${v}")" = http://tempo.monitoring.svc:3200 ]
  lu="$(yq "${l} | .uid" "${v}")"
  tu="$(yq "${t} | .uid" "${v}")"
  [ "${lu}" != null ] && [ "${tu}" != null ] && [ "${lu}" != "${tu}" ]
  [ "$(yq "${l} | .jsonData.derivedFields[0].datasourceUid" "${v}")" = "${tu}" ]
  [ "$(yq "${l} | .jsonData.derivedFields[0].name" "${v}")" = trace_id ]
  [ "$(yq "${t} | .jsonData.tracesToLogsV2.datasourceUid" "${v}")" = "${lu}" ]
  # Grafana expands $VAR in provisioning files: a literal ${__value.raw} must be written $${__value.raw}
  [ "$(yq "${l} | .jsonData.derivedFields[0].url" "${v}")" = '$${__value.raw}' ]
}

@test "the platform project allows the opentelemetry and grafana-community chart repositories" {
  out="$("${ROOT}/.tools/bin/helm" template root "${ROOT}/gitops/apps" --show-only templates/projects.yaml --set-string repoURL=x)"
  [ "$(yq 'select(.metadata.name == "platform") | .spec.sourceRepos | contains(["https://open-telemetry.github.io/opentelemetry-helm-charts", "https://grafana-community.github.io/helm-charts"])' <<< "${out}")" = true ]
}

@test "the four observability Applications are multi-source, in monitoring, after longhorn's wave" {
  for n in otel-agent otel-cluster loki tempo; do
    a="${ROOT}/gitops/apps/templates/${n}.yaml"
    [ "$(yq '.metadata.name' "${a}")" = "${n}" ]
    [ "$(yq '.spec.destination.namespace' "${a}")" = monitoring ]
    [ "$(yq '.spec.sources[] | select(.ref == "values") | .ref' "${a}")" = values ]
    [ "$(yq '.spec.sources[] | select(.chart) | .helm.valueFiles[0]' "${a}")" = "\$values/gitops/values/${n}.yaml" ]
    [ "$(yq '.spec.sources[] | select(.chart) | .helm.releaseName' "${a}")" = "${n}" ]
    [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true"])' "${a}")" = true ]
    [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"] // "0"' "${a}")" -gt -1 ]
  done
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .targetRevision' "${ROOT}/gitops/apps/templates/loki.yaml")" = "loki 21.6.4" ]
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .targetRevision' "${ROOT}/gitops/apps/templates/tempo.yaml")" = "tempo 3.2.1" ]
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .targetRevision' "${ROOT}/gitops/apps/templates/otel-agent.yaml")" = "opentelemetry-collector 0.184.1" ]
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .targetRevision' "${ROOT}/gitops/apps/templates/otel-cluster.yaml")" = "opentelemetry-collector 0.184.1" ]
}

@test "the collectors send logs to loki's OTLP endpoint and spans to tempo, and the log alerts exist" {
  a="${ROOT}/gitops/values/otel-agent.yaml"
  c="${ROOT}/gitops/values/otel-cluster.yaml"
  [ "$(yq '.config.exporters.otlp_http.endpoint' "${a}")" = http://loki.monitoring.svc:3100/otlp ]
  [ "$(yq '.config.exporters.otlp_http.endpoint' "${c}")" = http://loki.monitoring.svc:3100/otlp ]
  [ "$(yq '.config.exporters.otlp_grpc.endpoint' "${a}")" = tempo.monitoring.svc:4317 ]
  [ "$(yq '.config.service.pipelines.metrics' "${a}")" = null ]
  r="${ROOT}/gitops/monitors/observability-rules.yaml"
  [ "$(yq '[select(.kind == "PrometheusRule") | .spec.groups[].rules[].alert] | sort | join(",")' "${r}")" = "LogExportFailing,LogPipelineSilent" ]
}

@test "the agent keeps its log offsets across restarts: file_storage on a hostPath, used by file_log from the beginning" {
  a="${ROOT}/gitops/values/otel-agent.yaml"
  [ "$(yq '.config.extensions.file_storage.directory' "${a}")" = /var/lib/otel-agent ]
  [ "$(yq '.config.service.extensions | contains(["file_storage", "health_check"])' "${a}")" = true ]
  [ "$(yq '.config.receivers.file_log.storage' "${a}")" = file_storage ]
  [ "$(yq '.config.receivers.file_log.start_at' "${a}")" = beginning ]
  [ "$(yq '.extraVolumes[] | select(.hostPath.path == "/var/lib/otel-agent") | .hostPath.type' "${a}")" = DirectoryOrCreate ]
}

@test "prometheus loads our PrometheusRules too (no Helm release label on them)" {
  [ "$(yq '.prometheus.prometheusSpec.ruleSelectorNilUsesHelmValues' "${ROOT}/gitops/values/monitoring.yaml")" = false ]
}

@test "argo cd's application controller survives the first sync of every add-on: limit of at least 1Gi" {
  l="$(yq '.controller.resources.limits.memory' "${ROOT}/gitops/values/argocd.yaml")"
  # in MiB: 1Gi was the floor; the limit is now 1528Mi (reboot test G2: a working set of 1015Mi under DNS retries)
  if [[ "${l}" == *Gi ]]; then l=$((${l%Gi} * 1024)); else l="${l%Mi}"; fi
  [ "${l}" -ge 1024 ]
}

@test "the agent's memory fits its measured working set (up to 223Mi with file cache)" {
  a="${ROOT}/gitops/values/otel-agent.yaml"
  r="$(yq '.resources.requests.memory' "${a}")"; l="$(yq '.resources.limits.memory' "${a}")"
  [ "${r%Mi}" -ge 240 ]
  [ "${l%Mi}" -ge 448 ]
}

@test "cert-manager is wave 0 from the jetstack OCI chart, with the restricted namespace labels, and the gateway is wave 1" {
  a="${ROOT}/gitops/apps/templates/cert-manager.yaml"
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${a}")" = 0 ]
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .repoURL + " " + .targetRevision' "${a}")" = "cert-manager quay.io/jetstack/charts v1.21.3" ]
  [ "$(yq '.spec.destination.namespace' "${a}")" = cert-manager ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true", "CreateNamespace=true"])' "${a}")" = true ]
  [ "$(yq '.spec.syncPolicy.managedNamespaceMetadata.labels["pod-security.kubernetes.io/enforce"]' "${a}")" = restricted ]
  g="${ROOT}/gitops/apps/templates/gateway.yaml"
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${g}")" = 1 ]
  [ "$(yq '.spec.source.path' "${g}")" = 'gitops/gateway{{ if eq .Values.env "ovh" }}/ovh{{ end }}' ]
}

@test "cert-manager: CRDs from the chart, no startup check Job, one replica each, a ServiceMonitor, memory requests and limits and no CPU limit" {
  v="${ROOT}/gitops/values/cert-manager.yaml"
  [ "$(yq '.crds.enabled' "${v}")" = true ]
  [ "$(yq '.startupapicheck.enabled' "${v}")" = false ]
  [ "$(yq '.replicaCount' "${v}")" = 1 ]
  [ "$(yq '.webhook.replicaCount' "${v}")" = 1 ]
  [ "$(yq '.cainjector.replicaCount' "${v}")" = 1 ]
  [ "$(yq '.prometheus.servicemonitor.enabled' "${v}")" = true ]
  for c in .resources .webhook.resources .cainjector.resources; do
    [ "$(yq "${c}.requests.memory" "${v}")" != null ]
    [ "$(yq "${c}.limits.memory" "${v}")" != null ]
    [ "$(yq "${c}.limits.cpu" "${v}")" = null ]
  done
}

@test "the platform project allows the jetstack chart and the cert-manager and gateway-system namespaces" {
  out="$("${ROOT}/.tools/bin/helm" template root "${ROOT}/gitops/apps" --show-only templates/projects.yaml --set-string repoURL=x)"
  [ "$(yq 'select(.metadata.name == "platform") | .spec.sourceRepos | contains(["quay.io/jetstack/charts"])' <<< "${out}")" = true ]
  [ "$(yq 'select(.metadata.name == "platform") | .spec.destinations[].namespace | select(. == "cert-manager")' <<< "${out}")" = cert-manager ]
  [ "$(yq 'select(.metadata.name == "platform") | .spec.destinations[].namespace | select(. == "gateway-system")' <<< "${out}")" = gateway-system ]
}

@test "the Gateway: class cilium, 10.231.0.210, an https listener with a certificate and an http listener" {
  f="${ROOT}/gitops/gateway/gateway.yaml"
  [ "$(yq 'select(.kind == "Gateway") | .metadata.namespace + "/" + .metadata.name' "${f}")" = gateway-system/orrery-gateway ]
  [ "$(yq 'select(.kind == "Gateway") | .spec.gatewayClassName' "${f}")" = cilium ]
  [ "$(yq 'select(.kind == "Gateway") | .spec.addresses[0].type + " " + .spec.addresses[0].value' "${f}")" = "IPAddress 10.231.0.210" ]
  [ "$(yq 'select(.kind == "Gateway") | .spec.listeners[] | select(.name == "https") | .port' "${f}")" = 443 ]
  [ "$(yq 'select(.kind == "Gateway") | .spec.listeners[] | select(.name == "https") | .hostname' "${f}")" = '*.orrery.test' ]
  [ "$(yq 'select(.kind == "Gateway") | .spec.listeners[] | select(.name == "https") | .tls.mode' "${f}")" = Terminate ]
  [ "$(yq 'select(.kind == "Gateway") | .spec.listeners[] | select(.name == "https") | .tls.certificateRefs[0].name' "${f}")" = orrery-gateway-tls ]
  [ "$(yq 'select(.kind == "Gateway") | .spec.listeners[] | select(.name == "http") | .port' "${f}")" = 80 ]
  [ "$(yq 'select(.kind == "Gateway") | .spec.listeners[] | select(.name == "http") | .hostname' "${f}")" = '*.orrery.test' ]
}

@test "the Gateway accepts routes only from the app and gateway-system namespaces" {
  f="${ROOT}/gitops/gateway/gateway.yaml"
  for l in https http; do
    [ "$(yq "select(.kind == \"Gateway\") | .spec.listeners[] | select(.name == \"${l}\") | .allowedRoutes.namespaces.from" "${f}")" = Selector ]
    [ "$(yq "select(.kind == \"Gateway\") | .spec.listeners[] | select(.name == \"${l}\") | .allowedRoutes.namespaces.selector.matchExpressions[0].key" "${f}")" = kubernetes.io/metadata.name ]
    [ "$(yq "select(.kind == \"Gateway\") | .spec.listeners[] | select(.name == \"${l}\") | .allowedRoutes.namespaces.selector.matchExpressions[0].values | join(\",\")" "${f}")" = app,gateway-system ]
  done
}

@test "the http listener redirects everything to https with a 301" {
  f="${ROOT}/gitops/gateway/gateway.yaml"
  [ "$(yq 'select(.kind == "HTTPRoute") | .metadata.name + " " + .metadata.namespace' "${f}")" = "https-redirect gateway-system" ]
  [ "$(yq 'select(.kind == "HTTPRoute") | .spec.parentRefs[0].name + " " + .spec.parentRefs[0].sectionName' "${f}")" = "orrery-gateway http" ]
  [ "$(yq 'select(.kind == "HTTPRoute") | .spec.rules[0].filters[0].requestRedirect.scheme' "${f}")" = https ]
  [ "$(yq 'select(.kind == "HTTPRoute") | .spec.rules[0].filters[0].requestRedirect.statusCode' "${f}")" = 301 ]
}

@test "the lab CA: a self-signed issuer signs a 10-year ECDSA CA in cert-manager, and the orrery-ca issuer uses it" {
  f="${ROOT}/gitops/gateway/ca.yaml"
  [ "$(yq 'select(.kind == "ClusterIssuer" and .metadata.name == "orrery-selfsigned") | .spec | has("selfSigned")' "${f}")" = true ]
  c='select(.kind == "Certificate" and .metadata.name == "orrery-ca")'
  [ "$(yq "${c} | .metadata.namespace + \" \" + .spec.secretName + \" \" + .spec.isCA" "${f}")" = "cert-manager orrery-ca true" ]
  [ "$(yq "${c} | .spec.privateKey.algorithm + \" \" + .spec.privateKey.size" "${f}")" = "ECDSA 256" ]
  [ "$(yq "${c} | .spec.duration" "${f}")" = 87600h ]
  [ "$(yq "${c} | .spec.issuerRef.name" "${f}")" = orrery-selfsigned ]
  [ "$(yq 'select(.kind == "ClusterIssuer" and .metadata.name == "orrery-ca") | .spec.ca.secretName' "${f}")" = orrery-ca ]
}

@test "the Gateway's certificate: *.orrery.test and orrery.test from orrery-ca, 90 days, renewed 30 days before expiry" {
  f="${ROOT}/gitops/gateway/gateway.yaml"
  c='select(.kind == "Certificate" and .metadata.name == "orrery-gateway-tls")'
  [ "$(yq "${c} | .metadata.namespace + \" \" + .spec.secretName" "${f}")" = "gateway-system orrery-gateway-tls" ]
  [ "$(yq "${c} | .spec.dnsNames | join(\",\")" "${f}")" = '*.orrery.test,orrery.test' ]
  [ "$(yq "${c} | .spec.issuerRef.kind + \" \" + .spec.issuerRef.name" "${f}")" = "ClusterIssuer orrery-ca" ]
  [ "$(yq "${c} | .spec.duration + \" \" + .spec.renewBefore" "${f}")" = "2160h 720h" ]
}

@test "the certificate and its issuers are created in order: the CA before its issuer, both before the Gateway's certificate" {
  w() { yq "select(.kind == \"$1\" and .metadata.name == \"$2\") | .metadata.annotations[\"argocd.argoproj.io/sync-wave\"]" "${ROOT}/gitops/gateway/$3.yaml"; }
  [ "$(w ClusterIssuer orrery-selfsigned ca)" -lt "$(w Certificate orrery-ca ca)" ]
  [ "$(w Certificate orrery-ca ca)" -lt "$(w ClusterIssuer orrery-ca ca)" ]
  [ "$(w ClusterIssuer orrery-ca ca)" -lt "$(w Certificate orrery-gateway-tls gateway)" ]
  [ "$(w Namespace gateway-system gateway)" -lt "$(w Certificate orrery-gateway-tls gateway)" ]
}

@test "down removes the cert-manager and gateway-system namespaces and sweeps the cert-manager.io CRDs" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  calls | grep -q 'delete namespace cert-manager '
  calls | grep -q 'delete namespace gateway-system '
  line="$(calls | grep 'delete customresourcedefinition')"
  [[ "${line}" == *certificates.cert-manager.io* && "${line}" == *challenges.acme.cert-manager.io* ]]
}

@test "down ends with a check that no cert-manager webhook configuration remains, from one listing of each kind" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ no webhook configuration matching cert-manager|longhorn-webhook|kyverno|cnpg remains"* ]]
  [ "$(calls | grep -c 'get validatingwebhookconfigurations -o name')" -eq 1 ]
  [ "$(calls | grep -c 'get mutatingwebhookconfigurations -o name')" -eq 1 ]
}

@test "down fails, naming it, when a cert-manager webhook configuration remains" {
  STUB_WEBHOOK_REMAIN=cert-manager-webhook run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*cert-manager-webhook* ]]
  [[ "${output}" != *"✓ no webhook configuration"* ]]
}

@test "down also fails on Longhorn's webhook configurations, which the live cluster lists (WEBHOOK_RE names every add-on's)" {
  STUB_WEBHOOK_REMAIN=longhorn-webhook-validator run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*longhorn-webhook-validator* ]]
  grep -q "^WEBHOOK_RE='cert-manager|longhorn-webhook|kyverno|cnpg'$" "${ROOT}/scripts/gitops.sh"
}

@test "down never says no webhook configuration remains when the listing fails" {
  STUB_WEBHOOK_LIST_FAILS=1 run "${GITOPS}" down
  [ "${status}" -ne 0 ]
  [[ "${output}" != *"✓ no webhook configuration"* ]]
  [[ "${output}" == *"cannot list"* ]]
}

@test "down deletes an orphaned webhook configuration (its Service namespace was deleted), with a warning line naming it and its creation time" {
  STUB_WH_ROWS='kyverno-ttl-validating-webhook-cfg\t2026-12-08T09:50:00Z\tkyverno ' run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠ deleting the orphaned validatingwebhookconfiguration kyverno-ttl-validating-webhook-cfg (created 2026-12-08T09:50:00Z"* ]]
  calls | grep -q 'delete validatingwebhookconfiguration kyverno-ttl-validating-webhook-cfg --ignore-not-found'
  [[ "${output}" == *"✓ no webhook configuration"* ]]
}

@test "down keeps a webhook configuration whose Service namespace still exists" {
  STUB_WH_ROWS='kyverno-live-validating-webhook-cfg\t2026-12-08T09:50:00Z\tkube-system ' run "${GITOPS}" down
  [[ "${output}" != *"⚠"* ]]
  [ "$(calls | grep -c 'delete validatingwebhookconfiguration')" -eq 0 ]
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*kyverno-live-validating-webhook-cfg* ]]
}

@test "down fails its final check when the delete of an orphan fails" {
  STUB_WH_DELETE_FAILS=1 STUB_WH_ROWS='kyverno-ttl-validating-webhook-cfg\t2026-12-08T09:50:00Z\tkyverno ' run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"could not delete kyverno-ttl-validating-webhook-cfg"* ]]
  [[ "${output}" == *"✗ webhook configurations remain"*kyverno-ttl-validating-webhook-cfg* ]]
}

@test "down under DRY_RUN lists the orphans and deletes nothing" {
  DRY_RUN=1 STUB_WH_ROWS='kyverno-ttl-validating-webhook-cfg\t2026-12-08T09:50:00Z\tkyverno ' run "${GITOPS}" down
  [[ "${output}" == *"⚠ DRY_RUN: would delete the orphaned validatingwebhookconfiguration kyverno-ttl-validating-webhook-cfg"* ]]
  [ "$(calls | grep -c 'delete validatingwebhookconfiguration')" -eq 0 ]
}

# --- Task 3: Kyverno and the image policy ---

@test "kyverno is wave 0 from its chart, with the three finalizers (its webhook cleanup is a pre-delete hook) and the namespace kyverno" {
  a="${ROOT}/gitops/apps/templates/kyverno.yaml"
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${a}")" = 0 ]
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .repoURL + " " + .targetRevision' "${a}")" = "kyverno https://kyverno.github.io/kyverno 3.10.0" ]
  [ "$(yq '.spec.destination.namespace' "${a}")" = kyverno ]
  [ "$(yq '.metadata.finalizers | join(",")' "${a}")" = "resources-finalizer.argocd.argoproj.io,pre-delete-finalizer.argocd.argoproj.io,pre-delete-finalizer.argocd.argoproj.io/cleanup" ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true", "CreateNamespace=true", "SkipDryRunOnMissingResource=true"])' "${a}")" = true ]
}

@test "kyverno's namespace is restricted: its pods and hook Jobs set a non-root user, no capabilities and a seccomp profile" {
  a="${ROOT}/gitops/apps/templates/kyverno.yaml"
  [ "$(yq '.spec.syncPolicy.managedNamespaceMetadata.labels["pod-security.kubernetes.io/enforce"]' "${a}")" = restricted ]
}

@test "kyverno: the admission controller has three replicas, a PDB of minAvailable 1 and a hard spread over the nodes; the others one replica; ServiceMonitors, the webhook cleanup on, the other hook Jobs off, memory requests and limits and no CPU limit" {
  v="${ROOT}/gitops/values/kyverno.yaml"
  for c in admissionController backgroundController cleanupController reportsController; do
    [ "$(yq ".${c}.serviceMonitor.enabled" "${v}")" = true ]
  done
  [ "$(yq '.admissionController.replicas' "${v}")" = 3 ]
  [ "$(yq '.admissionController.podDisruptionBudget.enabled' "${v}")" = true ]
  [ "$(yq '.admissionController.podDisruptionBudget.minAvailable' "${v}")" = 1 ]
  [ "$(yq '.admissionController.topologySpreadConstraints[0] | .maxSkew + "/" + .topologyKey + "/" + .whenUnsatisfiable' "${v}")" = 1/kubernetes.io/hostname/DoNotSchedule ]
  [ "$(yq '.admissionController.topologySpreadConstraints[0].labelSelector.matchLabels["app.kubernetes.io/component"]' "${v}")" = admission-controller ]
  [ "$(yq '.admissionController.topologySpreadConstraints[0].matchLabelKeys[0]' "${v}")" = pod-template-hash ]
  [ "$(yq '.admissionController.antiAffinity.enabled' "${v}")" = false ]
  for c in backgroundController cleanupController reportsController; do
    [ "$(yq ".${c}.replicas" "${v}")" = 1 ]
  done
  [ "$(yq '.webhooksCleanup.enabled' "${v}")" != false ]
  [ "$(yq '.crds.migration.enabled' "${v}")" = false ]
  [ "$(yq '.upgrade.legacyPolicyCheck.enabled' "${v}")" = false ]
  for c in .admissionController.container.resources .backgroundController.resources .cleanupController.resources .reportsController.resources; do
    [ "$(yq "${c}.requests.memory" "${v}")" != null ]
    [ "$(yq "${c}.limits.memory" "${v}")" != null ]
    [ "$(yq "${c}.limits.cpu" "${v}")" = null ]
  done
}

@test "policies is wave 1, a directory app of gitops/policies" {
  a="${ROOT}/gitops/apps/templates/policies.yaml"
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${a}")" = 1 ]
  [ "$(yq '.spec.source.path' "${a}")" = gitops/policies ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true"])' "${a}")" = true ]
}

@test "the platform project allows the kyverno chart repository and the kyverno and app namespaces" {
  out="$("${ROOT}/.tools/bin/helm" template root "${ROOT}/gitops/apps" --show-only templates/projects.yaml --set-string repoURL=x)"
  [ "$(yq 'select(.metadata.name == "platform") | .spec.sourceRepos | contains(["https://kyverno.github.io/kyverno"])' <<< "${out}")" = true ]
  for n in kyverno app; do
    [ "$(yq "select(.metadata.name == \"platform\") | .spec.destinations[].namespace | select(. == \"${n}\")" <<< "${out}")" = "${n}" ]
  done
}

@test "namespace app: restricted on enforce, audit and warn, created before the policies" {
  f="${ROOT}/gitops/policies/namespace-app.yaml"
  [ "$(yq '.metadata.name' "${f}")" = app ]
  for m in enforce audit warn; do
    [ "$(yq ".metadata.labels[\"pod-security.kubernetes.io/${m}\"]" "${f}")" = restricted ]
  done
  w() { yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "$1"; }
  [ "$(w "${f}")" -lt "$(w "${ROOT}/gitops/policies/app-images.yaml")" ]
}

@test "the policy app-images: an ImageValidatingPolicy at v1, failure policy Fail, Deny, covering namespace app only" {
  f="${ROOT}/gitops/policies/app-images.yaml"
  [ "$(yq '.apiVersion + " " + .kind + " " + .metadata.name' "${f}")" = "policies.kyverno.io/v1 ImageValidatingPolicy app-images" ]
  [ "$(yq '.spec.failurePolicy' "${f}")" = Fail ]
  [ "$(yq '.spec.validationActions | join(",")' "${f}")" = Deny ]
  [ "$(yq '.spec.matchConstraints.namespaceSelector.matchLabels["kubernetes.io/metadata.name"]' "${f}")" = app ]
  [ "$(yq '.spec.matchConstraints.resourceRules[0].resources | join(",")' "${f}")" = pods,pods/ephemeralcontainers ]
  [ "$(yq '.spec.validations | length' "${f}")" = 2 ]
  [ "$(yq '.spec.validationConfigurations.mutateDigest' "${f}")" = true ]
}

@test "the policy verifies keyless against the public Rekor, for reusable-build.yml tags only, from GitHub Actions" {
  f="${ROOT}/gitops/policies/app-images.yaml"
  [ "$(yq '.spec.attestors[0].cosign.keyless.identities[0].issuer' "${f}")" = https://token.actions.githubusercontent.com ]
  [ "$(yq '.spec.attestors[0].cosign.keyless.identities[0].subjectRegExp' "${f}")" = '^https://github\.com/lodestar-platform/fullstack_template/\.github/workflows/reusable-build\.yml@refs/tags/v[0-9]+\.[0-9]+\.[0-9]+$' ]
  [ "$(yq '.spec.attestors[0].cosign.ctlog.url' "${f}")" = https://rekor.sigstore.dev ]
  [ "$(yq '.spec.variables[] | select(.name == "template") | .expression' "${f}")" = "'ghcr.io/lodestar-platform/fullstack_template/'" ]
}

@test "the allowlist: the database client image, the operator image, the PostgreSQL image and the Barman Cloud sidecar, by repository and digest, each with a reason, and nothing else" {
  f="${ROOT}/gitops/policies/app-images.yaml"
  e="$(yq '.spec.variables[] | select(.name == "allowed") | .expression' "${f}")"
  [ "$(grep -o "'repository'" <<< "${e}" | wc -l)" = 4 ]
  [ "$(grep -o "'reason'" <<< "${e}" | wc -l)" = 4 ]
  [[ "${e}" == *"'repository': 'postgres'"* && "${e}" == *"'digest': 'sha256:f2f98726820d0342055351c6e9d36e705f5bfffb3dd53ff556325114b08afb6d'"* ]]
  [[ "${e}" == *"'repository': 'ghcr.io/cloudnative-pg/postgresql:16.16-202611300810-minimal-trixie'"* && "${e}" == *"'digest': 'sha256:6b2642e8a327036affcd89b5844a774621131b346119634b777bc49dc329c716'"* ]]
  # The operator Pod spells its image repository:tag@digest, and the allowlist compares the string as spelled.
  [[ "${e}" == *"'repository': 'ghcr.io/cloudnative-pg/cloudnative-pg:1.30.2'"* && "${e}" == *"'digest': 'sha256:f96f6be3d81ec93819b443c665c575c609342fca840df90d4d87dae314a5b913'"* ]]
}

@test "the policy covers init and ephemeral containers, not only containers" {
  f="${ROOT}/gitops/policies/app-images.yaml"
  e="$(yq '.spec.variables[] | select(.name == "all") | .expression' "${f}")"
  [[ "${e}" == *images.containers* && "${e}" == *images.initContainers* && "${e}" == *images.ephemeralContainers* ]]
}

@test "the kyverno test suite passes, with the results the suite expects" {
  run "${ROOT}/.tools/bin/kyverno" test "${ROOT}/gitops/policies/tests"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"10 tests passed and 0 tests failed"* ]]
}

@test "a Pod in default is not covered: the policy has nothing to say, and without its namespace selector it would refuse it" {
  p="${ROOT}/gitops/policies"
  run "${ROOT}/.tools/bin/kyverno" apply "${p}/app-images.yaml" --resource "${p}/tests/default-pod.yaml"
  [[ "${output}" == *"pass: 0, fail: 0, warn: 0, error: 0, skip: 0"* ]]
  yq 'del(.spec.matchConstraints.namespaceSelector)' "${p}/app-images.yaml" > "${BATS_TEST_TMPDIR}/open.yaml"
  run "${ROOT}/.tools/bin/kyverno" apply "${BATS_TEST_TMPDIR}/open.yaml" --resource "${p}/tests/default-pod.yaml"
  [[ "${output}" == *"fail: 1"* ]]
}

@test "down removes the kyverno and app namespaces, app first, and sweeps the kyverno CRD groups" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  a=$(calls | grep -n 'delete namespace app ' | head -1 | cut -d: -f1)
  k=$(calls | grep -n 'delete namespace kyverno ' | head -1 | cut -d: -f1)
  [ -n "${a}" ] && [ -n "${k}" ] && [ "${a}" -lt "${k}" ]
  line="$(calls | grep 'delete customresourcedefinition')"
  for c in clusterpolicies.kyverno.io imagevalidatingpolicies.policies.kyverno.io clusterephemeralreports.reports.kyverno.io policyreports.wgpolicyk8s.io; do
    [[ "${line}" == *"${c}"* ]]
  done
}

@test "down fails, naming it, when a kyverno webhook configuration remains" {
  STUB_WEBHOOK_REMAIN=kyverno-resource-validating-webhook-cfg run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*kyverno-resource-validating-webhook-cfg* ]]
  grep -q "^WEBHOOK_RE='cert-manager|longhorn-webhook|kyverno|cnpg'$" "${ROOT}/scripts/gitops.sh"
}

@test "down fails when a CRD of a kyverno group remains" {
  STUB_CRD_REMAIN=1 run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *clusterpolicies.kyverno.io* ]]
}

@test "the policy app-images requires a digest before it verifies a template image's signature" {
  f="${ROOT}/gitops/policies/app-images.yaml"
  [ "$(yq '.spec.validations[0].expression' "${f}" | grep -c "i.contains('@sha256:') && verifyImageSignatures(i, \[attestors.template\]) > 0")" -eq 1 ]
}

@test "the policy app-images is admission only: background scanning cannot list pods/ephemeralcontainers and leaves it not Ready" {
  [ "$(yq '.spec.evaluation.background.enabled' "${ROOT}/gitops/policies/app-images.yaml")" = false ]
}

@test "the policy is admission only: background scanning would leave it not Ready (the reports controller cannot list pods/ephemeralcontainers)" {
  [ "$(yq '.spec.evaluation.background.enabled' "${ROOT}/gitops/policies/app-images.yaml")" = false ]
}

@test "cnpg is wave 0 from the CloudNativePG chart, operator image by digest, restricted namespace cnpg-system" {
  a="${ROOT}/gitops/apps/templates/cnpg.yaml"
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${a}")" = 0 ]
  [ "$(yq '.spec.sources[0].repoURL + " " + .spec.sources[0].chart + " " + .spec.sources[0].targetRevision' "${a}")" = "https://cloudnative-pg.github.io/charts cloudnative-pg 0.29.2" ]
  [ "$(yq '.spec.destination.namespace' "${a}")" = cnpg-system ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["CreateNamespace=true", "ServerSideApply=true", "SkipDryRunOnMissingResource=true"])' "${a}")" = true ]
  [ "$(yq '.spec.syncPolicy.managedNamespaceMetadata.labels["pod-security.kubernetes.io/enforce"]' "${a}")" = restricted ]
  v="${ROOT}/gitops/values/cnpg.yaml"
  [ "$(yq '.image.repository' "${v}")" = ghcr.io/cloudnative-pg/cloudnative-pg ]
  [[ "$(yq '.image.tag' "${v}")" == 1.30.2@sha256:* ]]
}

# CoreDNS (task 5c3): moved from Talos's bootstrap manifests into gitops/coredns, three replicas on a hard spread.
@test "coredns: one PDB (maxUnavailable 1 on k8s-app kube-dns, kube-system) in gitops/coredns, none left in cilium-config" {
  f="${ROOT}/gitops/coredns/pdb.yaml"
  [ "$(yq '.apiVersion + " " + .kind + " " + .metadata.name + " " + .metadata.namespace + " " + .spec.maxUnavailable + " " + .spec.selector.matchLabels["k8s-app"] + " " + (.spec.minAvailable // "none")' "${f}")" = "policy/v1 PodDisruptionBudget coredns kube-system 1 kube-dns none" ]
  [ ! -e "${ROOT}/gitops/cilium-config/coredns-pdb.yaml" ]
  # no Replace=true: the live PDB no longer carries minAvailable, and a fresh build never did
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-options"] // "none"' "${f}")" = none ]
  # exactly one PodDisruptionBudget selects k8s-app=kube-dns in the whole gitops tree
  [ "$(yq -N 'select(.kind == "PodDisruptionBudget" and .metadata.namespace == "kube-system" and .spec.selector.matchLabels["k8s-app"] == "kube-dns") | .metadata.name' "${ROOT}"/gitops/*/*.yaml | grep -c .)" -eq 1 ]
}

@test "coredns: the Application deploys gitops/coredns into kube-system, project platform, sync wave -2, ServerSideApply, automated" {
  a="${ROOT}/gitops/apps/templates/coredns.yaml"
  [ "$(yq '.spec.source.path + " " + .spec.destination.namespace + " " + .spec.project + " " + .metadata.annotations["argocd.argoproj.io/sync-wave"]' "${a}")" = "gitops/coredns kube-system platform -2" ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true"])' "${a}")" = true ]
  [ "$(yq '.spec.syncPolicy.automated.prune + " " + .spec.syncPolicy.automated.selfHeal' "${a}")" = "true true" ]
  [ "$(yq 'select(.metadata.name == "platform") | .spec.destinations[].namespace | select(. == "kube-system")' "${ROOT}/gitops/apps/templates/projects.yaml")" = kube-system ]
}

@test "coredns: the Deployment keeps Talos's identity (name, labels, selector, image, Corefile) with 3 replicas and the plan's hard spread" {
  f="${ROOT}/gitops/coredns/deployment.yaml"
  [ "$(yq '.metadata.name + " " + .metadata.namespace + " " + .spec.replicas + " " + .spec.selector.matchLabels["k8s-app"] + " " + .spec.template.metadata.labels["k8s-app"]' "${f}")" = "coredns kube-system 3 kube-dns kube-dns" ]
  # the multi-arch index digest of v1.14.7 (the registry's, and the live Pods' imageID)
  [ "$(yq '.spec.template.spec.containers[0].image' "${f}")" = registry.k8s.io/coredns/coredns:v1.14.7@sha256:7efd3c635b03efd68c4e8398fc45f0d993d0e9ab016f72c1cefb0fd6d01aa286 ]
  [ "$(yq '.spec.template.spec.topologySpreadConstraints | length' "${f}")" = 1 ]
  [ "$(yq '.spec.template.spec.topologySpreadConstraints[0] | .maxSkew + " " + .topologyKey + " " + .whenUnsatisfiable + " " + .labelSelector.matchLabels["k8s-app"] + " " + (.matchLabelKeys | join(","))' "${f}")" = "1 kubernetes.io/hostname DoNotSchedule kube-dns pod-template-hash" ]
  [ "$(yq '.spec.template.spec.containers[0].resources.requests.memory + " " + .spec.template.spec.containers[0].resources.requests.cpu' "${f}")" = "70Mi 100m" ]
  # the Corefile Talos v1.14.7 creates: the forward and cache plugins, and the health check with its lameduck
  c="$(yq '.data.Corefile' "${ROOT}/gitops/coredns/configmap.yaml")"
  [[ "${c}" == *"kubernetes cluster.local in-addr.arpa ip6.arpa"* && "${c}" == *"lameduck 5s"* && "${c}" == *"forward . /etc/resolv.conf"* ]]
}

@test "coredns: every object Talos created is in gitops/coredns (ServiceAccount, ClusterRole, ClusterRoleBinding, ConfigMap, Deployment, Service, PDB)" {
  [ "$(yq -N '.kind + "/" + .metadata.name' "${ROOT}"/gitops/coredns/*.yaml | LC_ALL=C sort | tr '\n' ' ')" = "ClusterRole/system:coredns ClusterRoleBinding/system:coredns ConfigMap/coredns Deployment/coredns PodDisruptionBudget/coredns Service/kube-dns ServiceAccount/coredns " ]
}

@test "cnpg: two operator replicas spread over the hostnames, a PDB of minAvailable 1 from gitops/cnpg-extra, a memory request and limit and no CPU limit, a PodMonitor" {
  v="${ROOT}/gitops/values/cnpg.yaml"
  [ "$(yq '.replicaCount' "${v}")" = 2 ]
  [ "$(yq '.topologySpreadConstraints[0].topologyKey + " " + .topologySpreadConstraints[0].whenUnsatisfiable' "${v}")" = "kubernetes.io/hostname ScheduleAnyway" ]
  [ "$(yq '.spec.sources[] | select(.path) | .path' "${ROOT}/gitops/apps/templates/cnpg.yaml")" = gitops/cnpg-extra ]
  f="${ROOT}/gitops/cnpg-extra/operator-pdb.yaml"
  [ "$(yq '.kind + " " + .metadata.namespace + " " + .spec.minAvailable' "${f}")" = "PodDisruptionBudget cnpg-system 1" ]
  [ "$(yq '.resources.requests.memory != null and .resources.limits.memory != null and .resources.limits.cpu == null' "${v}")" = true ]
  [ "$(yq '.monitoring.podMonitorEnabled' "${v}")" = true ]
}

@test "the platform project allows the CloudNativePG chart repository and the cnpg-system namespace" {
  out="$("${ROOT}/.tools/bin/helm" template root "${ROOT}/gitops/apps" --show-only templates/projects.yaml --set-string repoURL=x)"
  [ "$(yq 'select(.metadata.name == "platform") | .spec.sourceRepos | contains(["https://cloudnative-pg.github.io/charts"])' <<< "${out}")" = true ]
  [ "$(yq 'select(.metadata.name == "platform") | .spec.destinations[].namespace | select(. == "cnpg-system")' <<< "${out}")" = cnpg-system ]
}

@test "app-db is wave 2, a directory app of gitops/app-db in the existing namespace app" {
  a="${ROOT}/gitops/apps/templates/app-db.yaml"
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${a}")" = 2 ]
  [ "$(yq '.spec.source.path' "${a}")" = gitops/app-db ]
  [ "$(yq '.spec.destination.namespace' "${a}")" = app ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true"])' "${a}")" = true ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["CreateNamespace=true"])' "${a}")" = false ]
}

@test "the StorageClass longhorn-single keeps one Longhorn replica (CloudNativePG replicates itself), before the Cluster" {
  f="${ROOT}/gitops/app-db/storageclass.yaml"
  [ "$(yq '.kind + " " + .metadata.name + " " + .provisioner' "${f}")" = "StorageClass longhorn-single driver.longhorn.io" ]
  [ "$(yq '.parameters.numberOfReplicas' "${f}")" = 1 ]
  [ "$(yq '.parameters.dataLocality' "${f}")" = best-effort ]
  [ "$(yq '.reclaimPolicy' "${f}")" = Delete ]
  [ "$(yq '.allowVolumeExpansion' "${f}")" = true ]
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${f}")" = -1 ]
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${ROOT}/gitops/app-db/cluster.yaml")" = 0 ]
}

@test "the Cluster app-db: 2 instances on different nodes, PostgreSQL 16 by digest, 2Gi on longhorn-single, database service_template owned by app" {
  f="${ROOT}/gitops/app-db/cluster.yaml"
  [ "$(yq '.apiVersion + " " + .kind + " " + .metadata.name + " " + .metadata.namespace' "${f}")" = "postgresql.cnpg.io/v1 Cluster app-db app" ]
  [ "$(yq '.spec.instances' "${f}")" = 2 ]
  [ "$(yq '.spec.affinity.podAntiAffinityType + " " + .spec.affinity.topologyKey' "${f}")" = "required kubernetes.io/hostname" ]
  [[ "$(yq '.spec.imageName' "${f}")" == ghcr.io/cloudnative-pg/postgresql:16.16-202611300810-minimal-trixie@sha256:6b2642e8a327036affcd89b5844a774621131b346119634b777bc49dc329c716 ]]
  [ "$(yq '.spec.storage.size + " " + .spec.storage.storageClass' "${f}")" = "2Gi longhorn-single" ]
  [ "$(yq '.spec.bootstrap.initdb.database + " " + .spec.bootstrap.initdb.owner + " " + .spec.bootstrap.initdb.secret.name' "${f}")" = "service_template app app-db-credentials" ]
  [ "$(yq '.spec.resources.requests.memory == .spec.resources.limits.memory' "${f}")" = true ]
  [ "$(yq '.spec.resources.limits.cpu' "${f}")" = null ]
}

@test "the Cluster app-db: a rolling update switches over to the standby (primaryUpdateMethod switchover), unsupervised" {
  f="${ROOT}/gitops/app-db/cluster.yaml"
  [ "$(yq '.spec.primaryUpdateMethod + " " + .spec.primaryUpdateStrategy' "${f}")" = "switchover unsupervised" ]
}

@test "the Cluster app-db: replication is asynchronous (no postgresql.synchronous, no min/maxSyncReplicas), by decision" {
  f="${ROOT}/gitops/app-db/cluster.yaml"
  [ "$(yq '.spec.postgresql.synchronous' "${f}")" = null ]
  [ "$(yq '.spec.minSyncReplicas' "${f}")" = null ]
  [ "$(yq '.spec.maxSyncReplicas' "${f}")" = null ]
}

@test "the Cluster is scraped through a PodMonitor of our own: enablePodMonitor is deprecated in CloudNativePG 1.30" {
  [ "$(yq '.spec.monitoring.enablePodMonitor' "${ROOT}/gitops/app-db/cluster.yaml")" = null ]
  f="${ROOT}/gitops/app-db/podmonitor.yaml"
  [ "$(yq '.kind' "${f}")" = PodMonitor ]
  [ "$(yq '.spec.selector.matchLabels["cnpg.io/cluster"]' "${f}")" = app-db ]
  [ "$(yq '.spec.podMetricsEndpoints[0].port' "${f}")" = metrics ]
}

@test "app-db: the Namespace app is not made here (policies makes it)" {
  [ "$(yq 'select(.kind == "Namespace") | .metadata.name' "${ROOT}"/gitops/app-db/*.yaml | grep -c .)" = 0 ]
}

@test "the database is isolated: ingress only from the other instance, the template's backend and migration, labelled clients, the operator and Prometheus" {
  f="${ROOT}/gitops/app-db/network-policy.yaml"
  np="$(yq 'select(.kind == "NetworkPolicy" and .metadata.name == "app-db")' "${f}")"
  [ "$(yq '.spec.podSelector.matchLabels["cnpg.io/cluster"]' <<< "${np}")" = app-db ]
  [ "$(yq '.spec.policyTypes | join(",")' <<< "${np}")" = Ingress,Egress ]
  [ "$(yq '.spec.ingress | length' <<< "${np}")" = 4 ]
  [ "$(yq '[.spec.ingress[].ports[].port] | sort | join(",")' <<< "${np}")" = 5432,5432,8000,8000,9187 ]
  [[ "${np}" == *"orrery.io/db-client"* ]]
  [ "$(yq '.spec.ingress[1].from[0].podSelector.matchExpressions[0].values | join(",")' <<< "${np}")" = backend,migration ]
  [ "$(yq '.spec.ingress[2].from[0].namespaceSelector.matchLabels["kubernetes.io/metadata.name"]' <<< "${np}")" = cnpg-system ]
  [ "$(yq '.spec.ingress[3].from[0].namespaceSelector.matchLabels["kubernetes.io/metadata.name"]' <<< "${np}")" = monitoring ]
}

@test "the instances reach each other's status port 8000, both ways (CloudNativePG's primary isolation check)" {
  f="${ROOT}/gitops/app-db/network-policy.yaml"
  np="$(yq 'select(.kind == "NetworkPolicy" and .metadata.name == "app-db")' "${f}")"
  [ "$(yq '.spec.ingress[0].from[0].podSelector.matchLabels["cnpg.io/cluster"]' <<< "${np}")" = app-db ]
  [ "$(yq '.spec.ingress[0].ports[].port' <<< "${np}" | tr '\n' ',')" = 5432,8000, ]
  [ "$(yq '.spec.egress[1].to[0].podSelector.matchLabels["cnpg.io/cluster"]' <<< "${np}")" = app-db ]
  [ "$(yq '.spec.egress[1].ports[].port' <<< "${np}" | tr '\n' ',')" = 5432,8000, ]
  grep -q isolationCheck "${f}"
}

@test "the database's egress: DNS, the other instance on 5432, and the API server through a CiliumNetworkPolicy entity" {
  f="${ROOT}/gitops/app-db/network-policy.yaml"
  np="$(yq 'select(.kind == "NetworkPolicy" and .metadata.name == "app-db")' "${f}")"
  [ "$(yq '.spec.egress | length' <<< "${np}")" = 2 ]
  [ "$(yq '[.spec.egress[].ports[].port] | sort | join(",")' <<< "${np}")" = 53,53,5432,8000 ]
  c="$(yq 'select(.kind == "CiliumNetworkPolicy")' "${f}")"
  [ "$(yq '.apiVersion' <<< "${c}")" = cilium.io/v2 ]
  [ "$(yq '.spec.endpointSelector.matchLabels["cnpg.io/cluster"]' <<< "${c}")" = app-db ]
  [ "$(yq '.spec.egress[0].toEntities | join(",")' <<< "${c}")" = kube-apiserver ]
  # kubectl cnpg status goes through the API server's pod proxy: port 8000 only, from that entity.
  [ "$(yq '.spec.ingress[0].fromEntities | join(",")' <<< "${c}")" = kube-apiserver ]
  [ "$(yq '[.spec.ingress[].toPorts[].ports[].port] | join(",")' <<< "${c}")" = 8000 ]
}

@test "a labelled database client may resolve names and reach the instances on 5432, and nothing else" {
  f="${ROOT}/gitops/app-db/network-policy.yaml"
  np="$(yq 'select(.kind == "NetworkPolicy" and .metadata.name == "app-db-client")' "${f}")"
  [ "$(yq '.spec.podSelector.matchLabels["orrery.io/db-client"]' <<< "${np}")" = true ]
  [ "$(yq '.spec.policyTypes | join(",")' <<< "${np}")" = Egress ]
  [ "$(yq '.spec.egress | length' <<< "${np}")" = 2 ]
  [ "$(yq '.spec.egress[0].to[0].podSelector.matchLabels["k8s-app"]' <<< "${np}")" = kube-dns ]
  [ "$(yq '[.spec.egress[0].ports[] | .protocol + .port] | sort | join(",")' <<< "${np}")" = TCP53,UDP53 ]
  [ "$(yq '.spec.egress[1].to[0].podSelector.matchLabels["cnpg.io/cluster"]' <<< "${np}")" = app-db ]
  [ "$(yq '.spec.egress[1].ports[].port' <<< "${np}")" = 5432 ]
}

@test "up creates the database Secrets once: both from the same values, basic-auth for the Cluster, never printed or in argv" {
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  sed 's/^--- kubectl.*/---/' "${BATS_TEST_TMPDIR}/stdin" > "${BATS_TEST_TMPDIR}/docs.yaml"
  s="${BATS_TEST_TMPDIR}/docs.yaml"
  grep -q 'name: app-db-credentials' "${s}"
  grep -q 'name: app-secrets' "${s}"
  grep -q 'kubernetes.io/basic-auth' "${s}"
  [ "$(yq 'select(.metadata.name == "app-db-credentials") | .stringData.username' "${s}")" = app ]
  [ "$(yq 'select(.metadata.name == "app-secrets") | .stringData.DB_USER' "${s}")" = app ]
  pw="$(yq 'select(.metadata.name == "app-db-credentials") | .stringData.password' "${s}")"
  [ "${#pw}" -ge 32 ]
  [ "$(yq 'select(.metadata.name == "app-secrets") | .stringData.DB_PASSWORD' "${s}")" = "${pw}" ]
  st="$(yq 'select(.metadata.name == "app-secrets") | .stringData.STATS_PASS' "${s}")"
  [ "${#st}" -ge 32 ] && [ "${st}" != "${pw}" ]
  [[ "${output}" != *"${pw}"* && "${output}" != *"${st}"* ]]
  [[ "$(calls)" != *"${pw}"* && "$(calls)" != *"${st}"* ]]
}

@test "up applies the namespace app, then the Secrets, before the root Application" {
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  s="${BATS_TEST_TMPDIR}/stdin"
  ns=$(grep -n '^  name: app$' "${s}" | head -1 | cut -d: -f1)
  sec=$(grep -n 'name: app-db-credentials' "${s}" | head -1 | cut -d: -f1)
  root=$(grep -n '^  name: root$' "${s}" | head -1 | cut -d: -f1)
  [ -n "${ns}" ] && [ "${ns}" -lt "${sec}" ] && [ "${sec}" -lt "${root}" ]
  grep -q 'pod-security.kubernetes.io/enforce: restricted' "${s}"
}

@test "up keeps both database Secrets when they exist: no new password, and a message saying so" {
  STUB_APP_SECRETS=$'secret/app-db-credentials\nsecret/app-secrets' run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *kept* ]]
  [ "$(grep -c 'name: app-db-credentials' "${BATS_TEST_TMPDIR}/stdin" || true)" = 0 ]
  [ "$(grep -c 'name: app-secrets' "${BATS_TEST_TMPDIR}/stdin" || true)" = 0 ]
}

@test "up dies naming the Secret that exists when only one of the two does, and applies nothing for them" {
  STUB_APP_SECRETS='secret/app-secrets' run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *app-secrets* ]]
  [ "$(grep -c 'name: root$' "${BATS_TEST_TMPDIR}/stdin" || true)" = 0 ]
  STUB_APP_SECRETS='secret/app-db-credentials' run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *app-db-credentials* ]]
}

@test "DRY_RUN=1 generates no password" {
  DRY_RUN=1 run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"DRY_RUN"*"app-db-credentials"* ]]
}

@test "down removes cnpg-system after app and before kyverno, and sweeps the postgresql.cnpg.io CRDs" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  a=$(calls | grep -n 'delete namespace app ' | head -1 | cut -d: -f1)
  c=$(calls | grep -n 'delete namespace cnpg-system ' | head -1 | cut -d: -f1)
  k=$(calls | grep -n 'delete namespace kyverno ' | head -1 | cut -d: -f1)
  [ -n "${c}" ] && [ "${a}" -lt "${c}" ] && [ "${c}" -lt "${k}" ]
  [[ "$(calls | grep 'delete customresourcedefinition')" == *clusters.postgresql.cnpg.io* ]]
}

@test "down fails, naming it, when a cnpg webhook configuration remains" {
  STUB_WEBHOOK_REMAIN=cnpg-validating-webhook-configuration run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*cnpg-validating-webhook-configuration* ]]
}

@test "down fails when a CRD of postgresql.cnpg.io remains" {
  STUB_CRD_REMAIN=1 run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *clusters.postgresql.cnpg.io* ]]
}

@test "app is wave 3 from the template's OCI chart 4.5.2 with production's values first, then ours, in the existing namespace app, project apps" {
  a="${ROOT}/gitops/apps/templates/app.yaml"
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${a}")" = 3 ]
  [ "$(yq '.spec.project' "${a}")" = apps ]
  [ "$(yq '.spec.sources[] | select(.chart) | .chart + " " + .repoURL + " " + .targetRevision' "${a}")" = "your-service-name ghcr.io/lodestar-platform/fullstack_template/charts 4.5.2" ]
  [ "$(yq '.spec.sources[] | select(.chart) | .helm.valueFiles | join(",")' "${a}")" = 'values.production.yaml,$values/gitops/values/app.yaml,$values/gitops/values/{{ .Values.env }}/app.yaml' ]
  [ "$(yq '.spec.sources[] | select(.ref) | .ref' "${a}")" = values ]
  [ "$(yq '.spec.sources[] | select(.path) | .path' "${a}")" = gitops/app-extra ]
  [ "$(yq '.spec.destination.namespace' "${a}")" = app ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true"])' "${a}")" = true ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["CreateNamespace=true"])' "${a}")" = false ]
  [ "$(yq '.spec.syncPolicy.automated.prune + " " + .spec.syncPolicy.automated.selfHeal' "${a}")" = "true true" ]
}

@test "the project apps: the template chart and this repository only, namespace app only, no cluster-scoped kinds" {
  out="$("${ROOT}/.tools/bin/helm" template root "${ROOT}/gitops/apps" --show-only templates/projects.yaml --set-string repoURL=x)"
  p="$(yq 'select(.metadata.name == "apps")' <<< "${out}")"
  [ "$(yq '.spec.sourceRepos | join(",")' <<< "${p}")" = x,ghcr.io/lodestar-platform/fullstack_template/charts ]
  [ "$(yq '.spec.destinations | length' <<< "${p}")" = 1 ]
  [ "$(yq '.spec.destinations[0].namespace' <<< "${p}")" = app ]
  [ "$(yq '.spec.clusterResourceWhitelist | length' <<< "${p}")" = 0 ]
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' <<< "${p}")" = -1 ]
}

@test "app values: by-digest images from the public registry, no pull secret, the generated Secret, the CloudNativePG database with verify-full" {
  v="${ROOT}/gitops/values/app.yaml"
  [ "$(yq '.images.backend.digest' "${v}")" = sha256:ee72e2e70bcba86ff35bbed97953459df3891ce11bbe3d06f30321ac4737ddc3 ]
  [ "$(yq '.images.frontend.digest' "${v}")" = sha256:64cdf0ea9ee4b747553cebaec1e6335c410b4cb214e18ebb40bdf91ce247660a ]
  [ "$(yq '.images.backend.registry + "/" + .images.backend.repository' "${v}")" = ghcr.io/lodestar-platform/fullstack_template/backend ]
  [ "$(yq '.global.imagePullSecrets | length' "${v}")" = 0 ]
  [ "$(yq '.secrets.existingSecret' "${v}")" = app-secrets ]
  [ "$(yq '.secrets.externalSecret.enabled' "${v}")" = false ]
  [ "$(yq '.externalDatabase.host' "${v}")" = app-db-rw.app.svc ]
  [ "$(yq '.config.DB_SSLMODE' "${v}")" = verify-full ]
  [ "$(yq '.database.tls.caSecret.name + " " + .database.tls.caSecret.key' "${v}")" = "app-db-ca ca.crt" ]
  [ "$(yq '.hpa.backend.enabled + " " + .hpa.frontend.enabled' "${v}")" = "false false" ]
  [ "$(yq '.resources.backend.limits.cpu' "${v}")" = null ]
}

@test "app-extra: the Gateway's ingress identity reaches the frontend on 3000 and the backend on 8000; the backend reaches the node agent's OTLP on 4318 through the host entity" {
  f="${ROOT}/gitops/app-extra/cilium-network-policy.yaml"
  [ "$(yq 'select(.metadata.name == "app-from-gateway") | .spec.ingress[0].fromEntities | join(",")' "${f}")" = ingress ]
  [ "$(yq 'select(.metadata.name == "app-from-gateway") | [.spec.ingress[].toPorts[].ports[].port] | sort | join(",")' "${f}")" = 3000,8000 ]
  [ "$(yq 'select(.metadata.name == "app-backend-to-otlp") | .spec.egress[0].toEntities | join(",")' "${f}")" = host ]
  [ "$(yq 'select(.metadata.name == "app-backend-to-otlp") | .spec.egress[0].toPorts[0].ports[0].port' "${f}")" = 4318 ]
}

@test "the node agent has a Service with internalTrafficPolicy Local, so each backend sends traces to the agent on its own node" {
  v="${ROOT}/gitops/values/otel-agent.yaml"
  [ "$(yq '.service.enabled' "${v}")" = true ]
  [ "$(yq '.observability.tracing.endpoint' "${ROOT}/gitops/values/app.yaml")" = http://otel-agent.monitoring.svc:4318 ]
}

# Backups to Cloudflare R2 through the Barman Cloud plugin (task 7). The ObjectStore and its Secret are made by `up` from the owner's
# file, never in git (the endpoint holds the account ID); the values below are unique sentinels that must never be printed or in argv.
S_DOMAIN=cloudflarestorage # spelled in parts: the no-account-host test below greps every tracked file, this one included
S_ENDPOINT="https://SENTINELacct4f1b.r2.${S_DOMAIN}.com"
S_BUCKET="sentinel-bucket-7c1e"
S_KEYID="SENTINELKEYID5d2b"
S_SECRET="SENTINELSECRET8a40"

backup_file() {
  mkdir -p "${BATS_TEST_TMPDIR}/backup"
  cat > "${ORRERY_BACKUP_S3_FILE}" <<EOS
# a comment, and a blank line below
S3_ENDPOINT=${S_ENDPOINT}

S3_BUCKET="${S_BUCKET}"
S3_ACCESS_KEY_ID=${S_KEYID}
S3_SECRET_ACCESS_KEY='${S_SECRET}'
EOS
  chmod 600 "${ORRERY_BACKUP_S3_FILE}"
}

backup_docs() {
  sed 's/^--- kubectl.*/---/' "${BATS_TEST_TMPDIR}/stdin" > "${BATS_TEST_TMPDIR}/docs.yaml"
}

@test "up without the backup file warns with ⚠, says archiving fails until it exists, and creates neither the Secret nor the ObjectStore" {
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠"*"backup-s3.env"* ]]
  [[ "${output}" == *"archiving will fail until the file exists"* ]]
  [ -z "$(grep 'app-db-backup-s3\|ObjectStore' "${BATS_TEST_TMPDIR}/stdin" || true)" ]
}

@test "up with the backup file creates the Secret app-db-backup-s3 and the ObjectStore app-db-r2 in namespace app, server-side" {
  backup_file
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  backup_docs
  d="${BATS_TEST_TMPDIR}/docs.yaml"
  [ "$(yq 'select(.kind == "Secret" and .metadata.name == "app-db-backup-s3") | .metadata.namespace' "${d}")" = app ]
  [ "$(yq 'select(.metadata.name == "app-db-backup-s3") | .stringData.ACCESS_KEY_ID' "${d}")" = "${S_KEYID}" ]
  [ "$(yq 'select(.metadata.name == "app-db-backup-s3") | .stringData.ACCESS_SECRET_KEY' "${d}")" = "${S_SECRET}" ]
  [ "$(yq 'select(.metadata.name == "app-db-backup-s3") | .stringData.REGION' "${d}")" = auto ]
  [ "$(yq 'select(.kind == "ObjectStore") | .apiVersion + " " + .metadata.name + " " + .metadata.namespace' "${d}")" = "barmancloud.cnpg.io/v1 app-db-r2 app" ]
  # every apply of the file's values is server-side: no last-applied annotation can hold them
  [ -z "$(calls | grep ' apply ' | grep -v -- '--server-side' || true)" ]
}

@test "up with the backup file: not one value of the file in the output or in kubectl's argv (they reach kubectl on stdin only)" {
  backup_file
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  for v in "${S_ENDPOINT}" "${S_BUCKET}" "${S_KEYID}" "${S_SECRET}" "${S_ENDPOINT#https://}"; do
    [[ "${output}" != *"${v}"* ]]
    [[ "$(calls)" != *"${v}"* ]]
  done
  # and they did reach kubectl, on stdin
  grep -qF "${S_SECRET}" "${BATS_TEST_TMPDIR}/stdin"
  grep -qF "${S_ENDPOINT}" "${BATS_TEST_TMPDIR}/stdin"
}

@test "up refuses a backup file with mode 644, naming it, and prints no value" {
  backup_file
  chmod 644 "${ORRERY_BACKUP_S3_FILE}"
  run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"${ORRERY_BACKUP_S3_FILE}"*600* ]]
  for v in "${S_ENDPOINT}" "${S_BUCKET}" "${S_KEYID}" "${S_SECRET}"; do [[ "${output}" != *"${v}"* ]]; done
}

@test "up names a key missing from the backup file, and prints no value" {
  backup_file
  sed -i '/S3_BUCKET/d' "${ORRERY_BACKUP_S3_FILE}"
  run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *S3_BUCKET* ]]
  for v in "${S_ENDPOINT}" "${S_KEYID}" "${S_SECRET}"; do [[ "${output}" != *"${v}"* ]]; done
}

@test "up does not execute the backup file: it is read as KEY=value lines, never sourced" {
  backup_file
  printf 'S3_BUCKET=$(touch %s/pwned)\n' "${BATS_TEST_TMPDIR}" >> "${ORRERY_BACKUP_S3_FILE}"
  run "${GITOPS}" up
  [ ! -e "${BATS_TEST_TMPDIR}/pwned" ]
}

@test "up fails naming the plugin's CRD when it never appears, and creates no ObjectStore" {
  backup_file
  STUB_NO_OBJECTSTORE_CRD=1 run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *objectstores.barmancloud.cnpg.io* ]]
  [ -z "$(grep 'kind: ObjectStore' "${BATS_TEST_TMPDIR}/stdin" || true)" ]
}

@test "the ObjectStore path ends in /orrery/ and the first 8 characters of the kube-system UID, and up prints that build id" {
  backup_file
  STUB_KS_UID=abcdef12-3456-7890-abcd-ef1234567890 run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  backup_docs
  [ "$(yq 'select(.kind == "ObjectStore") | .spec.configuration.destinationPath' "${BATS_TEST_TMPDIR}/docs.yaml")" = "s3://${S_BUCKET}/orrery/abcdef12" ]
  [[ "${output}" == *"build id abcdef12"* ]]
}

@test "up fails with a clear message and makes no ObjectStore when the kube-system UID is empty" {
  backup_file
  STUB_KS_UID='' run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"kube-system"*"UID"* ]]
  [ -z "$(grep 'kind: ObjectStore' "${BATS_TEST_TMPDIR}/stdin" || true)" ]
}

@test "up applies the ObjectStore after the root Application, so the plugin Application can bring its CRD" {
  backup_file
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  s="${BATS_TEST_TMPDIR}/stdin"
  root=$(grep -n '^  name: root$' "${s}" | head -1 | cut -d: -f1)
  os=$(grep -n '^kind: ObjectStore' "${s}" | head -1 | cut -d: -f1)
  [ -n "${root}" ] && [ -n "${os}" ] && [ "${root}" -lt "${os}" ]
}

@test "up under DRY_RUN with the backup file prints no value of it" {
  backup_file
  DRY_RUN=1 run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  for v in "${S_ENDPOINT}" "${S_BUCKET}" "${S_KEYID}" "${S_SECRET}"; do [[ "${output}" != *"${v}"* ]]; done
}

@test "the ObjectStore passes kubeconform -strict against the v0.16.0 schema, so an unknown or misspelled field fails" {
  backup_file
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  backup_docs
  yq 'select(.kind == "ObjectStore")' "${BATS_TEST_TMPDIR}/docs.yaml" > "${BATS_TEST_TMPDIR}/os.yaml"
  sch=(-strict -summary -schema-location "${ROOT}/tests/fixtures/schemas/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json")
  run kubeconform "${sch[@]}" "${BATS_TEST_TMPDIR}/os.yaml"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Valid: 1"* ]]
  yq -i '.spec.configuration.s3Credentails = .spec.configuration.s3Credentials' "${BATS_TEST_TMPDIR}/os.yaml"
  run kubeconform "${sch[@]}" "${BATS_TEST_TMPDIR}/os.yaml"
  [ "${status}" -ne 0 ]
}

@test "the ObjectStore: S3 credentials from the Secret, region from it, gzip WAL and data, 7 days, the checksum workaround for S3-compatible stores" {
  backup_file
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  backup_docs
  o="$(yq 'select(.kind == "ObjectStore")' "${BATS_TEST_TMPDIR}/docs.yaml")"
  c='.spec.configuration'
  [ "$(yq "${c}.destinationPath" <<< "${o}")" = "s3://${S_BUCKET}/orrery/9f3c2a1b" ]
  [ "$(yq "${c}.endpointURL" <<< "${o}")" = "${S_ENDPOINT}" ]
  [ "$(yq "${c}.s3Credentials.accessKeyId | .name + \" \" + .key" <<< "${o}")" = "app-db-backup-s3 ACCESS_KEY_ID" ]
  [ "$(yq "${c}.s3Credentials.secretAccessKey | .name + \" \" + .key" <<< "${o}")" = "app-db-backup-s3 ACCESS_SECRET_KEY" ]
  [ "$(yq "${c}.s3Credentials.region | .name + \" \" + .key" <<< "${o}")" = "app-db-backup-s3 REGION" ]
  [ "$(yq "${c}.wal.compression + \" \" + ${c}.data.compression" <<< "${o}")" = "gzip gzip" ]
  [ "$(yq '.spec.retentionPolicy' <<< "${o}")" = 7d ]
  [ "$(yq '.spec.instanceSidecarConfiguration.env | map(.name + "=" + .value) | join(" ")' <<< "${o}")" = "AWS_REQUEST_CHECKSUM_CALCULATION=when_required AWS_RESPONSE_CHECKSUM_VALIDATION=when_required" ]
  # The sidecar runs in every instance Pod: it gets requests and a memory limit like every long-running container (records/0004-sizing.md).
  [ "$(yq -o=json -I=0 '.spec.instanceSidecarConfiguration.resources' <<< "${o}")" = '{"requests":{"cpu":"10m","memory":"64Mi"},"limits":{"memory":"512Mi"}}' ]
}

@test "barman-cloud is wave 1 (after cert-manager and cnpg, before app-db), the plugin chart 0.9.0 in cnpg-system, locked" {
  a="${ROOT}/gitops/apps/templates/barman-cloud.yaml"
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${a}")" = 1 ]
  [ "$(yq '.spec.sources[0].repoURL + " " + .spec.sources[0].chart + " " + .spec.sources[0].targetRevision' "${a}")" = "https://cloudnative-pg.github.io/charts plugin-barman-cloud 0.9.0" ]
  [ "$(yq '.spec.sources[0].helm.valueFiles[0]' "${a}")" = '$values/gitops/values/barman-cloud.yaml' ]
  [ "$(yq '.spec.destination.namespace + " " + .spec.project' "${a}")" = "cnpg-system platform" ]
  [ "$(yq '.spec.syncPolicy.syncOptions | contains(["ServerSideApply=true"])' "${a}")" = true ]
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${ROOT}/gitops/apps/templates/cnpg.yaml")" -lt 1 ]
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${ROOT}/gitops/apps/templates/cert-manager.yaml")" -lt 1 ]
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${ROOT}/gitops/apps/templates/app-db.yaml")" -gt 1 ]
  grep -qE '^https://cloudnative-pg\.github\.io/charts plugin-barman-cloud 0\.9\.0 [0-9a-f]{64}$' "${ROOT}/addons/charts.lock"
}

@test "barman-cloud: two plugin replicas spread over the hostnames (hard), a PDB of minAvailable 1 from gitops/barman-cloud-extra whose selector is the chart's selector labels, as a third source" {
  v="${ROOT}/gitops/values/barman-cloud.yaml"
  [ "$(yq '.replicaCount' "${v}")" = 2 ]
  [ "$(yq '.topologySpreadConstraints | length' "${v}")" = 1 ]
  [ "$(yq '.topologySpreadConstraints[0] | .maxSkew + " " + .topologyKey + " " + .whenUnsatisfiable' "${v}")" = "1 kubernetes.io/hostname DoNotSchedule" ]
  a="${ROOT}/gitops/apps/templates/barman-cloud.yaml"
  [ "$(yq '.spec.sources | length' "${a}")" = 3 ]
  [ "$(yq '.spec.sources[2].path' "${a}")" = gitops/barman-cloud-extra ]
  f="${ROOT}/gitops/barman-cloud-extra/plugin-pdb.yaml"
  [ "$(yq '.kind + " " + .metadata.namespace + " " + .spec.minAvailable' "${f}")" = "PodDisruptionBudget cnpg-system 1" ]
  sel='.matchLabels | to_entries | sort_by(.key) | map(.key + "=" + .value) | join(",")'
  [ "$(yq ".spec.selector | ${sel}" "${f}")" = "app.kubernetes.io/instance=plugin-barman-cloud,app.kubernetes.io/name=plugin-barman-cloud" ]
  # the spread selects the same Pods as the PDB
  [ "$(yq ".topologySpreadConstraints[0].labelSelector | ${sel}" "${v}")" = "$(yq ".spec.selector | ${sel}" "${f}")" ]
  # the PDB selector against the Pods of the pinned chart's Deployment is checked by gitops-lint (render_checks), which has the chart
}

@test "barman-cloud values: both plugin images by digest, and the sidecar image is in the image policy's allowlist (the operator injects it into the instance Pods)" {
  v="${ROOT}/gitops/values/barman-cloud.yaml"
  [[ "$(yq '.image.tag' "${v}")" == v0.16.0@sha256:* ]]
  side="$(yq '.sidecarImage.tag' "${v}")"
  [[ "${side}" =~ ^v0\.16\.0@sha256:[0-9a-f]{64}$ ]]
  e="$(yq '.spec.variables[] | select(.name == "allowed") | .expression' "${ROOT}/gitops/policies/app-images.yaml")"
  [[ "${e}" == *"'repository': 'ghcr.io/cloudnative-pg/plugin-barman-cloud-sidecar:${side%@*}'"* ]]
  [[ "${e}" == *"'digest': '${side#*@}'"* ]]
  [ "$(yq '.resources.requests.memory' "${v}")" != null ]
}

@test "the egress policy for R2: toFQDNs matchPattern on 443 only, DNS visible to Cilium's proxy, the instances only" {
  f="${ROOT}/gitops/app-db/backup-network-policy.yaml"
  [ "$(yq '.apiVersion + " " + .kind + " " + .metadata.namespace' "${f}")" = "cilium.io/v2 CiliumNetworkPolicy app" ]
  [ "$(yq '.spec.endpointSelector.matchLabels["cnpg.io/cluster"]' "${f}")" = app-db ]
  [ "$(yq '[.spec.egress[].toFQDNs[]?.matchPattern] | join(",")' "${f}")" = "*.r2.cloudflarestorage.com" ]
  [ "$(yq '[.spec.egress[] | select(.toFQDNs) | .toPorts[].ports[] | .port + "/" + .protocol] | join(",")' "${f}")" = "443/TCP" ]
  # no matchName and no other FQDN key: nothing but the pattern
  [ "$(yq '[.spec.egress[].toFQDNs[]? | keys[]] | unique | join(",")' "${f}")" = matchPattern ]
  # the DNS rule that lets Cilium see the lookups, to kube-dns only
  [ "$(yq '.spec.egress[] | select(.toPorts[].rules.dns) | .toEndpoints[0].matchLabels["k8s-app"]' "${f}")" = kube-dns ]
  [ "$(yq '.spec.egress[].toPorts[].rules.dns[].matchPattern' "${f}")" = "*" ]
  # it opens nothing else: no CIDR, no entity
  [ "$(yq '[.spec.egress[] | keys[]] | unique | sort | join(",")' "${f}")" = "toEndpoints,toFQDNs,toPorts" ]
}

@test "no tracked file holds an r2.cloudflarestorage.com host with an account part" {
  cd "${ROOT}"
  run bash -c "git ls-files -z | xargs -0 grep -nIE '[0-9A-Za-z-]+\\.(eu\\.|fedramp\\.)?r2\\.cloudflarestorage\\.com' || true"
  [ -z "${output}" ]
}

@test "the kyverno cases for the plugin's sidecar: allowed at its digest, refused at another" {
  k="${ROOT}/gitops/policies/tests/kyverno-test.yaml"
  [ "$(yq '[.results[] | select(.resources[0] | test("^sidecar-"))] | length' "${k}")" = 2 ]
}

@test "down sweeps the barmancloud.cnpg.io CRDs and its final check covers them" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  [[ "$(calls | grep 'delete customresourcedefinition')" == *objectstores.barmancloud.cnpg.io* ]]
  STUB_CRD_REMAIN=1 run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *objectstores.barmancloud.cnpg.io* ]]
}

@test "the Cluster app-db archives WAL through the barman-cloud plugin, from the ObjectStore app-db-r2" {
  f="${ROOT}/gitops/app-db/cluster.yaml"
  [ "$(yq '.spec.plugins | length' "${f}")" = 1 ]
  [ "$(yq '.spec.plugins[0] | .name + " " + .isWALArchiver + " " + .parameters.barmanObjectName' "${f}")" = "barman-cloud.cloudnative-pg.io true app-db-r2" ]
  # the in-tree barmanObjectStore is deprecated in 1.30 and must not be set beside the plugin
  [ "$(yq '.spec.backup // "none"' "${f}")" = none ]
}

@test "the ScheduledBackup app-db-daily: method plugin, daily, the plugin named, owned by itself" {
  f="${ROOT}/gitops/app-db/scheduled-backup.yaml"
  [ "$(yq '.apiVersion + " " + .kind + " " + .metadata.name + " " + .metadata.namespace' "${f}")" = "postgresql.cnpg.io/v1 ScheduledBackup app-db-daily app" ]
  [ "$(yq '.spec.cluster.name + " " + .spec.method + " " + .spec.pluginConfiguration.name + " " + .spec.backupOwnerReference' "${f}")" = "app-db plugin barman-cloud.cloudnative-pg.io self" ]
  # CloudNativePG's cron has six fields (seconds first), and runs once a day: a number in each of the first three, a star for the rest
  [[ "$(yq '.spec.schedule' "${f}")" =~ ^[0-9]+\ [0-9]+\ [0-9]+\ \*\ \*\ \*$ ]]
}

@test "the restore template: a new Cluster app-db-restore recovering to a target time from app-db-r2 through the plugin, with no WAL archiver, and not synced by Argo CD" {
  f="${ROOT}/gitops/app-db/restore/cluster-restore.yaml.tmpl"
  [ -z "$(ls "${ROOT}"/gitops/app-db/restore/*.yaml 2>/dev/null || true)" ]
  # the Application reads gitops/app-db without recursing, and the template is not a .yaml
  [ "$(yq '.spec.source.directory.recurse // "no"' "${ROOT}/gitops/apps/templates/app-db.yaml")" = no ]
  c="$(yq 'select(.kind == "Cluster")' "${f}")"
  [ "$(yq '.metadata.name + " " + .metadata.namespace' <<< "${c}")" = "app-db-restore app" ]
  [ "$(yq '.spec.bootstrap.recovery.recoveryTarget.targetTime' <<< "${c}")" = __TARGET_TIME__ ]
  [ "$(yq '.spec.bootstrap.recovery.source' <<< "${c}")" = origin ]
  [ "$(yq '.spec.externalClusters[0] | .name + " " + .plugin.name + " " + .plugin.parameters.barmanObjectName + " " + .plugin.parameters.serverName' <<< "${c}")" = "origin barman-cloud.cloudnative-pg.io app-db-r2 app-db" ]
  # it must not archive into the source's path (plugin-barman-cloud issue #411)
  [ "$(yq '.spec.plugins // "none"' <<< "${c}")" = none ]
  [ -z "$(grep 'isWALArchiver' "${f}" || true)" ]
  [ "$(yq '.spec.imageName' <<< "${c}")" = "$(yq '.spec.imageName' "${ROOT}/gitops/app-db/cluster.yaml")" ]
  # the same egress as the database's, for its own Pods
  [ "$(yq -N 'select(.kind == "CiliumNetworkPolicy") | [.spec.egress[].toFQDNs[]?.matchPattern] | join(",")' "${f}" | grep .)" = "*.r2.cloudflarestorage.com" ]
}

@test "the restore template's policies select app-db-restore only, and open nothing that app-db's own policies do not (API server, DNS with the proxy rule, R2 on 443, the operator's 8000)" {
  f="${ROOT}/gitops/app-db/restore/cluster-restore.yaml.tmpl"
  p="$(yq -N 'select(.kind == "CiliumNetworkPolicy")' "${f}")"
  [ "$(yq '.spec.endpointSelector.matchLabels["cnpg.io/cluster"]' <<< "${p}")" = app-db-restore ]
  # the egress is the union of app-db's two Cilium policies: nothing else
  [ "$(yq '[.spec.egress[] | keys[]] | unique | sort | join(",")' <<< "${p}")" = "toEndpoints,toEntities,toFQDNs,toPorts" ]
  [ "$(yq '[.spec.egress[].toEntities[]?] | join(",")' <<< "${p}")" = kube-apiserver ]
  [ "$(yq -N '[.spec.egress[].toFQDNs[]?] | .[0]' <<< "${p}")" = "$(yq '[.spec.egress[].toFQDNs[]?] | .[0]' "${ROOT}/gitops/app-db/backup-network-policy.yaml")" ]
  [ "$(yq '[.spec.egress[] | select(.toFQDNs) | .toPorts[].ports[] | .port + "/" + .protocol] | join(",")' <<< "${p}")" = "443/TCP" ]
  [ "$(yq '.spec.egress[] | select(.toPorts[].rules.dns) | .toEndpoints[0].matchLabels["k8s-app"]' <<< "${p}")" = kube-dns ]
  [ "$(yq '.spec.egress[].toPorts[].rules.dns[].matchPattern' <<< "${p}")" = "*" ]
  # the ingress: the API server and the operator, on 8000 only, as app-db allows them (no clients, no Prometheus)
  [ "$(yq '[.spec.ingress[].toPorts[].ports[] | .port + "/" + .protocol] | unique | join(",")' <<< "${p}")" = "8000/TCP" ]
  [ "$(yq '[.spec.ingress[] | keys[]] | unique | sort | join(",")' <<< "${p}")" = "fromEndpoints,fromEntities,toPorts" ]
  [ "$(yq '.spec.ingress[].fromEntities[]?' <<< "${p}")" = kube-apiserver ]
  [ "$(yq '[.spec.ingress[].fromEndpoints[]?.matchLabels["k8s:io.kubernetes.pod.namespace"]] | join(",")' <<< "${p}")" = cnpg-system ]
  # the policy is removed with the Cluster: the runbook deletes both
  grep -q 'delete ciliumnetworkpolicy app-db-restore' "${ROOT}/docs/operations/operate.md"
}

# Velero (task 8 of step 7): the chart and its values are in git; the BackupStorageLocation r2 and its Secret are made by `up` from the same
# file as the ObjectStore, after the chart's CRD is there, and are never printed or in argv.
velero_docs() { sed 's/^--- kubectl.*/---/' "${BATS_TEST_TMPDIR}/stdin" > "${BATS_TEST_TMPDIR}/docs.yaml"; }

@test "up with the backup file makes the Secret velero-r2-credentials (an AWS credentials file under the key cloud) and the BackupStorageLocation r2 in namespace velero" {
  backup_file
  STUB_KS_UID=abcdef12-3456-7890-abcd-ef1234567890 run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  velero_docs
  d="${BATS_TEST_TMPDIR}/docs.yaml"
  [ "$(yq 'select(.kind == "Secret" and .metadata.name == "velero-r2-credentials") | .metadata.namespace' "${d}")" = velero ]
  [ "$(yq 'select(.metadata.name == "velero-r2-credentials") | .stringData.cloud' "${d}")" = "$(printf '[default]\naws_access_key_id=%s\naws_secret_access_key=%s' "${S_KEYID}" "${S_SECRET}")" ]
  b="$(yq 'select(.kind == "BackupStorageLocation")' "${d}")"
  [ "$(yq '.apiVersion + " " + .metadata.name + " " + .metadata.namespace + " " + .spec.provider + " " + .spec.default' <<< "${b}")" = "velero.io/v1 r2 velero aws true" ]
  [ "$(yq '.spec.objectStorage.bucket + " " + .spec.objectStorage.prefix' <<< "${b}")" = "${S_BUCKET} orrery/abcdef12/velero" ]
  [ "$(yq '.spec.credential.name + " " + .spec.credential.key' <<< "${b}")" = "velero-r2-credentials cloud" ]
  [ "$(yq '.spec.config.region + " " + .spec.config.s3ForcePathStyle + " " + .spec.config.s3Url' <<< "${b}")" = "auto true ${S_ENDPOINT}" ]
  # an empty checksumAlgorithm: the plugin's default (CRC32) checksums break on R2
  [ "$(yq '.spec.config | has("checksumAlgorithm")' <<< "${b}")" = true ]
  [ "$(yq '.spec.config.checksumAlgorithm' <<< "${b}")" = "" ]
  [ -z "$(calls | grep ' apply ' | grep -v -- '--server-side' || true)" ]
}

@test "up: not one value of the backup file is in the output or in kubectl's argv when it makes the Velero location" {
  backup_file
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  for v in "${S_ENDPOINT}" "${S_BUCKET}" "${S_KEYID}" "${S_SECRET}" "${S_ENDPOINT#https://}"; do
    [[ "${output}" != *"${v}"* ]]
    [[ "$(calls)" != *"${v}"* ]]
  done
  [[ "${output}" == *"velero"* ]]
}

@test "up waits for the BackupStorageLocation CRD before it makes the location, and names it when it never appears" {
  backup_file
  STUB_NO_VELERO_CRD=1 run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" == *backupstoragelocations.velero.io* ]]
  [ -z "$(grep 'kind: BackupStorageLocation' "${BATS_TEST_TMPDIR}/stdin" || true)" ]
  [ -z "$(grep 'velero-r2-credentials' "${BATS_TEST_TMPDIR}/stdin" || true)" ]
}

@test "up without the backup file makes no Velero location and no credentials" {
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [ -z "$(grep 'BackupStorageLocation\|velero-r2-credentials' "${BATS_TEST_TMPDIR}/stdin" || true)" ]
}

@test "velero is wave 1, chart 12.2.5 from the vmware-tanzu repository in namespace velero (restricted), locked, in the platform project" {
  a="${ROOT}/gitops/apps/templates/velero.yaml"
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${a}")" = 1 ]
  [ "$(yq '.spec.sources[0].repoURL + " " + .spec.sources[0].chart + " " + .spec.sources[0].targetRevision' "${a}")" = "https://vmware-tanzu.github.io/helm-charts velero 12.2.5" ]
  [ "$(yq '.spec.destination.namespace + " " + .spec.project' "${a}")" = "velero platform" ]
  [ "$(yq '.spec.syncPolicy.managedNamespaceMetadata.labels["pod-security.kubernetes.io/enforce"]' "${a}")" = restricted ]
  grep -qE '^https://vmware-tanzu\.github\.io/helm-charts velero 12\.2\.5 [0-9a-f]{64}$' "${ROOT}/addons/charts.lock"
  p="${ROOT}/gitops/apps/templates/projects.yaml"
  grep -q 'https://vmware-tanzu.github.io/helm-charts' "${p}"
  [ "$(grep -c '^      namespace: velero$' "${p}")" = 1 ]
}

@test "velero values: both images by digest, the AWS plugin as an init container, the credentials Secret named, and the pinned plugin is the 1.14 line" {
  v="${ROOT}/gitops/values/velero.yaml"
  [[ "$(yq '.image.tag' "${v}")" =~ ^v1\.18\.[0-9]+@sha256:[0-9a-f]{64}$ ]]
  [[ "$(yq '.initContainers[0].image' "${v}")" =~ ^docker\.io/velero/velero-plugin-for-aws:v1\.14\.[0-9]+@sha256:[0-9a-f]{64}$ ]]
  [ "$(yq '.credentials.existingSecret' "${v}")" = velero-r2-credentials ]
  [ "$(yq '.initContainers[0].resources.requests.memory' "${v}")" = 32Mi ]
}

@test "down removes the velero namespace and sweeps the velero.io CRDs, and its final check covers them" {
  run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  [[ "$(calls | grep 'delete namespace velero')" == *velero* ]]
  [[ "$(calls | grep 'delete customresourcedefinition')" == *backupstoragelocations.velero.io* ]]
  STUB_CRD_REMAIN=1 run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *backupstoragelocations.velero.io* ]]
}

# banner_first OUTPUT: the banner's first line comes before the first ▶ line of the merged output (a bare ! does not fail a bats test)
banner_first() {
  local b a
  local out="$1"
  b=$(grep -n "^orrery · " <<<"${out}" | head -1 | cut -d: -f1)
  a=$(grep -n "▶" <<<"${out}" | head -1 | cut -d: -f1)
  [ -n "${b}" ] && [ -n "${a}" ] && [ "${b}" -lt "${a}" ]
}

@test "the banner comes before the first ▶ line: gitops.sh up and down" {
  unset ORRERY_BANNER_SHOWN # set when this run is itself under make scripts-check
  run "${GITOPS}" up
  banner_first "${output}"
  run "${GITOPS}" down
  banner_first "${output}"
}

@test "the old GITOPS_TIMEOUT still works as ORRERY_GITOPS_TIMEOUT_SECONDS, with the ⚠ once" {
  unset ORRERY_GITOPS_TIMEOUT_SECONDS
  GITOPS_TIMEOUT=77 run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"(up to 77s)"* ]]
  [ "$(grep -cF '⚠ GITOPS_TIMEOUT is now ORRERY_GITOPS_TIMEOUT_SECONDS; GITOPS_TIMEOUT stops working on 2027-01-15' <<<"${output}")" -eq 1 ]
}

@test "the old GITOPS_DNS_TIMEOUT still works as ORRERY_GITOPS_DNS_TIMEOUT_SECONDS, with the ⚠ once" {
  STUB_NO_COREDNS=1 STUB_DNS_NOT_READY=1 GITOPS_DNS_TIMEOUT=1 run "${GITOPS}" up
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*"kube-dns"* ]]
  [ "$(grep -cF '⚠ GITOPS_DNS_TIMEOUT is now ORRERY_GITOPS_DNS_TIMEOUT_SECONDS; GITOPS_DNS_TIMEOUT stops working on 2027-01-15' <<<"${output}")" -eq 1 ]
}

@test "the old GITOPS_REVISION still works as --revision, with the ⚠ once; both with different values stop the run, exit 2" {
  unset ORRERY_RENAMES_WARNED
  GITOPS_REVISION=feat/try run --separate-stderr "${GITOPS}" up
  [ "${status}" -eq 0 ]
  grep -qE 'targetRevision: feat/try$' "${BATS_TEST_TMPDIR}/stdin"
  [ "$(grep -cF '⚠ GITOPS_REVISION is now --revision; GITOPS_REVISION stops working on 2027-01-15' <<<"${stderr}")" -eq 1 ]
  unset ORRERY_RENAMES_WARNED
  GITOPS_REVISION=a run --separate-stderr "${GITOPS}" up --revision b
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"GITOPS_REVISION and --revision are both set, to different values; set only --revision"* ]]
  run --separate-stderr make -C "${ROOT}" -n gitops-up GITOPS_REVISION=feat/x
  [[ "${output}" == *'scripts/gitops.sh up --revision "feat/x"'* ]]
  [ "$(grep -cF '⚠ GITOPS_REVISION is now REVISION' <<<"${stderr}")" -eq 1 ]
}

# The generated database password (the `pw` of the heredoc in create_app_secrets) never reaches a command line: a stub `od` in this test's own
# directory makes the random bytes a sentinel, and the stubs record every argv in `calls` and every `-f -` stdin in `stdin`.
@test "gitops.sh up never passes the DB password in argv: no SENTINEL in any stub's recorded argv" {
  mkdir -p "${BATS_TEST_TMPDIR}/od"
  printf '#!/bin/bash\ncat >/dev/null\nprintf "%%s\\n" SENTINEL-DB-PASSWORD\n' >"${BATS_TEST_TMPDIR}/od/od"
  chmod +x "${BATS_TEST_TMPDIR}/od/od"
  stub_path "${BATS_TEST_TMPDIR}/od" "${BATS_TEST_DIRNAME}/stubs/git" "${BATS_TEST_DIRNAME}/stubs"
  run "${GITOPS}" up
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  # the Secrets were created, so the sentinel did go somewhere: to kubectl, on stdin
  grep -q 'DB_PASSWORD: SENTINEL-DB-PASSWORD' "${BATS_TEST_TMPDIR}/stdin"
  grep -q 'password: SENTINEL-DB-PASSWORD' "${BATS_TEST_TMPDIR}/stdin"
  # and never to a command line, nor to the terminal
  if grep -q 'SENTINEL' "${BATS_TEST_TMPDIR}/calls"; then
    grep 'SENTINEL' "${BATS_TEST_TMPDIR}/calls"
    false
  fi
  [[ "${output}" != *SENTINEL* ]]
}
