# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
bats_require_minimum_version 1.5.0

# scripts/check/gitops-lint.sh: a step that validated nothing must not pass (silence is never success).

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  F="${ROOT}/scripts/check/gitops-lint.sh"
  export PATH="${ROOT}/.tools/bin:${PATH}"
  unset CI GITHUB_ACTIONS NO_COLOR
}

# step_script BODY: the script's step_check function, with the library, then BODY.
step_script() {
  {
    printf '#!/bin/bash\nsource "%s/scripts/lib/common.sh"\n' "${ROOT}"
    sed -n '/^step_check() {/,/^}/p' "${F}"
    printf '%s\nsummary\n' "$1"
  } >"${BATS_TEST_TMPDIR}/s.sh"
  chmod +x "${BATS_TEST_TMPDIR}/s.sh"
}

@test "a step whose kubeconform found 0 resources fails" {
  step_script 'zero() { echo "Summary: 0 resource found in 0 file - Valid: 0, Invalid: 0, Errors: 0, Skipped: 0"; }
step_check "empty" 11 zero'
  run "${BATS_TEST_TMPDIR}/s.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*empty* ]]
  [[ "${output}" != *"✓ empty"* ]]
}

@test "a step below its floor fails, naming the count and the floor" {
  step_script 'few() { echo "Summary: 5 resources found parsing stdin - Valid: 5, Invalid: 0, Errors: 0, Skipped: 0"; }
step_check "few" 11 few'
  run "${BATS_TEST_TMPDIR}/s.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*5*11* ]]
}

@test "a step at its floor passes, with the count in the line" {
  step_script 'ok11() { echo "Summary: 11 resources found in 1 file - Valid: 11, Invalid: 0, Errors: 0, Skipped: 0"; }
step_check "enough" 11 ok11'
  run "${BATS_TEST_TMPDIR}/s.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ enough: Summary: 11 resources found"* ]]
}

# conform_script BODY: the script's conform function with a kubeconform that BODY defines; it counts its calls in ${N}.
conform_script() {
  {
    printf '#!/bin/bash\nset -Eeuo pipefail\nsource "%s/scripts/lib/common.sh"\n' "${ROOT}"
    sed -n '/^conform() {/,/^}/p' "${F}"
    printf 'N=%q\nsleep() { :; }\nconform_once() { echo x >>"${N}"; %s; }\nconform a.yaml\n' "${BATS_TEST_TMPDIR}/n" "$1"
  } >"${BATS_TEST_TMPDIR}/c.sh"
}

@test "a schema that does not come is asked for again, and the good run is the one shown" {
  conform_script 'if [[ "$(wc -l <"${N}")" -lt 3 ]]; then echo "x failed validation: failed downloading schema at y"; return 1; fi; echo "Summary: 11 resources found"'
  run bash "${BATS_TEST_TMPDIR}/c.sh"
  [ "${status}" -eq 0 ]
  [ "$(wc -l <"${BATS_TEST_TMPDIR}/n")" -eq 3 ]
  [[ "${output}" == *"Summary: 11 resources found" && "${output}" != *"failed validation"* ]]
}

@test "a schema that never comes fails after 3 tries, and a wrong resource fails at the first" {
  conform_script 'echo "failed downloading schema at y"; return 1'
  run bash "${BATS_TEST_TMPDIR}/c.sh"
  [ "${status}" -eq 1 ]
  [ "$(wc -l <"${BATS_TEST_TMPDIR}/n")" -eq 3 ]
  [[ "${output}" == *"failed downloading schema at y"* ]]
  rm "${BATS_TEST_TMPDIR}/n"
  conform_script 'echo "a.yaml - Service x is invalid"; return 1'
  run bash "${BATS_TEST_TMPDIR}/c.sh"
  [ "${status}" -eq 1 ]
  [ "$(wc -l <"${BATS_TEST_TMPDIR}/n")" -eq 1 ]
}

@test "a summary that cannot be read fails" {
  step_script 'odd() { echo "nothing useful"; }
step_check "odd" 1 odd'
  run "${BATS_TEST_TMPDIR}/s.sh"
  [ "${status}" -eq 1 ]
}

@test "kubeconform ignores a file with no .yaml suffix: the script's temp files have one" {
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: x\n' >"${BATS_TEST_TMPDIR}/plain"
  run kubeconform -summary "${BATS_TEST_TMPDIR}/plain"
  [[ "${output}" == *"0 resource found in 0 file"* ]]
  bare="$(grep -E 'mktemp\)' "${F}" || true)"
  [ -z "${bare}" ]
  [ "$(grep -c -- 'mktemp --suffix=.yaml' "${F}")" -ge 2 ]
}

@test "the floors are variables, with a comment on how to update them" {
  grep -q '^FLOOR_APPS=' "${F}"
  grep -q '^FLOOR_DIRS=' "${F}"
  grep -q '^FLOOR_RENDER=' "${F}"
}

# policy_tests DIR FLOOR: the kyverno test step of gitops-lint.sh.
policy_script() {
  {
    printf '#!/bin/bash\nsource "%s/scripts/lib/common.sh"\n' "${ROOT}"
    sed -n '/^policy_tests() {/,/^}/p' "${F}"
    printf '%s\nsummary\n' "$1"
  } >"${BATS_TEST_TMPDIR}/p.sh"
  chmod +x "${BATS_TEST_TMPDIR}/p.sh"
}

@test "a failing kyverno test case fails the gitops-lint step, naming the test output" {
  mkdir -p "${BATS_TEST_TMPDIR}/t"
  cp "${ROOT}"/gitops/policies/tests/*.yaml "${BATS_TEST_TMPDIR}/t/"
  cp "${ROOT}/gitops/policies/"*.yaml "${BATS_TEST_TMPDIR}/"
  # busybox in app is refused: expecting a pass must fail the suite
  sed -i '0,/result: fail/s//result: pass/' "${BATS_TEST_TMPDIR}/t/kyverno-test.yaml"
  policy_script "policy_tests '${BATS_TEST_TMPDIR}/t' 1"
  run "${BATS_TEST_TMPDIR}/p.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"* ]]
  [[ "${output}" != *"✓"* ]]
}

@test "the kyverno test step passes on the real suite, with the count in the line, and fails below its floor" {
  policy_script "policy_tests '${ROOT}/gitops/policies/tests' 10"
  run "${BATS_TEST_TMPDIR}/p.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓"*"16 kyverno tests passed"* ]]
  policy_script "policy_tests '${ROOT}/gitops/policies/tests' 99"
  run "${BATS_TEST_TMPDIR}/p.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*": 16 tests ran, at least 99 expected"* ]]
}

@test "gitops-lint runs the kyverno test step on gitops/policies/tests, with a floor variable, and lints the policy files" {
  grep -q '^FLOOR_POLICY_TESTS=' "${F}"
  grep -q 'policy_tests gitops/policies/tests "${FLOOR_POLICY_TESTS}"' "${F}"
  grep -q 'gitops/policies/\*.yaml' "${F}"
}

# render_checks FILE...: the replica and PodDisruptionBudget assertions on the rendered charts (offline here, on a fixture).
rc_script() {
  {
    printf '#!/bin/bash\nsource "%s/scripts/lib/common.sh"\n' "${ROOT}"
    sed -n '/^render_checks() {/,/^}/p' "${F}"
    printf 'render_checks "$@"\nsummary\n'
  } >"${BATS_TEST_TMPDIR}/r.sh"
  chmod +x "${BATS_TEST_TMPDIR}/r.sh"
  cp "${ROOT}"/tests/fixtures/render-checks/*.yaml "${BATS_TEST_TMPDIR}/"
}

@test "render_checks passes on a render with the expected replicas and PDBs" {
  rc_script
  run "${BATS_TEST_TMPDIR}/r.sh" "${BATS_TEST_TMPDIR}/render.yaml" "${BATS_TEST_TMPDIR}/pdbs.yaml"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ rendered charts"* ]]
}

@test "render_checks names each wrong thing: admission replicas, its PDB, another controller, the operator, a missing PDB, a label mismatch" {
  rc_script
  R="${BATS_TEST_TMPDIR}/render.yaml"
  sed -i '0,/replicas: 3/s//replicas: 1/' "${R}"
  sed -i 's/whenUnsatisfiable: DoNotSchedule/whenUnsatisfiable: ScheduleAnyway/' "${R}"
  sed -i '/matchLabelKeys:/,+1d' "${R}"
  sed -i 's/minAvailable: 1/minAvailable: 0/' "${R}"
  sed -i '/kyverno-cleanup-controller/{n;n;s/replicas: 1/replicas: 3/}' "${R}"
  sed -i 's/app.kubernetes.io\/instance: cnpg/app.kubernetes.io\/instance: other/' "${R}"
  sed -i '/name: coredns/,/^---$/d' "${BATS_TEST_TMPDIR}/pdbs.yaml"
  run "${BATS_TEST_TMPDIR}/r.sh" "${R}" "${BATS_TEST_TMPDIR}/pdbs.yaml"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"the Kyverno admission controller's replicas: expected 3, found 1"* ]]
  [[ "${output}" == *"the Kyverno admission controller's topology spread: expected 1/kubernetes.io/hostname/DoNotSchedule, found 1/kubernetes.io/hostname/ScheduleAnyway"* ]]
  [[ "${output}" == *"(matchLabelKeys): expected pod-template-hash, found none"* ]]
  [[ "${output}" == *"PodDisruptionBudget minAvailable: expected 1, found 0"* ]]
  [[ "${output}" == *"the Kyverno cleanup controller's replicas: expected 1, found 3"* ]]
  [[ "${output}" == *"the PodDisruptionBudget coredns: expected coredns, found nothing"* ]]
  [[ "${output}" == *"app.kubernetes.io/instance of the operator Pods"* ]]
}

@test "render_checks fails on the operator at one replica, and gitops-lint calls it on the render and the two PDB directories" {
  rc_script
  sed -i '/name: cnpg-cloudnative-pg/{n;n;s/replicas: 2/replicas: 1/}' "${BATS_TEST_TMPDIR}/render.yaml"
  run "${BATS_TEST_TMPDIR}/r.sh" "${BATS_TEST_TMPDIR}/render.yaml" "${BATS_TEST_TMPDIR}/pdbs.yaml"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"the CloudNativePG operator's replicas: expected 2, found 1"* ]]
  grep -q 'render_checks "${t}" gitops/cilium-config/\*.yaml gitops/coredns/\*.yaml gitops/cnpg-extra/\*.yaml gitops/barman-cloud-extra/\*.yaml' "${F}"
}

@test "render_checks names a memory request or limit that is not the recorded one (Prometheus, the Argo CD controller, Loki)" {
  rc_script
  R="${BATS_TEST_TMPDIR}/render.yaml"
  sed -i 's/memory: 1408Mi/memory: 600Mi/; s/memory: 1552Mi/memory: 1Gi/; /name: loki/,$ s/memory: 448Mi/memory: 200Mi/' "${R}"
  run "${BATS_TEST_TMPDIR}/r.sh" "${R}" "${BATS_TEST_TMPDIR}/pdbs.yaml"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Prometheus's memory request: expected 1408Mi, found 600Mi"* ]]
  [[ "${output}" == *"the memory limits of argocd-application-controller/application-controller: expected 1552Mi, found 1Gi"* ]]
  [[ "${output}" == *"the memory requests of loki/loki: expected 448Mi, found 200Mi"* ]]
}

@test "render_checks fails on an app image pinned by a tag, naming it" {
  rc_script
  sed -i 's#ghcr.io/example/frontend@sha256:[0-9a-f]*#ghcr.io/example/frontend:1.2.3#' "${BATS_TEST_TMPDIR}/render.yaml"
  run "${BATS_TEST_TMPDIR}/r.sh" "${BATS_TEST_TMPDIR}/render.yaml" "${BATS_TEST_TMPDIR}/pdbs.yaml"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"the app's image ghcr.io/example/frontend:1.2.3 is not pinned by @sha256:"* ]]
}

@test "render_checks names the Barman Cloud plugin's replicas, memory request, and an image pinned by a tag (the plugin's or the sidecar's)" {
  rc_script
  R="${BATS_TEST_TMPDIR}/render.yaml"
  sed -i '/name: plugin-barman-cloud$/,/^---$/ {s/replicas: 2/replicas: 1/; s/memory: 64Mi/memory: 32Mi/; s/@sha256:[0-9a-f]*"/"/}' "${R}"
  sed -i 's#plugin-barman-cloud-sidecar:v0.16.0@sha256:[0-9a-f]*#plugin-barman-cloud-sidecar:v0.16.0#' "${R}"
  run "${BATS_TEST_TMPDIR}/r.sh" "${R}" "${BATS_TEST_TMPDIR}/pdbs.yaml"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"the Barman Cloud plugin's replicas: expected 2, found 1"* ]]
  [[ "${output}" == *"the memory requests of plugin-barman-cloud/barman-cloud: expected 64Mi, found 32Mi"* ]]
  [[ "${output}" == *"the plugin image ghcr.io/cloudnative-pg/plugin-barman-cloud:v0.16.0 is not pinned by @sha256:"* ]]
  [[ "${output}" == *"the plugin sidecar image ghcr.io/cloudnative-pg/plugin-barman-cloud-sidecar:v0.16.0 is not pinned by @sha256:"* ]]
}

@test "render_checks names a plugin PodDisruptionBudget whose selector is not on the plugin Pods, and a spread that is not hard" {
  rc_script
  sed -i '/name: plugin-barman-cloud$/,/^---$/ s/whenUnsatisfiable: DoNotSchedule/whenUnsatisfiable: ScheduleAnyway/' "${BATS_TEST_TMPDIR}/render.yaml"
  sed -i '/name: plugin-barman-cloud$/,$ s/app.kubernetes.io\/instance: plugin-barman-cloud/app.kubernetes.io\/instance: other/' "${BATS_TEST_TMPDIR}/pdbs.yaml"
  run "${BATS_TEST_TMPDIR}/r.sh" "${BATS_TEST_TMPDIR}/render.yaml" "${BATS_TEST_TMPDIR}/pdbs.yaml"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"the Barman Cloud plugin's topology spread: expected 1/kubernetes.io/hostname/DoNotSchedule, found 1/kubernetes.io/hostname/ScheduleAnyway"* ]]
  [[ "${output}" == *"app.kubernetes.io/instance of the plugin Pods"* ]]
}

@test "render_checks fails on a migration Job named by the release revision, which never moves under Argo CD" {
  rc_script
  sed -i 's/app-your-service-name-migrate-c0123abcd/app-your-service-name-migrate-r1/' "${BATS_TEST_TMPDIR}/render.yaml"
  run "${BATS_TEST_TMPDIR}/r.sh" "${BATS_TEST_TMPDIR}/render.yaml" "${BATS_TEST_TMPDIR}/pdbs.yaml"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"the app's migration Job is named by its content (migration.jobName: checksum): expected true, found false"* ]]
}

@test "render_checks fails on a migration Job that a time limit removes: Argo CD would make it again" {
  rc_script
  sed -i 's/^  name: app-your-service-name-migrate-c0123abcd$/&\nspec:\n  ttlSecondsAfterFinished: 86400\n---\napiVersion: batch\/v1\nkind: Job\nmetadata:\n  name: other/' "${BATS_TEST_TMPDIR}/render.yaml"
  run "${BATS_TEST_TMPDIR}/r.sh" "${BATS_TEST_TMPDIR}/render.yaml" "${BATS_TEST_TMPDIR}/pdbs.yaml"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"the app's migration Job has no time limit: expected nothing, found 86400"* ]]
}

@test "gitops-lint runs the memory-request check over the render of every chart, the Cilium manifest and the directory manifests, strictly" {
  grep -qF '"${here}/requests.sh" --strict "${t}" talos/manifests/cilium.yaml gitops/*/*.yaml' "${F}"
}

# velero_checks FILE...: Velero renders as cluster objects only, to a location that is not in git (offline here, on tests/fixtures/render-checks/velero.yaml).
vc_script() {
  {
    printf '#!/bin/bash\nsource "%s/scripts/lib/common.sh"\n' "${ROOT}"
    sed -n '/^velero_checks() {/,/^}/p' "${F}"
    printf 'velero_checks "$@"\nsummary\n'
  } >"${BATS_TEST_TMPDIR}/v.sh"
  chmod +x "${BATS_TEST_TMPDIR}/v.sh"
  cp "${ROOT}/tests/fixtures/render-checks/velero.yaml" "${BATS_TEST_TMPDIR}/velero.yaml"
}

@test "velero_checks passes on the render: no location in git, no node agent, no 0.0.0.0/0, the daily Schedule, images by digest" {
  vc_script
  run "${BATS_TEST_TMPDIR}/v.sh" "${BATS_TEST_TMPDIR}/velero.yaml"
  echo "${output}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ velero"* ]]
}

@test "velero_checks names a BackupStorageLocation or VolumeSnapshotLocation in git, a node agent and a 0.0.0.0/0" {
  vc_script
  V="${BATS_TEST_TMPDIR}/velero.yaml"
  printf -- '---\napiVersion: velero.io/v1\nkind: BackupStorageLocation\nmetadata:\n  name: r2\n---\napiVersion: velero.io/v1\nkind: VolumeSnapshotLocation\nmetadata:\n  name: v\n---\napiVersion: apps/v1\nkind: DaemonSet\nmetadata:\n  name: node-agent\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: c\ndata:\n  cidr: 0.0.0.0/0\n' >> "${V}"
  run "${BATS_TEST_TMPDIR}/v.sh" "${V}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"a BackupStorageLocation is in git"* ]]
  [[ "${output}" == *"a VolumeSnapshotLocation is in git"* ]]
  [[ "${output}" == *"a node agent is rendered"* ]]
  [[ "${output}" == *"the render holds 0.0.0.0/0"* ]]
}

@test "velero_checks names a missing Schedule, a wrong ttl, volume snapshots on, an image pinned by a tag and a wrong memory request" {
  vc_script
  V="${BATS_TEST_TMPDIR}/velero.yaml"
  sed -i 's/ttl: 72h/ttl: 24h/; s/snapshotVolumes: false/snapshotVolumes: true/; s/@sha256:[0-9a-f]*"/"/; s/memory: 96Mi/memory: 32Mi/' "${V}"
  run "${BATS_TEST_TMPDIR}/v.sh" "${V}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"expected 72h/false/r2, found 24h/true/r2"* ]]
  [[ "${output}" == *"is not pinned by @sha256:"* ]]
  [[ "${output}" == *"expected 96Mi, found 32Mi"* ]]
  sed -i 's/^kind: Schedule/kind: ConfigMap/' "${V}"
  run "${BATS_TEST_TMPDIR}/v.sh" "${V}"
  [[ "${output}" == *"no Schedule is rendered"* ]]
}

# secret_store_checks FILE...: the stores and the ServiceAccounts of the chart secret-store for monitoring and velero (offline, on objects as it
# renders them).
sc_script() {
  {
    printf '#!/bin/bash\nsource "%s/scripts/lib/common.sh"\n' "${ROOT}"
    sed -n '/^secret_store_checks() {/,/^}/p' "${F}"
    printf 'secret_store_checks "$@"\nsummary\n'
  } >"${BATS_TEST_TMPDIR}/s.sh"
  chmod +x "${BATS_TEST_TMPDIR}/s.sh"
  cat >"${BATS_TEST_TMPDIR}/store.yaml" <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: external-secrets
automountServiceAccountToken: false
---
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata:
  name: openbao
spec:
  provider:
    vault:
      server: https://openbao-active.openbao.svc:8200
      path: platform
      caProvider: {type: ConfigMap, name: openbao-ca, key: ca.crt}
      auth:
        kubernetes: {role: app-velero}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: external-secrets
automountServiceAccountToken: false
---
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata:
  name: openbao
spec:
  provider:
    vault:
      server: https://openbao-active.openbao.svc:8200
      path: platform
      caProvider: {type: ConfigMap, name: openbao-ca, key: ca.crt}
      auth:
        kubernetes: {role: app-monitoring}
---
# another add-on's store, with its namespace: not the chart's
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata:
  name: openbao
  namespace: app
spec:
  provider:
    vault: {path: apps, auth: {kubernetes: {role: app-app-local}}}
YAML
}

@test "secret_store_checks passes on the chart's render and gitops-lint calls it" {
  sc_script
  run "${BATS_TEST_TMPDIR}/s.sh" "${BATS_TEST_TMPDIR}/store.yaml"
  echo "${output}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ secret-store:"* ]]
  grep -q '^when_rendered "${t}.ok" secret-store secret_store_checks "${t}"$' "${F}"
}

@test "secret_store_checks names a wrong role, another path, no CA, a mounted token and a missing store" {
  sc_script
  S="${BATS_TEST_TMPDIR}/store.yaml"
  for e in 's/role: app-velero/role: app-monitoring/:role' 's/role: app-monitoring/role: app-velero/:role' 's/^      path: platform/      path: apps/:path' '/caProvider/d:CA' 's/^automountServiceAccountToken: false/automountServiceAccountToken: true/:automountServiceAccountToken' 's/^  name: openbao$/  name: openbao\n  namespace: x/:SecretStore'; do
    sed "${e%:*}" "${S}" >"${S}.bad"
    run "${BATS_TEST_TMPDIR}/s.sh" "${S}.bad"
    echo "${e}: ${output}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"✗ secret-store:"*"${e##*:}"* ]]
  done
  # one of the two stores is gone
  yq 'select(.kind != "SecretStore" or .spec.provider.vault.auth.kubernetes.role != "app-monitoring")' "${S}" >"${S}.bad"
  run "${BATS_TEST_TMPDIR}/s.sh" "${S}.bad"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗ secret-store:"*"SecretStore"* ]]
}

@test "gitops-lint calls velero_checks on the render of every chart" {
  grep -q '^when_rendered "${t}.ok" velero velero_checks "${t}"$' "${F}"
}

@test "the real values keep Velero to cluster objects: no location, no node agent, no volume snapshots, and a daily Schedule of 72 h" {
  V="${ROOT}/gitops/values/velero.yaml"
  [ "$(yq '.configuration.backupStorageLocation | length' "${V}")" = 0 ]
  [ "$(yq '.configuration.volumeSnapshotLocation | length' "${V}")" = 0 ]
  [ "$(yq '.deployNodeAgent' "${V}")" = false ]
  [ "$(yq '.snapshotsEnabled' "${V}")" = false ]
  [ "$(yq '.schedules.daily.template.snapshotVolumes' "${V}")" = false ]
  [ "$(yq '.schedules.daily.template.ttl' "${V}")" = 72h ]
  [ "$(yq '.schedules.daily.template.storageLocation' "${V}")" = r2 ]
}

# when_rendered MARKER LABEL CMD...: a check that reads the chart render runs only when the render succeeded; else one ✗ line.
render_gate_script() {
  {
    printf '#!/bin/bash\nsource "%s/scripts/lib/common.sh"\n' "${ROOT}"
    sed -n '/^when_rendered() {/,/^}/p' "${F}"
    printf '%s\nsummary\n' "$1"
  } >"${BATS_TEST_TMPDIR}/g.sh"
  chmod +x "${BATS_TEST_TMPDIR}/g.sh"
}

@test "when the chart render failed, each dependent group prints one not-checked line, never found nothing, and the run fails" {
  render_gate_script 'noisy() { fail "velero: item one"; fail "velero: item two found nothing"; }
when_rendered "'"${BATS_TEST_TMPDIR}"'/missing" velero noisy
when_rendered "'"${BATS_TEST_TMPDIR}"'/missing" "rendered charts" noisy
when_rendered "'"${BATS_TEST_TMPDIR}"'/missing" "memory and CPU requests" noisy'
  run "${BATS_TEST_TMPDIR}/g.sh"
  [ "${status}" -eq 1 ]
  [ "$(grep -c 'not checked, the chart render failed (see above)' <<<"${output}")" -eq 3 ]
  [[ "${output}" == *"✗ velero: not checked, the chart render failed (see above)"* ]]
  [[ "${output}" != *"found nothing"* ]]
  [[ "${output}" != *"item one"* ]]
}

@test "when the chart render succeeded, the group runs as before and prints nothing extra" {
  : >"${BATS_TEST_TMPDIR}/ok"
  render_gate_script 'good() { pass "velero: fine"; }
when_rendered "'"${BATS_TEST_TMPDIR}"'/ok" velero good'
  run "${BATS_TEST_TMPDIR}/g.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ velero: fine"* ]]
  [[ "${output}" != *"not checked"* ]]
}

@test "gitops-lint gates velero, rendered charts, the requests allowlists, the collector configs and the ovh checks on the render" {
  grep -q 'when_rendered "${t}.ok" velero velero_checks' "${F}"
  grep -q 'when_rendered "${t}.ok" "rendered charts" render_checks' "${F}"
  grep -q 'when_rendered "${t}.ok" "memory and CPU requests' "${F}"
  grep -q 'when_rendered "${t}.ok" "collector configs' "${F}"
  grep -q '^ovh_checks "${o}.ok" "${o}" gitops/gateway/ovh/gateway.yaml talos/manifests/cilium.ovh.yaml$' "${F}"
}

# the marker is written once per render, after a successful render-apps, and every gate reads the marker of the file it checks
@test "each render marker is written once, after its render-apps, and every gate uses the same marker" {
  [ "$(grep -c ': >"${t}.ok"' "${F}")" -eq 1 ]
  [ "$(grep -c ': >"${o}.ok"' "${F}")" -eq 1 ]
  grep -B1 ': >"${t}.ok"' "${F}" | grep -q 'render-apps >"${t}" || return'
  grep -B1 ': >"${o}.ok"' "${F}" | grep -q 'render-apps >"${o}" || return'
  # a gate on ${t}.ok checks ${t}, a gate on ${o}.ok checks ${o}
  run grep -E 'when_rendered "\$\{o\}\.ok"|ovh_checks "\$\{t\}' "${F}"
  [ "${status}" -eq 1 ]
  run grep -E 'when_rendered "\$\{t\}\.ok" .* "\$\{o\}"' "${F}"
  [ "${status}" -eq 1 ]
  [ "$(grep -c '^when_rendered "${t}.ok" ' "${F}")" -eq 7 ]
}

@test "ovh_checks with a failed render still checks the files that need no render, and says once that the render part was not checked" {
  {
    printf '#!/bin/bash\nsource "%s/scripts/lib/common.sh"\n' "${ROOT}"
    sed -n '/^ovh_checks() {/,/^}/p' "${F}"
    printf 'cd "%s"\novh_checks "%s/missing.ok" "%s/render.yaml" gateway.yaml talos/manifests/cilium.ovh.yaml\nsummary\n' "${BATS_TEST_TMPDIR}" "${BATS_TEST_TMPDIR}" "${BATS_TEST_TMPDIR}"
  } >"${BATS_TEST_TMPDIR}/o.sh"
  chmod +x "${BATS_TEST_TMPDIR}/o.sh"
  mkdir -p "${BATS_TEST_TMPDIR}/gitops/cilium-config/ovh" "${BATS_TEST_TMPDIR}/talos/manifests"
  printf 'kind: Gateway\nmetadata:\n  name: g\nspec: {}\n' >"${BATS_TEST_TMPDIR}/gateway.yaml"
  printf 'kind: ConfigMap\nmetadata:\n  name: cilium-config\ndata:\n  enable-l2-announcements: "true"\n  gateway-api-hostnetwork-enabled: "true"\n' >"${BATS_TEST_TMPDIR}/talos/manifests/cilium.ovh.yaml"
  run "${BATS_TEST_TMPDIR}/o.sh"
  [ "${status}" -eq 1 ]
  [ "$(grep -c 'not checked, the chart render failed' <<<"${output}")" -eq 1 ]
  [[ "${output}" == *"enables L2 announcements"* ]]
}

# signer_script CHART_VERSION: the script's signer_check against the real image rule and an Application of that version.
signer_script() {
  printf 'spec:\n  sources:\n    - chart: app\n      targetRevision: %s\n    - ref: values\n' "$1" >"${BATS_TEST_TMPDIR}/app.yaml"
  {
    printf '#!/bin/bash\nsource "%s/scripts/lib/common.sh"\n' "${ROOT}"
    sed -n '/^signer_check() {/,/^}/p' "${F}"
    printf 'signer_check %q %q\nsummary\n' "${BATS_TEST_TMPDIR}/app.yaml" "${2:-${ROOT}/gitops/policies/app-images.yaml}"
  } >"${BATS_TEST_TMPDIR}/sg.sh"
}

@test "the image signer passes for the release its attestor names, and for a chart of before 6.0.0" {
  for v in 8.0.0 4.5.2; do
    signer_script "${v}"
    run bash "${BATS_TEST_TMPDIR}/sg.sh"
    [ "${status}" -eq 0 ]
  done
}

@test "the image signer fails for a release no attestor names, or an attestor the rule does not use" {
  signer_script 8.1.0
  run bash "${BATS_TEST_TMPDIR}/sg.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"✗"*"refs/tags/v8.1.0"* ]]
  sed 's/\[attestors\.shared\]/[attestors.template]/' "${ROOT}/gitops/policies/app-images.yaml" >"${BATS_TEST_TMPDIR}/p.yaml"
  signer_script 8.0.0 "${BATS_TEST_TMPDIR}/p.yaml"
  run bash "${BATS_TEST_TMPDIR}/sg.sh"
  [ "${status}" -eq 1 ]
}

@test "gitops-lint runs the image signer check on the app and the image rule" {
  grep -qxF 'signer_check gitops/apps/templates/app.yaml gitops/policies/app-images.yaml' "${F}"
}
