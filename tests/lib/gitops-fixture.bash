# shellcheck shell=bash disable=SC2154,SC2034 # BATS_* are bats's; ROOT, GITOPS and calls are read by the files that load this
# Shared by the gitops*.bats files (`load lib/gitops-fixture`): the fixture repository, the key and password files and the stubs every test of
# scripts/gitops.sh starts from. It defines setup() and calls(); each file adds its own helpers.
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
