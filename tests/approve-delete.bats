#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016,SC2030,SC2031 # BATS_* are bats's; single quotes hold script text; each test exports its own stub setting

bats_require_minimum_version 1.5.0

# scripts/approve-delete.sh with a stand-in kubectl that keeps the object in a file, and the deletion guard's Application. What the guard
# itself refuses is proven on a kind cluster (records/findings.md).

load lib/stub-path

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  export S="${BATS_TEST_TMPDIR}/state" HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${S}" "${HOME}" "${BATS_TEST_TMPDIR}/bin"
  : >"${S}/log"
  stub_path "${BATS_TEST_TMPDIR}/bin"
  export ORRERY_KUBECONFIG_FILE="${BATS_TEST_TMPDIR}/kube.cfg" ORRERY_APPROVE_POLL_SECONDS=1
  unset CI GITHUB_ACTIONS
  : >"${ORRERY_KUBECONFIG_FILE}"
  object '"labels": {"lodestar-platform.github.io/protected": "true"},'
  cat >"${BATS_TEST_TMPDIR}/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${S}/log"
case "$*" in
  *"get --raw /readyz"*) [[ -z "${STUB_NO_API:-}" ]] || exit 1 ;;
  *" get "*jsonpath*) [[ ! -f "${S}/object" ]] || cat "${S}/now" ;;
  *" get "*"-o name"*) [[ -z "${STUB_NO_LIST:-}" ]] || exit 1; printf '%b' "${STUB_LIST:-}" ;;
  *" get "*"-o json"*) [[ -f "${S}/object" ]] || { echo 'Error from server (NotFound)' >&2; exit 1; }; cat "${S}/object" ;;
  *" annotate "*"delete-approved- "*) [[ -z "${STUB_KEEP:-}" ]] || exit 1; rm -f "${S}/stored" ;;
  *" annotate "*)
    # stored, and the answer is lost
    [[ -z "${STUB_LOST:-}" ]] || { : >"${S}/stored"; echo 'error: unexpected EOF' >&2; exit 1; }
    [[ -z "${STUB_REFUSE:-}" ]] || { echo 'denied: deletion-guard: only an approver may set it' >&2; exit 1; }
    [[ -z "${STUB_GONE:-}" ]] || rm "${S}/object" ;;
  *) exit 1 ;;
esac
STUB
  chmod +x "${BATS_TEST_TMPDIR}/bin/kubectl"
}
# object LABELS: the claim openbao/data-openbao-0, one day old.
object() {
  printf '{"apiVersion": "v1", "kind": "PersistentVolumeClaim", "metadata": {%s "name": "data-openbao-0", "namespace": "openbao", "uid": "uid-1", "creationTimestamp": "%s"}}\n' \
    "$1" "$(date -u -d '-1 day' +%Y-%m-%dT%H:%M:%SZ)" >"${S}/object"
  echo 'uid-1 ' >"${S}/now"
}
approve() { run python3 -I "${ROOT}/tests/tty_run.py" "$@" -- "${ROOT}/scripts/approve-delete.sh" pvc data-openbao-0 openbao; }
has() { [[ "${output}" == *"$1"* ]] || { echo "no: $1"; echo "${output}"; false; }; }
wrote() { grep -c 'annotate .*delete-approved=uid-1 .*delete-approved-at=' "${S}/log" || true; }
took_back() { grep -c 'annotate .*delete-approved- .*delete-approved-at-$' "${S}/log" || true; }

@test "without a terminal nothing is read or written" {
  run "${ROOT}/scripts/approve-delete.sh" pvc data-openbao-0 openbao </dev/null
  [ "${status}" -eq 2 ]
  has "needs a terminal"
  [ ! -s "${S}/log" ]
}

@test "without a kind or a name, or with an option in their place, it is misuse" {
  run "${ROOT}/scripts/approve-delete.sh" pvc
  [ "${status}" -eq 2 ]
  run "${ROOT}/scripts/approve-delete.sh" pvc --all openbao
  [ "${status}" -eq 2 ]
  for bad in a/b A,b; do
    run "${ROOT}/scripts/approve-delete.sh" pvc "${bad}" openbao
    [ "${status}" -eq 2 ]
    has "NAME and NAMESPACE are names of one object"
    run "${ROOT}/scripts/approve-delete.sh" pvc data-openbao-0 "${bad}"
    [ "${status}" -eq 2 ]
    has "NAME and NAMESPACE are names of one object"
  done
  [ ! -s "${S}/log" ]
}

@test "without a kubeconfig, or with an API that does not answer, nothing is written" {
  STUB_NO_API=1 approve
  [ "${status}" -eq 2 ]
  has "does not answer"
  rm "${ORRERY_KUBECONFIG_FILE}"
  approve
  [ "${status}" -eq 1 ]
  has "run: make up"
  [ "$(wrote)" = 0 ]
}

@test "it shows the object, writes its UID and the time, and takes it back on Enter" {
  approve --when "Type the object's name" --type data-openbao-0 --when "press Enter" --type ''
  [ "${status}" -eq 0 ]
  has "PersistentVolumeClaim"
  has "namespace: openbao"
  has "UID: uid-1"
  has "age: 1d"
  has "holds until"
  has "kubectl --kubeconfig ${ORRERY_KUBECONFIG_FILE} delete persistentvolumeclaim data-openbao-0 -n openbao"
  [ "$(wrote)" = 1 ]
  [ "$(took_back)" = 1 ]
  grep -qE 'delete-approved-at=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z' "${S}/log"
  # every call names the kubeconfig, and none deletes
  run grep -v -- "^--kubeconfig ${ORRERY_KUBECONFIG_FILE} " "${S}/log"
  [ -z "${output}" ]
  run ! grep -E ' delete ' "${S}/log"
}

@test "DRY_RUN=1 and -n print the annotate line, say that no approval was written and write nothing" {
  for how in env flag; do
    : >"${S}/log"
    if [ "${how}" = env ]; then
      DRY_RUN=1 approve
    else
      run python3 -I "${ROOT}/tests/tty_run.py" -- "${ROOT}/scripts/approve-delete.sh" -n pvc data-openbao-0 openbao
    fi
    [ "${status}" -eq 0 ]
    has "annotate persistentvolumeclaim data-openbao-0 -n openbao"
    has "no approval was written"
    run ! grep -q ' annotate ' "${S}/log"
  done
}

@test "another name typed writes nothing" {
  approve --when "Type the object's name" --type data-openbao-1
  [ "${status}" -eq 2 ]
  has "nothing was changed"
  [ "$(wrote)" = 0 ]
}

@test "the object is gone: it says so and ends" {
  export STUB_GONE=1
  approve --when "Type the object's name" --type data-openbao-0
  [ "${status}" -eq 0 ]
  has "is gone"
  [ "$(took_back)" = 0 ]
}

@test "a deletion that waits for a finalizer counts as accepted" {
  echo 'uid-1 2026-01-01T00:00:00Z' >"${S}/now"
  approve --when "Type the object's name" --type data-openbao-0
  [ "${status}" -eq 0 ]
  has "is being deleted"
  [ "$(took_back)" = 0 ]
}

@test "when the hour is over the approval is taken back" {
  export ORRERY_APPROVE_HOLD_SECONDS=1
  approve --when "Type the object's name" --type data-openbao-0
  [ "${status}" -eq 0 ]
  has "taken back"
  [ "$(took_back)" = 1 ]
}

@test "INT, TERM and HUP take the approval back" {
  for s in INT TERM HUP; do
    : >"${S}/log"
    approve --when "Type the object's name" --type data-openbao-0 --when "press Enter" --signal "${s}"
    [ "${status}" -gt 128 ] || { echo "${s} ${status}: ${output}"; false; }
    [ "$(took_back)" = 1 ] || { echo "${s}: ${output}"; false; }
  done
}

@test "an approval that cannot be taken back is said, with the command" {
  export STUB_KEEP=1
  approve --when "Type the object's name" --type data-openbao-0 --when "press Enter" --type ''
  [ "${status}" -eq 1 ]
  has "could not be taken back"
  has "kubectl --kubeconfig ${ORRERY_KUBECONFIG_FILE} annotate persistentvolumeclaim data-openbao-0 -n openbao"
  has "lodestar-platform.github.io/delete-approved-at-"
}

@test "a refusal of the cluster ends it, and an object without the label gets no approval" {
  export STUB_REFUSE=1
  approve --when "Type the object's name" --type data-openbao-0
  [ "${status}" -eq 1 ]
  has "only an approver"
  unset STUB_REFUSE
  : >"${S}/log"
  object ''
  approve
  [ "${status}" -eq 2 ]
  has "not protected"
  [ "$(wrote)" = 0 ]
}

@test "a write that fails after it was stored is taken back" {
  export STUB_LOST=1
  approve --when "Type the object's name" --type data-openbao-0
  [ "${status}" -eq 1 ]
  has "the approval was not confirmed"
  [ "$(took_back)" = 1 ]
  [ ! -e "${S}/stored" ]
}

@test "the resource is the kind with its group" {
  printf '{"apiVersion": "argoproj.io/v1alpha1", "kind": "Application", "metadata": {"labels": {"lodestar-platform.github.io/protected": "true"}, "name": "data-openbao-0", "namespace": "openbao", "uid": "uid-1", "creationTimestamp": "2026-01-01T00:00:00Z"}}\n' >"${S}/object"
  approve --when "Type the object's name" --type data-openbao-0 --when "press Enter" --type ''
  [ "${status}" -eq 0 ]
  has "delete application.argoproj.io data-openbao-0 -n openbao"
  grep -q 'annotate application.argoproj.io data-openbao-0 ' "${S}/log"
}

# cluster_object KIND API_VERSION NAME
cluster_object() {
  printf '{"apiVersion": "%s", "kind": "%s", "metadata": {"labels": {"lodestar-platform.github.io/protected": "true"}, "name": "%s", "uid": "uid-1", "creationTimestamp": "2026-01-01T00:00:00Z"}}\n' "$2" "$1" "$3" >"${S}/object"
}
refuse_it() { run python3 -I "${ROOT}/tests/tty_run.py" --when "Type the object's name" --type no -- "${ROOT}/scripts/approve-delete.sh" "$@"; }

@test "a CRD: before the name is asked, what goes with it and how many" {
  cluster_object CustomResourceDefinition apiextensions.k8s.io/v1 things.made-up.invalid
  STUB_LIST='thing/a\nthing/b\n' refuse_it crd things.made-up.invalid
  [ "${status}" -eq 2 ]
  has "every object of this kind goes too, protected ones included, and the guard is not asked"
  has "in all namespaces: 2"
  [[ "${output}" == *"namespaces: 2"*"Type the object's name"* ]]
  grep -q ' get things.made-up.invalid --all-namespaces -o name' "${S}/log"
  refuse_it crd things.made-up.invalid
  has "in all namespaces: 0"
  STUB_NO_LIST=1 refuse_it crd things.made-up.invalid
  has "in all namespaces: count unknown"
}

@test "a namespace: everything in it goes, and its protected claims are counted" {
  cluster_object Namespace v1 shop
  STUB_LIST='persistentvolumeclaim/a\n' refuse_it namespace shop
  has "everything in this namespace goes"
  has "of its own): 1"
  grep -q ' get persistentvolumeclaims -n shop -l lodestar-platform.github.io/protected -o name' "${S}/log"
  STUB_NO_LIST=1 refuse_it namespace shop
  has "of its own): count unknown"
}

@test "make approve-delete hands on the kind, the name and the namespace, and NAME is not the old name of SNAPSHOT_NAME there" {
  run make -n -C "${ROOT}" --no-print-directory approve-delete KIND=pvc NAME=data-openbao-0 NAMESPACE=openbao
  [ "${status}" -eq 0 ]
  has "scripts/approve-delete.sh 'pvc' 'data-openbao-0' 'openbao'"
  [[ "${output}" != *"is now SNAPSHOT_NAME"* ]]
  run make -n -C "${ROOT}" --no-print-directory approve-delete NAME=x
  [ "${status}" -ne 0 ]
  has "KIND= is missing"
}

@test "every kubectl line of the runbook names the kubeconfig" {
  local doc="${ROOT}/docs/operations/deletion-guard.md" lines
  lines="$(awk '/^```(bash|zsh)/{z=1; next} /^```/{z=0} z && /kubectl /' "${doc}")"
  [ "$(wc -l <<<"${lines}")" -gt 10 ]
  run grep -v -e '--kubeconfig ' <<<"${lines}"
  [ -z "${output}" ] || { echo "${output}"; false; }
}

# --- the Application and what carries the label ---

@test "the deletion guard is a wave 0 Application of the pinned signed chart, with its finalizer, and its namespace is allowed" {
  a="${ROOT}/gitops/apps/templates/deletion-guard.yaml"
  [ "$(yq '.metadata.annotations["argocd.argoproj.io/sync-wave"]' "${a}")" = 0 ]
  [ "$(yq '.metadata.finalizers[0]' "${a}")" = resources-finalizer.argocd.argoproj.io ]
  [ "$(yq '.spec.sources[] | select(.chart) | .repoURL + " " + .chart + " " + .targetRevision' "${a}")" = "ghcr.io/lodestar-platform/charts deletion-guard 0.1.0" ]
  grep -qE '^oci://ghcr.io/lodestar-platform/charts deletion-guard 0\.1\.0 [0-9a-f]{64}$' "${ROOT}/addons/charts.lock"
  grep -A1 'namespace: deletion-guard' "${ROOT}/gitops/apps/templates/projects.yaml" >/dev/null
  [ "$(yq '.approvers.users | join(",")' "${ROOT}/gitops/values/deletion-guard.yaml")" = admin ]
  [ "$(yq '.extraKinds[0] | .group + "/" + .resource' "${ROOT}/gitops/values/deletion-guard.yaml")" = postgresql.cnpg.io/clusters ]
  [ "$(yq '.metadata.labels["lodestar-platform.github.io/protected"]' "${ROOT}/gitops/app-db/cluster.yaml")" = true ]
  [ "$(yq '.spec.inheritedMetadata' "${ROOT}/gitops/app-db/cluster.yaml")" = null ]
  [ "$(yq '.switches.deployments[0].namespace + "/" + .switches.deployments[0].name' "${ROOT}/gitops/values/deletion-guard.yaml")" = kyverno/kyverno-admission-controller ]
}

@test "every Application and AppProject, the namespaces app and openbao and the CRDs of Argo CD and Kyverno carry the protected label" {
  local key='lodestar-platform.github.io/protected' f
  for f in "${ROOT}"/gitops/apps/templates/*.yaml "${ROOT}/gitops/root.yaml"; do
    run bash -c 'sed "/{{/s/\x27{{.*}}\x27/x/" "$1" | yq -N "select(.kind == \"Application\" or .kind == \"AppProject\") | select(.metadata.labels[\"$2\"] != \"true\") | .metadata.name"' - "${f}" "${key}"
    [ "${status}" -eq 0 ] || { echo "${f}: ${output}"; false; }
    [ -z "${output}" ] || { echo "${f}: ${output}"; false; }
  done
  [ "$(yq ".metadata.labels[\"${key}\"]" "${ROOT}/gitops/policies/namespace-app.yaml" | head -n 1)" = true ]
  [ "$(yq ".spec.syncPolicy.managedNamespaceMetadata.labels[\"${key}\"]" "${ROOT}/gitops/apps/templates/openbao.yaml")" = true ]
  [ "$(yq ".crds.additionalLabels[\"${key}\"]" "${ROOT}/gitops/values/argocd.yaml")" = true ]
  [ "$(yq ".crds.customLabels[\"${key}\"]" "${ROOT}/gitops/values/kyverno.yaml")" = true ]
  [ "$(yq ".\"kyverno-api\".labels[\"${key}\"]" "${ROOT}/gitops/values/kyverno.yaml")" = true ]
}
