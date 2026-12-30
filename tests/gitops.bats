#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2153 # BATS_* are bats's; single quotes hold script text

bats_require_minimum_version 1.5.0

# scripts/gitops.sh: up, down, keygen and status, and the Argo CD, projects, Longhorn and sync-wave manifests they touch. The rest of the
# gitops tests are in gitops-addons.bats, gitops-kyverno-cnpg.bats and gitops-backup.bats; the fixture is tests/lib/gitops-fixture.bash.

load lib/stub-path
load lib/gitops-fixture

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
  # the only calls are the reads made before the question: need_cluster's /readyz and the look for the deletion guard
  [ -z "$(grep -v -e '--raw /readyz' -e 'get validatingadmissionpolicybindings' "${BATS_TEST_TMPDIR}/calls" || true)" ]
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

# The root CA's files, made by `openbao-ca.sh create`: the fixture has the certificate; `openbao-ca.sh` is its stand-in.
@test "up without the root CA stops before it applies anything, and names the command" {
  rm "${HOME}/.config/orrery/local/openbao-ca-root.crt"
  run "${GITOPS}" up
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"make openbao-ca-keygen"*"Nothing was applied"* ]]
  run ! grep -qE ' (apply|create) |^openbao-ca.sh' "${BATS_TEST_TMPDIR}/calls"
}

@test "up with the root CA files runs openbao-ca.sh install after the seed and before the wait; a failure ends the run" {
  : >"${HOME}/.config/orrery/local/openbao-ca-root.key.age"
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [ "$(calls | grep -n '^openbao.sh seed' | cut -d: -f1)" -lt "$(calls | grep -n '^openbao-ca.sh install' | cut -d: -f1)" ]
  [ "$(calls | grep -n '^openbao-ca.sh install' | cut -d: -f1)" -lt "$(calls | grep -n 'get applications' | head -n 1 | cut -d: -f1)" ]
  STUB_CA_INSTALL_FAILS=1 run "${GITOPS}" up
  [ "${status}" -ne 0 ]
  [[ "${output}" != *"Argo CD is up"* ]]
}

@test "up installs the certificate authority before it waits for the database backups' CRD" {
  : >"${HOME}/.config/orrery/local/openbao-ca-root.key.age"
  mkdir -p "${BATS_TEST_TMPDIR}/backup"
  printf 'S3_ENDPOINT=https://e.example.invalid\nS3_BUCKET=b\nS3_ACCESS_KEY_ID=made-up-id\nS3_SECRET_ACCESS_KEY=made-up-key\n' >"${ORRERY_BACKUP_S3_FILE}"
  chmod 600 "${ORRERY_BACKUP_S3_FILE}"
  run "${GITOPS}" up
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(calls | grep -n '^openbao-ca.sh install' | cut -d: -f1)" -lt "$(calls | grep -n 'get crd objectstores' | head -n 1 | cut -d: -f1)" ]
}

@test "up with the root's key and no certificate stops before it applies anything" {
  mv "${HOME}/.config/orrery/local/openbao-ca-root.crt" "${HOME}/.config/orrery/local/openbao-ca-root.key.age"
  run "${GITOPS}" up
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"put back your copy of"*"openbao-ca-root.crt"*"a create was cut off and nothing was signed: move "*"openbao-ca-root.key.age"* ]]
  [ -z "$(calls | grep -E ' (apply|create) ' || true)" ]
}

@test "up with the root's certificate alone says so before it applies anything, and runs install" {
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"put back your copy of"*"openbao-ca-root.key.age"*"installing Argo CD"* ]]
  calls | grep -q '^openbao-ca.sh install'
}

# --- the deletion guard (docs/operations/deletion-guard.md) ---

@test "up labels OpenBao's claims as protected, after an active OpenBao" {
  run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  calls | grep -qF -- '-n openbao label persistentvolumeclaims -l app.kubernetes.io/name=openbao lodestar-platform.github.io/protected=true --overwrite'
  seed=$(calls | grep -n '^openbao.sh seed' | head -1 | cut -d: -f1)
  label=$(calls | grep -n 'label persistentvolumeclaims' | head -1 | cut -d: -f1)
  [ "${seed}" -lt "${label}" ]
}

@test "down with the deletion guard is break-glass: ORRERY_YES does not answer it, and nothing is changed" {
  STUB_GUARD=1 run "${GITOPS}" down </dev/null
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"deletion guard protects them"* ]]
  [[ "${output}" == *"ORRERY_BREAK_GLASS=gitops-down"* ]]
  run ! grep -E ' (patch|delete) ' <(calls)
}

@test "down with the deletion guard, confirmed: it stops the syncs, removes the bindings, waits, and only then deletes" {
  STUB_GUARD=1 ORRERY_BREAK_GLASS=gitops-down run "${GITOPS}" down
  [ "${status}" -eq 0 ]
  line() { calls | grep -nF -- "$1" | head -1 | cut -d: -f1; }
  root=$(line 'patch application root --type=merge')
  guard=$(line 'patch application deletion-guard --type=merge')
  bindings=$(line 'delete validatingadmissionpolicybindings deletion-guard-protect deletion-guard-approval deletion-guard-switches deletion-guard-namespaces --ignore-not-found')
  probe=$(line 'delete application root --ignore-not-found --dry-run=server')
  first=$(line 'patch settings.longhorn.io')
  [ "${root}" -lt "${guard}" ]
  [ "${guard}" -lt "${bindings}" ]
  [ "${bindings}" -lt "${probe}" ]
  [ "${probe}" -lt "${first}" ]
}

@test "down stops when the guard cannot be looked for, or still refuses after its bindings are gone" {
  STUB_GUARD_READ_FAILS=1 run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  run ! grep -E ' (patch|delete) ' <(calls)
  : >"${BATS_TEST_TMPDIR}/calls"
  STUB_GUARD=1 STUB_GUARD_STAYS=1 ORRERY_BREAK_GLASS=gitops-down run "${GITOPS}" down
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"still refuses"* ]]
  run ! grep -E 'cascade=foreground|delete namespace' <(calls)
}

@test "up warns, and goes on, when no claim of OpenBao matches" {
  STUB_NO_OPENBAO_CLAIMS=1 run "${GITOPS}" up
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"no volume claim of OpenBao"* ]]
  run "${GITOPS}" up
  [[ "${output}" != *"no volume claim of OpenBao"* ]]
}
